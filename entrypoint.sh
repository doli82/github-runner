#!/usr/bin/env bash
set -euo pipefail

cd /actions-runner

# --- Permissão do socket do Docker (Docker-out-of-Docker) ---
if [ -S /var/run/docker.sock ]; then
  DOCKER_GID="$(stat -c '%g' /var/run/docker.sock 2>/dev/null || echo 0)"
  if [ "$DOCKER_GID" != "0" ]; then
    group_name="$(getent group "$DOCKER_GID" | cut -d: -f1 || true)"
    if [ -z "$group_name" ]; then
      group_name=docker-host
      groupadd -g "$DOCKER_GID" "$group_name"
    fi
    usermod -aG "$group_name" runner
  fi
fi

# --- Dono do work dir: só ajusta o ponto de montagem, não recursivo no cache ---
if [ -d /_work ] && [ "$(stat -c '%U' /_work 2>/dev/null)" != "runner" ]; then
  chown runner:runner /_work
fi

# --- Entradas ---
# Suporte a *_FILE (Docker/Swarm secrets): se definido, lê o valor do arquivo.
if [ -n "${GITHUB_PAT_FILE:-}" ] && [ -r "${GITHUB_PAT_FILE}" ]; then
  GITHUB_PAT="$(cat "${GITHUB_PAT_FILE}")"
fi

# single (padrão): registra em RUNNER_URL (repo ou org).
# pool: atende todos os repos privados da conta dona do PAT; ignora RUNNER_URL.
RUNNER_MODE="${RUNNER_MODE:-single}"
POOL_POLL_INTERVAL="${POOL_POLL_INTERVAL:-30}"   # segundos entre varreduras
POOL_IDLE_TIMEOUT="${POOL_IDLE_TIMEOUT:-90}"     # segundos à espera do job após registrar
RUNNER_URL="${RUNNER_URL:-${REPO_URL:-}}"
GITHUB_PAT="${GITHUB_PAT:-${PAT_TOKEN:-}}"
RUNNER_NAME="${RUNNER_NAME:-$(hostname)}"
RUNNER_WORKDIR="${RUNNER_WORKDIR:-/_work}"
RUNNER_LABELS="${RUNNER_LABELS:-self-hosted,Linux}"
RUNNER_GROUP="${RUNNER_GROUP:-Default}"
RUNNER_EPHEMERAL="${RUNNER_EPHEMERAL:-false}"
GITHUB_API_URL="${GITHUB_API_URL:-https://api.github.com}"

