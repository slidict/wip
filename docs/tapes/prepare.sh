#!/usr/bin/env bash
# Run in a disposable recording directory containing docs/tapes.
set -euo pipefail
# Name the command that stopped the prep: the workflow keeps only this script's output.
# No -E: inherited into subshells, the trap would report one failure twice.
trap 'status=$?; printf "prepare.sh: line %s exited %s: %s\n" "$LINENO" "$status" "$BASH_COMMAND" >&2' ERR
slug=${1:?Usage: bash docs/tapes/prepare.sh SLUG}
slugs=(getting-started wip-up wip-build wip-shell wip-logs wip-sync wip-sandbox wip-security-scan wip-init wip-ps wip-config wip-volume wip-doctor wip-version wip-help wip-manual wip-stop wip-restart wip-down wip-exec wip-run wip-dispatch wip-sandbox-relay)
if [[ $slug == --list ]]; then
  printf '%s\n' "${slugs[@]}"
  exit 0
fi
if [[ " ${slugs[*]} " != *" $slug "* || $slug == *[[:space:]]* ]]; then
  echo 'Unknown tape' >&2
  exit 1
fi
if [[ ! -f .wip-tapes-recording ]]; then
  echo 'Create .wip-tapes-recording in a disposable recording directory first.' >&2
  exit 1
fi
# A wip-sandbox-relay take that did not reach its hidden teardown leaves the stub and the
# relay running, and the relay's lock would refuse the next take's relay.
# Other takes do not use the relay, so a failed stop only stops the relay take.
if [[ -f .relay-take.pids ]] &&
  ! powershell -NoProfile -ExecutionPolicy Bypass -File docs/tapes/relay-take.ps1 -Stop; then
  if [[ $slug == wip-sandbox-relay ]]; then
    echo 'Could not stop the previous relay take; see the error above.' >&2
    exit 1
  fi
  echo 'Could not stop the previous relay take; continuing, because this take does not use it.' >&2
fi
# The take runs the real shim from this repository; copy it beside docs/ (README.md).
# Checked before the warmup, which takes minutes on a cold host.
if [[ $slug == wip-sandbox-relay && ! -f scripts/herdr-report ]]; then
  echo 'Copy scripts/herdr-report into the recording directory first.' >&2
  exit 1
fi
if [[ -f wip.yml ]]; then
  # Missing containers or sandboxes must not prevent the next take.
  wip down || true
  for sandbox in demo scanner target reporter; do
    if grep -q "^  - name: ${sandbox}$" wip.yml; then
      wip sandbox destroy "$sandbox" || true
    fi
  done
fi
mkdir -p context/payload source
cp docs/tapes/Dockerfile context/Dockerfile
# A nonempty ignore file enables staging progress on local filesystems too.
printf 'ignored\n' > context/.dockerignore
for ((index=0; index<128; index++)); do
  printf 'recording fixture %s\n' "$index" > "context/payload/$index.txt"
done
printf 'original\n' > source/message.txt
# Reuse one warmup network instead of allocating another pool on every take.
network=wip-tapes-warm
sed "s/^network: wip-tapes$/network: $network/" docs/tapes/wip.yml > recording.yml
cp recording.yml wip.yml
# Warm the public base image and package layer before recording.
wip build
# Warm sidecar images before any visible startup, then leave no containers running.
wip up -d
wip down
# Use a fresh network so visible startup still includes network creation.
network="wip-tapes-$(date +%s)-$$-take"
sed "s/^network: wip-tapes$/network: $network/" docs/tapes/wip.yml > recording.yml
cp recording.yml wip.yml
# Invalidate COPY and the one-second build step for the visible build.
printf '%s\n' "$network" > context/payload/take.txt
case "$slug" in
  getting-started) mv wip.yml starter.yml ;;
  wip-shell|wip-logs|wip-sync|wip-ps|wip-stop|wip-restart|wip-down|wip-exec|wip-dispatch) wip up -d ;;
  # wip-run starts with no container running but keeps the source volume warmup mirrored into.
  wip-init|wip-config|wip-volume|wip-doctor|wip-version|wip-help|wip-manual)
    # These takes need no stack. Remove the source volume created during warmup.
    wslc volume remove wip-tapes-src || true
    ;;
