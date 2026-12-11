#!/usr/bin/env bash
# Verification and cleanup of the local AI takes (wip-help-ai, wip-init-ai), run from the
# recording directory after VHS, whether the take succeeded or not.
#   bash docs/tapes/llm-take.sh verify SLUG  # the visible wip command exited 0
#   bash docs/tapes/llm-take.sh cleanup      # remove both sandboxes, the volume, the networks
# cleanup appends what it removed and what is left to llm-cleanup.log.
set -uo pipefail
# Git Bash would rewrite the container paths below for the native wip.exe.
export MSYS_NO_PATHCONV=1
config=llm.yml
log=llm-cleanup.log
namespace=wip-tapes

hash40() {
  printf '%s' "$1" | sha256sum | cut -c1-40
}

# Exit status of the visible command, written by the tape's hidden teardown in the container.
verify() {
  local slug=${1:?Usage: llm-take.sh verify SLUG} status
  status=$(timeout 60 wip --config "$config" sandbox exec --timeout 30 llm -- cat /tmp/take.status | tr -d '\r\n')
  if [[ $status != 0 ]]; then
    printf '%s: the visible command exited %s (124: timeout), or the take did not finish\n' \
      "$slug" "${status:-nothing}" >&2
    return 1
  fi
  if [[ $slug == wip-init-ai ]]; then
    if ! timeout 60 wip --config "$config" sandbox exec --timeout 30 llm -- test -s /work/demo-app/wip.yml; then
      echo 'wip-init-ai: the generated wip.yml was not saved' >&2
      return 1
    fi
    # The take log keeps what the model generated; wip validated it before saving.
    echo 'wip-init-ai: saved /work/demo-app/wip.yml:'
    timeout 60 wip --config "$config" sandbox exec --timeout 30 llm -- cat /work/demo-app/wip.yml
  fi
  printf '%s: the visible command exited 0\n' "$slug"
}

cleanup() {
  local failed=0 sandbox state networks containers name
  {
    printf '== cleanup %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    # Resource names come from the namespace and the declared names, so the fixture
    # addresses them even when preparation failed before installing it.
    [[ -f $config ]] || cp docs/tapes/llm.yml "$config"
    # llm first: llm-models is removed only once nothing references it.
    for sandbox in llm llm-pull; do
      if timeout 300 wip --config "$config" sandbox destroy "$sandbox"; then
        printf 'destroyed sandbox %s\n' "$sandbox"
      else
        printf 'could not destroy sandbox %s\n' "$sandbox"
      fi
    done
    if timeout 300 wip --config "$config" volume destroy llm-models; then
      echo 'destroyed volume llm-models'
    else
      echo 'could not destroy volume llm-models'
    fi

    # Check what is left rather than trust the exit codes above.
    for sandbox in llm llm-pull; do
      state=$(timeout 60 wip --config "$config" sandbox status "$sandbox" | cut -f2)
      printf 'sandbox %s: %s\n' "$sandbox" "${state:-unknown}"
      [[ $state == 'not found' ]] || failed=1
    done
    state=$(timeout 60 wip --config "$config" volume status llm-models | cut -f2)
    printf 'volume llm-models: %s\n' "${state:-unknown}"
    [[ $state == 'not found' ]] || failed=1
    # The backend names wip derives for the two declared networks, the egress uplink and
    # the gateway container (NetworkLifecycle.BackendName, EgressGateway).
    if networks=$(timeout 60 wslc network list) && containers=$(timeout 60 wslc list --all); then
      for name in \
        "network llm-internal:wip-n-$(hash40 "$namespace:network:llm-internal")" \
        "network llm-egress:wip-n-$(hash40 "$namespace:network:llm-egress")" \
        "uplink of llm-egress:wip-n-$(hash40 "$namespace:uplink:llm-egress")"; do
        if grep -q "${name#*:}" <<< "$networks"; then
          printf '%s: still exists\n' "${name%%:*}"
          failed=1
        else
          printf '%s: removed\n' "${name%%:*}"
        fi
      done
      name="wip-g-$(hash40 "$namespace:gateway:llm-egress")"
      if grep -q "$name" <<< "$containers"; then
        echo 'gateway of llm-egress: still exists'
        failed=1
      else
        echo 'gateway of llm-egress: removed'
      fi
    else
      echo 'could not list the backend networks and containers'
      failed=1
    fi
    if (( failed )); then
      echo 'cleanup: incomplete'
    else
      echo 'cleanup: complete'
      rm -f .llm-take
    fi
  } >> "$log" 2>&1
  return "$failed"
}

case ${1:-} in
  verify) verify "${2:-}" ;;
  cleanup) cleanup ;;
  *)
    echo 'Usage: bash docs/tapes/llm-take.sh verify SLUG | cleanup' >&2
    exit 2
    ;;
esac
