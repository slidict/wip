# Toolbox image for the backend matrix: the same tools on every backend, so the matrix measures
# the container platform rather than the tool versions. The base is digest-pinned; the apk
# packages are not, so Invoke-BackendMatrix.ps1 records the built image's ID and digests in
# environment.json for each run.
FROM ruby:3.3-alpine@sha256:218e5df19efda62fdee39a6f9b016d277a5f0c6e3e89345047ac83c88b97b203
RUN apk add --no-cache git nodejs npm
COPY inner.mjs /opt/wipbench/inner.mjs
WORKDIR /work
