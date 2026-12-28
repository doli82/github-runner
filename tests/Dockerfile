# Imagem de teste: a imagem real com config.sh/run.sh falsos e uma API falsa do GitHub.
ARG BASE=github-runner:test
# hadolint ignore=DL3006
FROM ${BASE}
RUN apt-get update && apt-get install -y --no-install-recommends python3 && rm -rf /var/lib/apt/lists/*
COPY stubs/config.sh stubs/run.sh /actions-runner/
COPY test_entrypoint.py /tests/test_entrypoint.py
RUN sed -i 's/\r$//' /actions-runner/config.sh /actions-runner/run.sh \
    && chmod 755 /actions-runner/config.sh /actions-runner/run.sh
ENTRYPOINT ["python3", "/tests/test_entrypoint.py"]
