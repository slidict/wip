FROM alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf

LABEL org.opencontainers.image.source="https://github.com/slidict/wip" \
      org.opencontainers.image.description="IPv4 egress gateway for wip sandboxes" \
      org.opencontainers.image.licenses="MIT"

# Apply available security fixes to packages from the pinned base.
RUN apk upgrade --no-cache && apk add --no-cache iptables iproute2-minimal
COPY --chmod=0755 wip-egress-gateway /usr/local/sbin/wip-egress-gateway

# Run as root so iptables can use the effective CAP_NET_ADMIN. wip grants only that capability.
USER 0
ENTRYPOINT ["/usr/local/sbin/wip-egress-gateway"]
