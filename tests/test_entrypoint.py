"""Testes do entrypoint contra uma API falsa do GitHub.

Rodam dentro da imagem de teste (ver tests/run.sh), um teste por container,
porque o entrypoint mexe em caminhos e processos globais.
"""
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse


def repo(name, **kw):
    return {"full_name": f"me/{name}", "private": True, "archived": False, "disabled": False, **kw}


class GitHub:
    """Estado da API falsa. jobs: {repo: [(status do run, status do job, labels)]}"""

    def __init__(self):
        self.repos = [repo("app")]
        self.jobs = {}
        self.errors = {}         # trecho do path -> (status, headers)
        self.busy = lambda: False  # como o GitHub: DELETE de runner com job dá 422
        self.requests = []       # (hora, método, path, etag enviado)
        gh = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def reply(self, code, body=None, headers=None):
                data = b"" if body is None else json.dumps(body).encode()
                self.send_response(code)
                for k, v in (headers or {}).items():
                    self.send_header(k, v)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def handle_any(self):
                gh.requests.append((time.time(), self.command, self.path, self.headers.get("If-None-Match")))
                for part, (code, headers) in gh.errors.items():
                    if part in self.path:
                        return self.reply(code, {"message": "nope"}, headers)
                if self.command == "POST":
                    return self.reply(201, {"token": "tok"})
                if self.command == "DELETE":
                    return self.reply(422 if gh.busy() else 204)
                body = gh.get(urlparse(self.path))
                etag = f'W/"{hash(json.dumps(body))}"'
                if self.headers.get("If-None-Match") == etag:
                    return self.reply(304, headers={"ETag": etag})
                self.reply(200, body, {"ETag": etag})

            do_GET = do_POST = do_DELETE = handle_any

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_port}"

    def get(self, url):
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        if url.path == "/user/repos":
            size, page = int(q.get("per_page", 30)), int(q.get("page", 1))
            return self.repos[(page - 1) * size:page * size]
        m = re.fullmatch(r"/repos/(.+)/actions/runs", url.path)
        if m:
            jobs = self.jobs.get(m[1], [])
            return {"workflow_runs": [{"id": i} for i, j in enumerate(jobs) if j[0] == q["status"]]}
        m = re.fullmatch(r"/repos/(.+)/actions/runs/(\d+)/jobs", url.path)
        i = int(m[2])
        _, status, labels = self.jobs[m[1]][i]
        return {"jobs": [{"id": 100 + i, "status": status, "labels": labels}]}

    def paths(self, method):
        return [p for _, m, p, _ in self.requests if m == method]


def read(path):
    if not os.path.exists(path):
        return ""
    with open(path) as f:
        return f.read()