case "$RUNNER_MODE" in
  single) [ -n "$RUNNER_URL" ] || { echo "ERROR: RUNNER_URL/REPO_URL obrigatório"; exit 1; } ;;
  pool)
    RUNNER_EPHEMERAL=true
    for v in "$POOL_POLL_INTERVAL" "$POOL_IDLE_TIMEOUT"; do
      [[ "$v" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: POOL_POLL_INTERVAL e POOL_IDLE_TIMEOUT devem ser inteiros positivos"; exit 1; }
    done ;;
  *) echo "ERROR: RUNNER_MODE deve ser single ou pool"; exit 1 ;;
esac
[ -n "$GITHUB_PAT" ]  || { echo "ERROR: GITHUB_PAT/PAT_TOKEN obrigatório"; exit 1; }

# --- Diretório de trabalho por réplica ---
# Réplicas no mesmo nó montam o mesmo volume, e o runner limpa _temp e _actions
# a cada job. Cada réplica trava uma subpasta livre (/_work/1, /_work/2, ...).
# O kernel solta o lock quando o container morre, então a próxima réplica
# reaproveita a pasta e as ferramentas já baixadas nela.
claim_workdir() {
  local base="${RUNNER_WORKDIR%/}" n fd
  mkdir -p "$base"
  for ((n = 1; n <= 100; n++)); do
    exec {fd}>"$base/$n.lock"
    if flock -n "$fd"; then
      RUNNER_WORKDIR="$base/$n"
      mkdir -p "$RUNNER_WORKDIR"
      chown runner:runner "$RUNNER_WORKDIR"
      echo ">> Diretório de trabalho: $RUNNER_WORKDIR"
      return 0
    fi
    exec {fd}>&-
  done
  echo "ERROR: nenhuma subpasta livre em $base"
  exit 1
}

# --- Cache de pacotes compartilhado entre réplicas (opcional: volume em /_cache) ---
# Só entram gerenciadores que toleram uso simultâneo. Gradle, Maven e Yarn
# clássico ficam de fora: não são seguros entre containers.
setup_package_cache() {
  local pair var dir
  [ -d /_cache ] || return 0
  # O NuGet guarda seus locks no scratch; sem compartilhá-lo, duas réplicas
  # poderiam extrair o mesmo pacote ao mesmo tempo.
  for pair in \
    NUGET_PACKAGES=nuget/packages \
    NUGET_HTTP_CACHE_PATH=nuget/http \
    NUGET_SCRATCH=nuget/scratch \
    npm_config_cache=npm \
    COMPOSER_CACHE_DIR=composer \
    PIP_CACHE_DIR=pip; do
    var="${pair%%=*}"
    dir="/_cache/${pair#*=}"
    [ -z "${!var:-}" ] || continue
    install -d -o runner -g runner "$dir"
    export "$var=$dir"
  done
}

parse_urls() {
  local host path
  host="$(awk -F/ '{print $3}' <<<"$RUNNER_URL")"
  [ "$host" = "github.com" ] || { echo "ERROR: só URLs github.com são suportadas"; exit 1; }
  path="$(sed -E 's#https://github.com/##; s#/$##' <<<"$RUNNER_URL")"
  if [[ "$path" =~ ^([^/]+)/([^/]+)$ ]]; then
    API_PATH="repos/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
  elif [[ "$path" =~ ^([^/]+)$ ]]; then
    API_PATH="orgs/${BASH_REMATCH[1]}"
  else
    echo "ERROR: RUNNER_URL deve ser URL de repo ou org"; exit 1
  fi
  REGISTRATION_API="${GITHUB_API_URL}/${API_PATH}/actions/runners/registration-token"
  REMOVE_API="${GITHUB_API_URL}/${API_PATH}/actions/runners/remove-token"
}

request_token() {
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 --connect-timeout 10 -X POST \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: token ${GITHUB_PAT}" \
    "$1" | jq -r '.token'
}

configure_runner() {
  local token
  token="$(request_token "$REGISTRATION_API")"
  [ -n "$token" ] && [ "$token" != "null" ] || { echo "ERROR: registration token vazio"; return 1; }

  local extra=()
  [ "$RUNNER_EPHEMERAL" = "true" ] && extra+=(--ephemeral)

  gosu runner ./config.sh --unattended \
    --url "$RUNNER_URL" \
    --token "$token" \
    --name "$RUNNER_NAME" \
    --work "$RUNNER_WORKDIR" \
    --labels "$RUNNER_LABELS" \
    --runnergroup "$RUNNER_GROUP" \
    --replace \
    --disableupdate \
    "${extra[@]}"
}

# Remove todo estado local de registro; qualquer sobra faz o config.sh recusar
# com "Cannot configure the runner because it is already configured".
clean_runner_state() {
  rm -f .runner .credentials .credentials_rsaparams \
        .runner_migrated .credentials_migrated 2>/dev/null || true
}

remove_runner() {
  [ -f .runner ] || return 0
  local token
  token="$(request_token "$REMOVE_API")" || return 0
  [ -n "$token" ] && [ "$token" != "null" ] || return 0
  gosu runner ./config.sh remove --token "$token" || true
}

# Espera o job em andamento terminar. Runner.Worker é o processo do job:
# enquanto ele existir, há um job rodando e NÃO podemos sinalizar o listener
# (TERM no Runner.Listener cancela o job no meio — era isso que matava os
# deploys). Mesma estratégia do actions-runner-controller oficial.
# shellcheck disable=SC2329 # invocada indiretamente por graceful_stop (trap)
wait_for_job() {
  if pgrep -f Runner.Worker >/dev/null 2>&1; then
    echo ">> Job em andamento: aguardando finalizar antes de parar o runner..."
    while pgrep -f Runner.Worker >/dev/null 2>&1; do
      sleep 5
    done
    echo ">> Job finalizado."
  fi
}

# NOTA: o shutdown abaixo espera o job atual terminar após o SIGTERM.
# Garanta na orquestração um timeout generoso ou o Docker mata em 10s:
#   docker run --stop-timeout 3600   /   compose: stop_grace_period: 1h
_stopped=0
# shellcheck disable=SC2329 # invocada via trap
graceful_stop() {
  [ "$_stopped" = "1" ] && return
  _stopped=1
  echo ">> Sinal de parada recebido."
  wait_for_job
  # Pool: tira o runner ocioso do repo. Se o GitHub disser que está ocupado, um
  # job acabou de chegar: espera por ele.
  if [ "$RUNNER_MODE" = "pool" ] && [ -f .runner ]; then
    local rc
    while :; do
      rc=0
      delete_runner || rc=$?
      if [ "$rc" != 1 ] || [ -z "${RUNNER_PID:-}" ] || ! kill -0 "$RUNNER_PID" 2>/dev/null; then
        break
      fi
      sleep 5
      wait_for_job
    done
  fi
  # Sem job rodando: ephemeral já saiu sozinho após o job; persistente está
  # ocioso e pode receber TERM sem derrubar nada.
  if [ -n "${RUNNER_PID:-}" ] && kill -0 "$RUNNER_PID" 2>/dev/null; then
    kill -TERM "$RUNNER_PID" 2>/dev/null || true
    wait "$RUNNER_PID" 2>/dev/null || true
  fi
  # Ephemeral se desregistra sozinho no GitHub após o job; tentar remover um
  # runner ocupado só gera "cannot be deleted". Só removemos os persistentes.
  [ "$RUNNER_EPHEMERAL" = "true" ] || remove_runner
  exit 0
}
# --- Modo pool: um runner para todos os repos privados da conta ---
# O GitHub não registra runner no nível do usuário. Então procuramos um job na
# fila, registramos um runner efêmero no repo dele, executamos e saímos.
POOL_CACHE=/tmp/pool-cache
POOL_HEARTBEAT=/tmp/pool-heartbeat   # lido pelo healthcheck.sh
declare -A JOB_COOLDOWN=()           # job id -> instante até o qual ignorá-lo

# sleep que mantém o heartbeat e deixa o trap de parada agir na hora.
pause() {
  local end=$((SECONDS + $1)) left
  while left=$((end - SECONDS)); [ "$left" -gt 0 ]; do
    touch "$POOL_HEARTBEAT"
    sleep "$((left < 30 ? left : 30))" >/dev/null 2>&1 &
    wait $! || true
  done
}

# GET com ETag (resposta 304 não consome o limite de requisições do GitHub).
# Deixa o JSON em $API_BODY. Retorna 1 em erro e 2 se o GitHub mandou esperar
# ($POOL_BACKOFF segundos).
api_get() {
  local code retry remaining reset etag=()
  API_BODY="$POOL_CACHE/$(sha256sum <<<"$1" | cut -d' ' -f1)"
  touch "$POOL_HEARTBEAT"
  [ -s "$API_BODY.etag" ] && etag=(-H "If-None-Match: $(cat "$API_BODY.etag")")
  rm -f "$API_BODY.new" "$API_BODY.headers"
  code="$(curl -sS --connect-timeout 10 --max-time 30 \
    -D "$API_BODY.headers" -o "$API_BODY.new" -w '%{http_code}' \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: token ${GITHUB_PAT}" \
    "${etag[@]}" "$1")" || code=000

  case "$code" in
    200)
      mv "$API_BODY.new" "$API_BODY"
      api_header etag >"$API_BODY.etag"
      return 0 ;;
    304) return 0 ;;
  esac

  if [ "$code" = 403 ] || [ "$code" = 429 ]; then
    retry="$(api_header retry-after)"
    remaining="$(api_header x-ratelimit-remaining)"
    reset="$(api_header x-ratelimit-reset)"
    if [ "$code" = 429 ] || [ -n "$retry" ] || [ "$remaining" = 0 ] \
      || grep -qi 'rate limit' "$API_BODY.new" 2>/dev/null; then
      POOL_BACKOFF=60
      if [[ "$retry" =~ ^[0-9]+$ ]]; then
        POOL_BACKOFF="$retry"
      elif [ "$remaining" = 0 ] && [[ "$reset" =~ ^[0-9]+$ ]]; then
        POOL_BACKOFF=$((reset - $(date +%s) + 1))
      fi
      [ "$POOL_BACKOFF" -gt 0 ] || POOL_BACKOFF=60
      return 2
    fi
  fi
  echo "WARN: GET ${1#"$GITHUB_API_URL"} respondeu HTTP $code" >&2
  return 1
}