esac
case "$slug" in
  wip-init)
    # This mktemp name pattern is reserved in the disposable recording directory.
    (
      shopt -s nullglob dotglob
      previous=
      if [[ -f .init-directory ]]; then
        previous=$(<.init-directory)
      fi
      for directory in ./wip-init.*; do
        [[ $directory =~ ^\./wip-init\.[[:alnum:]]{6}$ && -d $directory && ! -L $directory ]] || continue
        entries=("$directory"/*)
        if [[ ${#entries[@]} -eq 1 && ${entries[0]} == "$directory/wip.yml" && -f ${entries[0]} && ! -L ${entries[0]} ]]; then
          # Earlier takes may predate the current pointer. Recognize their starter.
          if [[ $directory == "$previous" ]] || grep -Fq '# TODO: rename freely, as long as it matches a key under dependencies: below' "${entries[0]}"; then
            rm -- "${entries[0]}"
          fi
        elif [[ $directory != "$previous" ]]; then
          continue
        fi
        rmdir -- "$directory" 2>/dev/null || true
      done
    )
    mktemp -d ./wip-init.XXXXXX > .init-directory
    ;;
  wip-volume) wip volume destroy scratch ;;
  wip-security-scan)
    # Clear the previous run first. A prep that fails after target is recreated would
    # otherwise leave the old IPAM address behind, and the take would record a scan of an
    # unreachable seed -- which ZAP reports as exit 0 with no findings, indistinguishable
    # from a clean target.
    rm -f .target-url
    zap_image='ghcr.io/zaproxy/zaproxy@sha256:5ccfff9a411743ab2615136a2edd7416bec9ce41572fa94e935df38c14adb2b6'
    cat >> wip.yml <<EOF
  - name: target
    image: ${zap_image}
    network: scan
    command: [python3, -m, http.server, '8080', --directory, /tmp]
  - name: scanner
    image: ${zap_image}
    network: scan
    command: [sleep, infinity]
networks:
  - name: scan
    internal: true
EOF
    cp wip.yml recording.yml
    # Creating target warms the pinned ZAP image and internal network before recording.
    wip sandbox create target
    wip sandbox exec target -- python3 -c "from pathlib import Path; Path('/tmp/index.html').write_text('<!doctype html><title>demo</title><p>ok</p>\n', encoding='utf-8')"
    target_ip=$(wip sandbox exec target -- python3 -c "import fcntl, socket, struct; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); print(socket.inet_ntoa(fcntl.ioctl(s.fileno(), 0x8915, struct.pack('256s', b'eth0'))[20:24]))" | tr -d '\r\n')
    # sandbox create only reports the container as running, so on a cold host the server
    # is not listening yet. Retry instead of aborting the prep under set -e.
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
      if wip sandbox exec target -- python3 -c "import urllib.request; urllib.request.urlopen('http://${target_ip}:8080/', timeout=5).read()"; then
        break
      fi
      if [[ $attempt -eq 10 ]]; then
        echo "target did not serve http://${target_ip}:8080/ after 10 attempts" >&2
        exit 1
      fi
      sleep 2
    done
    printf 'http://%s:8080/\n' "$target_ip" > .target-url
    ;;
  wip-sandbox-relay)
    rm -f reports.log relay.log relay.stdout.log .report-stub.ready .relay-take.failed .relay-take.shown
    cat >> wip.yml <<'EOF'
  - name: reporter
    image: wip-tapes-app:latest
    report_relay: true
EOF
    cp wip.yml recording.yml
    wip sandbox create reporter
    # Each file goes in as a base64 argument, with Windows line endings removed.
    # MSYS_NO_PATHCONV stops Git Bash from rewriting the /tmp paths for the native wip.exe.
    for pair in scripts/herdr-report:/tmp/herdr-report docs/tapes/demo-agent.sh:/tmp/demo-agent; do
      b64=$(tr -d '\r' < "${pair%%:*}" | base64 -w0)
      MSYS_NO_PATHCONV=1 wip sandbox exec reporter -- \
        sh -c 'printf %s "$1" | base64 -d > "$2" && chmod 755 "$2"' sh "$b64" "${pair#*:}"
    done
    MSYS_NO_PATHCONV=1 wip sandbox exec reporter -- test -x /tmp/herdr-report
    MSYS_NO_PATHCONV=1 wip sandbox exec reporter -- test -x /tmp/demo-agent
    ;;
esac
