# Image for the wip-help-ai and wip-init-ai takes: the official Ollama image plus a Linux
# build of wip. prepare.sh copies this file and linux-x64/wip into llm-context/.
FROM ollama/ollama:0.40.21@sha256:8079c3b9ed3c128e1eb2f5f59157f5ad895b7050eb8a9fcd4c06f496b282c3fd
# curl only for the preparation's checks: the API answers, and egress from llm fails.
RUN apt-get update && apt-get install -y --no-install-recommends curl \
    && rm -rf /var/lib/apt/lists/*
COPY wip /usr/local/bin/wip
# Files copied from a Windows context carry no executable bit.
RUN chmod 755 /usr/local/bin/wip
# The tapes run their visible wip command under timeout. This timeout, first on PATH, runs
# the real one unchanged and leaves its exit status (wip's, or 124 when the limit stopped
# it) in /tmp/take.status for llm-take.sh verify, before anything else typed into the shell
# can replace it.
RUN printf '%s\n' '#!/bin/sh' '/usr/bin/timeout "$@"' 'status=$?' \
        'echo "$status" > /tmp/take.status' 'exit "$status"' > /usr/local/bin/timeout \
    && chmod 755 /usr/local/bin/timeout \
    && /usr/bin/timeout --version > /dev/null \
    && [ "$(command -v timeout)" = /usr/local/bin/timeout ]
# Ollama answers on loopback only, so wip in the same container is its only client. Models
# live on the llm-models volume. Keep a loaded model in memory through the visible take.
# XDG_DATA_HOME puts wip's manual cache (wip manual, read by wip help --ai) on the same
# volume: llm-pull downloads it, and llm, which has no route out, reads it.
# PS1 is the prompt of `bash --norc`, which the tapes open with wip sandbox exec.
ENV OLLAMA_HOST=127.0.0.1:11434 \
    OLLAMA_MODELS=/models \
    XDG_DATA_HOME=/models/data \
    OLLAMA_KEEP_ALIVE=30m \
    PS1='container$ '
# A small project for wip init --ai to describe.
RUN mkdir -p /work/demo-app \
    && printf '%s\n' '{' '  "name": "demo-app",' '  "private": true,' \
        '  "scripts": { "start": "node server.js" }' '}' > /work/demo-app/package.json \
    && printf '20\n' > /work/demo-app/.node-version \
    && printf '%s\n' "require('http').createServer((req, res) => res.end('ok')).listen(3000);" \
        > /work/demo-app/server.js
WORKDIR /work/demo-app