api_header() {
  [ -f "$API_BODY.headers" ] || return 0
  tr -d '\r' <"$API_BODY.headers" | awk -v h="$1:" 'tolower($1) == h { $1 = ""; sub(/^ /, ""); v = $0 } END { print v }'
}

# Procura um job na fila que este runner atenda e define JOB_REPO e JOB_ID.
# Retorna 1 se não há nenhum e 2 se é preciso esperar $POOL_BACKOFF segundos.
find_job() {
  local page=1 rc status run id labels repos=() runs=() ids=()
  # O config.sh acrescenta sozinho os labels de SO e arquitetura.
  labels="$(jq -cn --arg l "$RUNNER_LABELS" --arg m "$(uname -m)" \
    '($l | ascii_downcase | split(",") | map(gsub("^\\s+|\\s+$"; "")))
     + ["self-hosted", "linux", (if $m == "aarch64" then "arm64" else "x64" end)]')"

  while :; do
    rc=0
    api_get "${GITHUB_API_URL}/user/repos?affiliation=owner&visibility=private&per_page=100&page=${page}" || rc=$?
    if [ "$rc" != 0 ]; then
      [ "$rc" = 2 ] || POOL_BACKOFF=60
      return 2
    fi
    # Só privados: num repo público, um PR de fork rodaria código com acesso ao
    # docker.sock do host.
    mapfile -t -O "${#repos[@]}" repos < <(jq -r \
      '.[] | select(.private and (.archived | not) and (.disabled | not)) | .full_name' "$API_BODY")
    [ "$(jq length "$API_BODY")" -ge 100 ] || break
    page=$((page + 1))
  done
  [ "${#repos[@]}" -gt 0 ] || return 1

  # Ordem aleatória para as réplicas não disputarem sempre o mesmo repo.
  mapfile -t repos < <(shuf -e -- "${repos[@]}")
  for JOB_REPO in "${repos[@]}"; do
    # Um run em andamento também pode ter jobs na fila (needs, matrix).
    for status in queued in_progress; do
      rc=0
      api_get "${GITHUB_API_URL}/repos/${JOB_REPO}/actions/runs?status=${status}&per_page=100" || rc=$?
      [ "$rc" != 2 ] || return 2
      [ "$rc" = 0 ] || continue 2
      mapfile -t runs < <(jq -r '.workflow_runs[].id' "$API_BODY")
      for run in "${runs[@]}"; do
        rc=0
        api_get "${GITHUB_API_URL}/repos/${JOB_REPO}/actions/runs/${run}/jobs?per_page=100" || rc=$?
        [ "$rc" != 2 ] || return 2
        [ "$rc" = 0 ] || continue
        mapfile -t ids < <(jq -r --argjson have "$labels" \
          '.jobs[] | select(.status == "queued" and (.labels | length) > 0
            and (((.labels | map(ascii_downcase)) - $have) | length) == 0) | .id' "$API_BODY")
        for id in "${ids[@]}"; do
          if [ "${JOB_COOLDOWN[$id]:-0}" -le "$SECONDS" ]; then
            JOB_ID="$id"
            return 0
          fi
        done
      done
    done
  done
  return 1
}

