FROM alpine:3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc

LABEL org.opencontainers.image.source="https://github.com/slidict/wip" \
      org.opencontainers.image.description="IPv4 egress gateway for wip sandboxes" \
      org.opencontainers.image.licenses="MIT"

# Apply available security fixes to packages from the pinned base.
RUN apk upgrade --no-cache && apk add --no-cache iptables iproute2-minimal
COPY --chmod=0755 wip-egress-gateway /usr/local/sbin/wip-egress-gateway

# Run as root so iptables can use the effective CAP_NET_ADMIN. wip grants only that capability.
USER 0
ENTRYPOINT ["/usr/local/sbin/wip-egress-gateway"]
