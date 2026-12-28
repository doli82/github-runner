#!/usr/bin/env bash
# Uso: tests/run.sh [imagem-base]
# Roda cada teste em um container próprio, em paralelo.
set -euo pipefail
cd "$(dirname "$0")"
base="${1:-github-runner:test}"
image="github-runner-tests:local"
if [ "$#" -eq 0 ]; then docker build -q -t "$base" .. >/dev/null; fi
docker build -q --build-arg "BASE=$base" -t "$image" . >/dev/null

docker run --rm "$image" --list | tr -d '\r' |
  xargs -P "${TEST_JOBS:-6}" -I{} sh -c '
    if out="$(docker run --rm "$1" "$2" 2>&1)"; then echo "ok    $2"
    else echo "FALHA $2"; echo "$out" | sed "s/^/      /"; exit 1; fi' _ "$image" {}
echo "Todos os testes passaram."
