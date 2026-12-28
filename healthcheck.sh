#!/bin/sh
# Em script próprio de propósito: com `CMD pgrep -f ...` o padrão aparece na
# linha de comando do `sh -c` do healthcheck e o pgrep encontra a si mesmo,
# ou seja, o container ficava sempre "healthy".
pgrep -f Runner.Listener >/dev/null && exit 0
# Modo pool sem job: não há listener, mas o polling renova este arquivo.
[ -n "$(find /tmp/pool-heartbeat -mmin -5 2>/dev/null)" ]