# Remove o runner no GitHub. O servidor recusa se ele já recebeu um job, então
# não há risco de derrubar um job que acabou de chegar.
# Retorna 0 se removido, 1 se ocupado e 2 se não deu para saber.
delete_runner() {
  local id code
  id="$(jq -r '.agentId // empty' .runner 2>/dev/null)" || true
  [ -n "$id" ] || return 2
  code="$(curl -sS -o /dev/null -w '%{http_code}' --connect-timeout 10 --max-time 30 -X DELETE \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: token ${GITHUB_PAT}" \
    "${GITHUB_API_URL}/${API_PATH}/actions/runners/${id}")" || code=000
  case "$code" in
    204|404) return 0 ;;
    422) return 1 ;;
    *) return 2 ;;
  esac
}

# Espera o runner executar o job e encerra o container. Só retorna se nenhum
# job chegou (ex.: outra réplica pegou) e o runner foi removido.
run_pool_job() {
  local deadline=$((SECONDS + POOL_IDLE_TIMEOUT)) got_job=0 code=0
  gosu runner ./run.sh &
  RUNNER_PID=$!
  while kill -0 "$RUNNER_PID" 2>/dev/null; do
    if pgrep -f Runner.Worker >/dev/null; then
      got_job=1
      break
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      if delete_runner; then
        echo ">> Nenhum job em ${POOL_IDLE_TIMEOUT}s; runner removido de ${JOB_REPO}."
        pkill -KILL -u runner || true
        wait "$RUNNER_PID" 2>/dev/null || true
        RUNNER_PID=""
        clean_runner_state
        return 0
      fi
      deadline=$((SECONDS + 15))
    fi
    sleep 1 >/dev/null 2>&1 &
    wait $! || true
  done
  wait "$RUNNER_PID" || code=$?
  # Saiu sem job: algo falhou. Espera para o restart não martelar a API.
  [ "$got_job" = 1 ] || pause 60
  exit "$code"
}