class EntrypointTest(unittest.TestCase):
    def setUp(self):
        self.gh = GitHub()

    def start(self, **env):
        base = {"PATH": os.environ["PATH"], "HOSTNAME": "test", "GITHUB_PAT": "pat",
                "GITHUB_API_URL": self.gh.url}
        self.log = open("/tmp/entrypoint.log", "w")
        self.proc = subprocess.Popen(["/entrypoint.sh"], env={**base, **env},
                                     stdout=self.log, stderr=subprocess.STDOUT)

    def start_pool(self, **env):
        self.start(**{"RUNNER_MODE": "pool", "POOL_POLL_INTERVAL": "1", **env})

    def finish(self, timeout=30):
        try:
            return self.proc.wait(timeout)
        except subprocess.TimeoutExpired:
            self.fail("entrypoint não terminou:\n" + read("/tmp/entrypoint.log"))

    def until(self, cond, what, timeout=20):
        end = time.time() + timeout
        while time.time() < end:
            if cond():
                return
            time.sleep(0.1)
        self.fail(f"esperando {what}:\n" + read("/tmp/entrypoint.log"))

    def configs(self):
        return read("/tmp/config.log").splitlines()

    def scans(self):
        return self.gh.paths("GET").count("/user/repos?affiliation=owner&visibility=private&per_page=100&page=1")

    # --- modo padrão: igual a antes ---
    def test_single_repo_url(self):
        self.start(RUNNER_URL="https://github.com/me/app", RUNNER_EPHEMERAL="true")
        self.assertEqual(self.finish(), 0)
        self.assertEqual(self.gh.paths("POST"), ["/repos/me/app/actions/runners/registration-token"])
        self.assertIn("--url https://github.com/me/app", self.configs()[0])
        self.assertEqual(self.gh.paths("GET"), [])

    def test_single_org_url(self):
        self.start(RUNNER_URL="https://github.com/acme", RUNNER_EPHEMERAL="true")
        self.assertEqual(self.finish(), 0)
        self.assertEqual(self.gh.paths("POST"), ["/orgs/acme/actions/runners/registration-token"])

    def test_single_requires_url(self):
        self.start()
        self.assertEqual(self.finish(), 1)
        self.assertIn("RUNNER_URL", read("/tmp/entrypoint.log"))

    def test_invalid_mode(self):
        self.start(RUNNER_MODE="polo", RUNNER_URL="https://github.com/me/app")
        self.assertEqual(self.finish(), 1)
        self.assertIn("RUNNER_MODE", read("/tmp/entrypoint.log"))

    # --- pool: escolha do job ---
    def test_pool_registers_ephemeral_in_repo_with_job(self):
        self.gh.repos = [repo("a"), repo("b"), repo("c")]
        self.gh.jobs = {"me/b": [("queued", "queued", ["self-hosted", "linux", "docker"])]}
        self.start_pool(RUNNER_LABELS="self-hosted,Linux,docker", RUNNER_EPHEMERAL="false")
        self.assertEqual(self.finish(), 0)
        self.assertEqual(len(self.configs()), 1)
        self.assertIn("--url https://github.com/me/b", self.configs()[0])
        self.assertIn("--ephemeral", self.configs()[0])
        self.assertEqual(read("/tmp/run.log").split(), ["start", "done"])

    def test_pool_finds_queued_job_of_running_workflow(self):
        self.gh.jobs = {"me/app": [("in_progress", "queued", ["self-hosted"])]}
        self.start_pool()
        self.assertEqual(self.finish(), 0)
        self.assertEqual(len(self.configs()), 1)

    def assert_never_registers(self):
        self.until(lambda: self.scans() >= 3, "três varreduras")
        self.assertEqual(self.configs(), [])
        self.assertIsNone(self.proc.poll())

    def test_pool_ignores_public_archived_and_disabled_repos(self):
        self.gh.repos = [repo("pub", private=False), repo("old", archived=True), repo("off", disabled=True)]
        self.gh.jobs = {f"me/{n}": [("queued", "queued", ["self-hosted"])] for n in ("pub", "old", "off")}
        self.start_pool()
        self.assert_never_registers()

    def test_pool_ignores_jobs_for_other_labels(self):
        self.gh.jobs = {"me/app": [("queued", "queued", ["ubuntu-latest"]),
                                   ("queued", "queued", ["self-hosted", "gpu"]),
                                   ("in_progress", "in_progress", ["self-hosted"])]}
        self.start_pool()
        self.assert_never_registers()

    def test_pool_reads_all_pages_of_repos(self):
        self.gh.repos = [repo(f"r{i}") for i in range(103)]
        self.gh.jobs = {"me/r102": [("queued", "queued", ["self-hosted"])]}
        self.start_pool()
        self.assertEqual(self.finish(50), 0)
        self.assertIn("--url https://github.com/me/r102", self.configs()[0])

    # --- pool: uso da API ---
    def test_pool_sends_etag(self):
        self.start_pool()
        self.until(lambda: self.scans() >= 2, "segunda varredura")
        time.sleep(1)
        second = [r for r in self.gh.requests if "status=queued" in r[2]][1]
        self.assertTrue(second[3])

    def test_pool_stops_calling_api_when_rate_limited(self):
        self.gh.errors = {"/user/repos": (403, {"Retry-After": "6"})}
        self.start_pool()
        self.until(lambda: len(self.gh.requests) >= 2, "nova tentativa")
        self.assertGreaterEqual(self.gh.requests[1][0] - self.gh.requests[0][0], 5.5)

    def test_pool_skips_repo_without_permission(self):
        self.gh.repos = [repo("denied"), repo("ok")]
        self.gh.errors = {"/repos/me/denied/": (403, {"X-RateLimit-Remaining": "4000"})}
        self.gh.jobs = {"me/ok": [("queued", "queued", ["self-hosted"])]}
        self.start_pool()
        self.assertEqual(self.finish(), 0)
        self.assertIn("--url https://github.com/me/ok", self.configs()[0])

    # --- pool: runner que não recebeu job ---
    def test_pool_releases_idle_runner_and_keeps_polling(self):
        self.gh.jobs = {"me/app": [("queued", "queued", ["self-hosted"])]}
        self.start_pool(FAKE_RUN="idle", POOL_IDLE_TIMEOUT="3")
        self.until(lambda: self.gh.paths("DELETE"), "remoção do runner")
        self.assertEqual(self.gh.paths("DELETE"), ["/repos/me/app/actions/runners/4242"])
        before = self.scans()
        self.until(lambda: self.scans() >= before + 3, "volta ao polling")
        self.assertEqual(len(self.configs()), 1, "não deve insistir no mesmo job")
        self.assertNotEqual(subprocess.run(["pgrep", "-f", "Runner.Listener"], capture_output=True).returncode, 0)
        self.assertFalse(os.path.exists("/actions-runner/.runner"))

    def test_pool_keeps_runner_that_github_says_is_busy(self):
        self.gh.jobs = {"me/app": [("queued", "queued", ["self-hosted"])]}
        self.gh.busy = self.job_pending
        self.start_pool(FAKE_RUN="late", POOL_IDLE_TIMEOUT="2")
        self.assertEqual(self.finish(), 0)
        self.assertGreaterEqual(len(self.gh.paths("DELETE")), 1)
        self.assertEqual(read("/tmp/run.log").split(), ["start", "done"])

    def job_pending(self):
        return "done" not in read("/tmp/run.log")

    # --- pool: parada ---
    def test_pool_stops_promptly_while_polling(self):
        self.start_pool(POOL_POLL_INTERVAL="600")
        self.until(lambda: "status=in_progress" in "".join(self.gh.paths("GET")), "varredura")
        time.sleep(1)
        self.proc.send_signal(signal.SIGTERM)
        self.assertEqual(self.finish(5), 0)

    def test_pool_unregisters_idle_runner_on_stop(self):
        self.gh.jobs = {"me/app": [("queued", "queued", ["self-hosted"])]}
        self.start_pool(FAKE_RUN="idle")
        self.until(lambda: read("/tmp/run.log"), "runner")
        self.proc.send_signal(signal.SIGTERM)
        self.assertEqual(self.finish(10), 0)
        self.assertEqual(self.gh.paths("DELETE"), ["/repos/me/app/actions/runners/4242"])

    def test_pool_stop_waits_for_job_assigned_but_not_started(self):
        # O job já foi entregue, mas o Runner.Worker ainda não apareceu.
        self.gh.jobs = {"me/app": [("queued", "queued", ["self-hosted"])]}
        self.gh.busy = self.job_pending
        self.start_pool(FAKE_RUN="late")
        self.until(lambda: read("/tmp/run.log"), "runner")
        self.proc.send_signal(signal.SIGTERM)
        self.assertEqual(self.finish(), 0)
        self.assertEqual(read("/tmp/run.log").split(), ["start", "done"])

    def test_pool_finishes_job_before_stopping(self):
        self.gh.jobs = {"me/app": [("queued", "queued", ["self-hosted"])]}
        self.gh.busy = self.job_pending
        self.start_pool()
        self.until(lambda: subprocess.run(["pgrep", "-f", "Runner.Worker"], capture_output=True).returncode == 0, "job")
        self.proc.send_signal(signal.SIGTERM)
        self.assertEqual(self.finish(20), 0)
        self.assertEqual(read("/tmp/run.log").split(), ["start", "done"])

    # --- diretório de trabalho por réplica ---
    def hold_slot(self, n):
        """Outra réplica usando a subpasta n do mesmo volume."""
        os.makedirs("/_work", exist_ok=True)
        p = subprocess.Popen(["flock", f"/_work/{n}.lock", "sleep", "1000"])
        self.addCleanup(p.kill)
        self.until(lambda: subprocess.run(["flock", "-n", f"/_work/{n}.lock", "true"]).returncode != 0, "lock")

    def test_workdir_uses_first_free_slot(self):
        self.hold_slot(1)
        self.hold_slot(2)
        self.start(RUNNER_URL="https://github.com/me/app", RUNNER_EPHEMERAL="true")
        self.assertEqual(self.finish(), 0)
        self.assertIn("--work /_work/3 ", self.configs()[0])
        self.assertEqual(subprocess.run(["stat", "-c", "%U", "/_work/3"], capture_output=True, text=True).stdout, "runner\n")

    def test_workdir_slot_is_held_while_running_and_released_after(self):
        self.start(RUNNER_URL="https://github.com/me/app", RUNNER_EPHEMERAL="true")
        self.until(lambda: read("/tmp/run.log"), "runner")
        free = ["flock", "-n", "/_work/1.lock", "true"]
        self.assertNotEqual(subprocess.run(free).returncode, 0)
        self.assertEqual(self.finish(), 0)
        self.until(lambda: subprocess.run(free).returncode == 0, "lock liberado")

    def test_pool_uses_workdir_slot(self):
        self.hold_slot(1)
        self.gh.jobs = {"me/app": [("queued", "queued", ["self-hosted"])]}
        self.start_pool()
        self.assertEqual(self.finish(), 0)
        self.assertIn("--work /_work/2 ", self.configs()[0])

    def persistent_restart(self, slot):
        with open("/actions-runner/.runner", "w", encoding="utf-8-sig") as f:
            json.dump({"agentId": 4242, "workFolder": f"/_work/{slot}"}, f)
        self.start(RUNNER_URL="https://github.com/me/app")
        self.assertEqual(self.finish(), 0)
        return [c for c in self.configs() if not c.startswith("remove")]

    def test_persistent_runner_keeps_registration_in_same_slot(self):
        self.assertEqual(self.persistent_restart(1), [])

    def test_persistent_runner_reregisters_if_its_slot_was_taken(self):
        self.hold_slot(1)
        configs = self.persistent_restart(1)
        self.assertEqual(len(configs), 1)
        self.assertIn("--work /_work/2 ", configs[0])

    # --- cache de pacotes compartilhado ---
    CACHE_VARS = ("NUGET_PACKAGES", "NUGET_HTTP_CACHE_PATH", "NUGET_SCRATCH", "npm_config_cache",
                  "COMPOSER_CACHE_DIR", "PIP_CACHE_DIR")

    def job_env(self):
        return dict(l.split("=", 1) for l in read("/tmp/job.env").splitlines() if "=" in l)

    def test_cache_is_shared_when_volume_is_mounted(self):
        os.makedirs("/_cache")
        self.start(RUNNER_URL="https://github.com/me/app", RUNNER_EPHEMERAL="true", PIP_CACHE_DIR="/tmp/mypip")
        self.assertEqual(self.finish(), 0)
        env = self.job_env()
        self.assertEqual(env["PIP_CACHE_DIR"], "/tmp/mypip", "valor do usuário prevalece")
        for v in self.CACHE_VARS[:-1]:
            self.assertTrue(env[v].startswith("/_cache/"), v)
            self.assertEqual(subprocess.run(["gosu", "runner", "test", "-w", env[v]]).returncode, 0, v)

    def test_cache_vars_absent_without_volume(self):
        self.start(RUNNER_URL="https://github.com/me/app", RUNNER_EPHEMERAL="true")
        self.assertEqual(self.finish(), 0)
        for v in self.CACHE_VARS:
            self.assertNotIn(v, self.job_env())

    # --- ambiente dos jobs ---
    def test_dotnet_global_tools_are_on_job_path(self):
        # Como nos runners do GitHub: `dotnet tool install -g` vale no mesmo step.
        self.start(RUNNER_URL="https://github.com/me/app", RUNNER_EPHEMERAL="true")
        self.assertEqual(self.finish(), 0)
        path = self.job_env()["PATH"].split(":")
        self.assertIn("/home/runner/.dotnet/tools", path)
        # No fim: a pasta é gravável pelo job e o entrypoint roda como root.
        self.assertGreater(path.index("/home/runner/.dotnet/tools"), path.index("/usr/bin"))

    # --- healthcheck ---
    def health(self):
        return subprocess.run(["/healthcheck.sh"]).returncode

    def test_healthcheck_fails_without_runner(self):
        self.assertNotEqual(self.health(), 0)

    def test_healthcheck_ok_with_listener(self):
        self.start(RUNNER_URL="https://github.com/me/app", FAKE_RUN="idle")
        self.until(lambda: self.health() == 0, "healthy")

    def test_healthcheck_ok_while_pool_polls_and_fails_if_it_hangs(self):
        self.start_pool()
        self.until(lambda: self.scans() >= 1, "varredura")
        self.assertEqual(self.health(), 0)
        self.proc.kill()
        self.proc.wait()
        old = time.time() - 600
        os.utime("/tmp/pool-heartbeat", (old, old))
        self.assertNotEqual(self.health(), 0)


if __name__ == "__main__":
    if sys.argv[1:] == ["--list"]:
        print("\n".join(unittest.TestLoader().getTestCaseNames(EntrypointTest)))
    else:
        unittest.main(defaultTest=[f"EntrypointTest.{n}" for n in sys.argv[1:]] or None, argv=sys.argv[:1])
