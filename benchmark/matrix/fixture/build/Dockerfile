# Build workload for the backend matrix. Network-free on purpose: the base image is pulled
# before timing starts, and the RUN step only does local CPU and file work, so the cold and warm
# build times do not include registry or package downloads.
FROM node:22-alpine@sha256:c610fcdfb1d5b4740dd70c284ed3cb16bb857e0f7166196e36a5501df7a3aa32
WORKDIR /build
COPY gen.mjs .
RUN node gen.mjs
