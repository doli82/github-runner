#!/usr/bin/env bash
# Substitui o config.sh do actions-runner: registra os argumentos e cria o .runner.
echo "$*" >> /tmp/config.log
if [ "${1:-}" = "remove" ]; then rm -f .runner; exit 0; fi
# O runner real grava o arquivo com BOM UTF-8.
printf '\xef\xbb\xbf{"agentId": 4242}' > .runner
