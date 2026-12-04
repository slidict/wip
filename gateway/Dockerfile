FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2

LABEL org.opencontainers.image.source="https://github.com/slidict/wip" \
      org.opencontainers.image.description="IPv4 egress gateway for wip sandboxes" \
      org.opencontainers.image.licenses="MIT"

# Apply available security fixes to packages from the pinned base.
RUN apk upgrade --no-cache && apk add --no-cache iptables iproute2-minimal
COPY --chmod=0755 wip-egress-gateway /usr/local/sbin/wip-egress-gateway

# Run as root so iptables can use the effective CAP_NET_ADMIN. wip grants only that capability.
USER 0
ENTRYPOINT ["/usr/local/sbin/wip-egress-gateway"]
