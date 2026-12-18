FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

LABEL org.opencontainers.image.source="https://github.com/slidict/wip" \
      org.opencontainers.image.description="IPv4 egress gateway for wip sandboxes" \
      org.opencontainers.image.licenses="MIT"

# Apply available security fixes to packages from the pinned base.
RUN apk upgrade --no-cache && apk add --no-cache iptables iproute2-minimal
COPY --chmod=0755 wip-egress-gateway /usr/local/sbin/wip-egress-gateway

# Run as root so iptables can use the effective CAP_NET_ADMIN. wip grants only that capability.
USER 0
ENTRYPOINT ["/usr/local/sbin/wip-egress-gateway"]