run_pool() {
  local rc
  mkdir -p "$POOL_CACHE"
  clean_runner_state
  echo ">> Modo pool: procurando jobs nos repos privados da conta (labels: $RUNNER_LABELS)"
  while :; do
    rc=0
    find_job || rc=$?
    case "$rc" in
      0)
        echo ">> Job na fila em ${JOB_REPO}; registrando runner."
        JOB_COOLDOWN[$JOB_ID]=$((SECONDS + 600))
        RUNNER_URL="https://github.com/${JOB_REPO}"
        parse_urls
        if configure_runner; then
          run_pool_job
        else
          echo "ERROR: registro em ${JOB_REPO} falhou; aguardando 60s"
          clean_runner_state
          pause 60
        fi ;;
      1) pause $((POOL_POLL_INTERVAL + RANDOM % (POOL_POLL_INTERVAL / 4 + 1))) ;;
      *)
        echo "WARN: API indisponível ou limitada; aguardando ${POOL_BACKOFF}s"
        pause "$POOL_BACKOFF" ;;
    esac
  done
}

trap graceful_stop TERM INT

claim_workdir
setup_package_cache

if [ "$RUNNER_MODE" = "pool" ]; then
  run_pool
fi

parse_urls

# Ephemeral sempre reconfigura (registro é descartado após cada job). Persistente
# reconfigura se a pasta do registro anterior já estiver com outra réplica.
if [ "$RUNNER_EPHEMERAL" = "true" ] || [ ! -f .runner ] \
  || [ "$(jq -r '.workFolder // empty' .runner)" != "$RUNNER_WORKDIR" ]; then
  clean_runner_state
  # Se o registro falhar, tenta uma vez desregistrar/limpar estado residual
  # (ex.: "already configured") e registrar de novo. Se ainda falhar, espera
  # antes de sair: sem isto o restart loop martela api.github.com e dispara
  # abuse mitigation do GitHub.
  if ! configure_runner; then
    echo ">> Registro falhou; limpando estado residual e tentando novamente..."
    remove_runner
    clean_runner_state
    configure_runner || { echo "ERROR: registro falhou; aguardando 60s antes de sair"; sleep 60; exit 1; }
  fi
fi

echo ">> Iniciando GitHub Actions Runner: $RUNNER_NAME"
gosu runner ./run.sh &
RUNNER_PID=$!
wait "$RUNNER_PID"
code=$?

# Saída inesperada (não foi sinal): desregistra para não deixar runner fantasma.
# A orquestração reinicia o container (restart policy), que reconfigura.
# Ephemeral já se removeu no GitHub após o job; não tentar de novo.
[ "$RUNNER_EPHEMERAL" = "true" ] || remove_runner
exit "$code"