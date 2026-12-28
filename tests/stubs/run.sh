#!/usr/bin/env bash
# Substitui o run.sh. FAKE_RUN=job executa um "job" de 3s e sai;
# FAKE_RUN=idle fica ocioso; FAKE_RUN=late recebe o job depois de 6s.
env > /tmp/job.env
echo start >> /tmp/run.log
listener() { bash -c 'exec -a Runner.Listener sleep 1000' & }
worker() { bash -c 'exec -a Runner.Worker sleep 3'; }
listener
case "${FAKE_RUN:-job}" in
  job)  worker ;;
  late) sleep 6; worker ;;
  idle) wait ;;
esac
echo "done" >> /tmp/run.log
kill %1
