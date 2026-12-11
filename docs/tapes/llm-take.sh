#!/usr/bin/env bash
# Verification and cleanup of the local AI takes (wip-help-ai, wip-init-ai), run from the
# recording directory after VHS, whether the take succeeded or not.
#   bash docs/tapes/llm-take.sh verify SLUG  # the visible wip command exited 0 and did what was asked
#   bash docs/tapes/llm-take.sh cleanup      # remove both sandboxes, the volume, the networks
# cleanup appends what it removed and what is left to llm-cleanup.log. Its per-command limits
# add up to 510 seconds (3 x 120 to destroy, 5 x 30 to check); verify's to 180 (3 x 60).
set -uo pipefail
# Git Bash would rewrite the container paths below for the native wip.exe.
export MSYS_NO_PATHCONV=1
config=llm.yml
log=llm-cleanup.log
namespace=wip-tapes

hash40() {
  printf '%s' "$1" | sha256sum | cut -c1-40
}

# What the help answer must say: the command the manual gives for "How do I stop a sandbox?"
# (it stops the container and keeps it and its mounts). Checked as a fixed string on the
# captured answer with whitespace runs folded to one space, so a line break inside it does
# not matter.
help_answer_pattern='wip sandbox stop'
# The only top-level keys the init request allows, sorted.
init_keys='container dependencies mode version'

# Runs a command in llm, bounded, without the carriage returns wslc adds.
in_llm() {
  timeout 60 wip --config "$config" sandbox exec --timeout 30 llm -- "$@" | tr -d '\r'
}

# The visible command's exit status and output, which the tape leaves in the container
# (/tmp/take.status from the hidden teardown, /tmp/take.out from tee), then what the take
# must have produced. The output goes to the take log whether or not the checks pass.
verify() {
  local slug=${1:?Usage: llm-take.sh verify SLUG} status output folded saved keys
  case $slug in
    wip-help-ai|wip-init-ai) ;;
    *)
      printf 'unknown local AI take: %s\n' "$slug" >&2
      return 2
      ;;
  esac
  status=$(in_llm cat /tmp/take.status | tr -d '\n')
  output=$(in_llm cat /tmp/take.out)
  printf '%s: output of the visible command:\n%s\n' "$slug" "${output:-(none)}"
  # The init take's teardown writes "early" when wip ended before its save question: the
  # typed y then ran in the shell, so wip's own status is gone and its output above says why.
  if [[ $status == early ]]; then
    printf '%s: wip exited before its save question (its output is above)\n' "$slug" >&2
    return 1
  fi
  if [[ $status != 0 ]]; then
    printf '%s: the visible command exited %s (124: timeout), or the take did not finish\n' \
      "$slug" "${status:-nothing}" >&2
    return 1
  fi
  case $slug in
    wip-help-ai)
      if ! grep -q 'manual: cached' <<< "$output"; then
        echo 'wip-help-ai: the answer was not grounded in the cached manual' >&2
        return 1
      fi
      # Folded first, not piped: grep -q stops at the first match, and a tr still writing a
      # long answer would then fail the pipeline with SIGPIPE under pipefail.
      folded=$(tr -s '[:space:]' ' ' <<< "$output")
      if ! grep -qF -- "$help_answer_pattern" <<< "$folded"; then
        printf 'wip-help-ai: the answer does not name `%s`\n' "$help_answer_pattern" >&2
        return 1
      fi
      ;;
    wip-init-ai)
      saved=$(in_llm cat /work/demo-app/wip.yml)
      if [[ -z $saved ]]; then
        echo 'wip-init-ai: the generated wip.yml was not saved' >&2
        return 1
      fi
      # wip validated it before saving; the take log keeps it.
      printf 'wip-init-ai: saved /work/demo-app/wip.yml:\n%s\n' "$saved"
      # The request asks for these keys only: an empty sync: still turns sync on. Every
      # unindented line that is not a comment or a document marker counts, its key without
      # quotes or spaces, so "sync": {} and sync : {} count as sync. A line that is not a
      # key: value pair keeps its whole text and fails the comparison.
      keys=$(grep -vE '^([[:space:]]|#|---|\.\.\.|$)' <<< "$saved" | sed -E 's/^([^:]*):.*$/\1/' |
        tr -d "\"' \t" | sort -u | paste -sd ' ' -)
      if [[ $keys != "$init_keys" ]]; then
        printf 'wip-init-ai: top-level keys are "%s", the request allows only "%s"\n' "$keys" "$init_keys" >&2
        return 1
      fi
      local expected
      for expected in 'image: "?node:20"?$' 'workdir: "?/app"?$' '\.:/app' 'command: "?npm start"?$' '3000:3000'; do
        if ! grep -Eq -- "$expected" <<< "$saved"; then
          printf 'wip-init-ai: the saved wip.yml does not match the request (%s)\n' "$expected" >&2
          return 1
        fi
      done
      ;;
  esac
  printf '%s: the visible command exited 0 and its result matches the request\n' "$slug"
}

cleanup() {
  local failed=0 sandbox state networks containers name gateway
  {
    printf '== cleanup %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    # Resource names come from the namespace and the declared names, so the fixture
    # addresses them even when preparation failed before installing it.
    [[ -f $config ]] || cp docs/tapes/llm.yml "$config"
    # llm first: llm-models is removed only once nothing references it.
    for sandbox in llm llm-pull; do
      if timeout 120 wip --config "$config" sandbox destroy "$sandbox"; then
        printf 'destroyed sandbox %s\n' "$sandbox"
      else
        printf 'could not destroy sandbox %s\n' "$sandbox"
      fi
    done
    if timeout 120 wip --config "$config" volume destroy llm-models; then
      echo 'destroyed volume llm-models'
    else
      echo 'could not destroy volume llm-models'
    fi

    # Check what is left rather than trust the exit codes above.
    for sandbox in llm llm-pull; do
      state=$(timeout 30 wip --config "$config" sandbox status "$sandbox" | cut -f2)
      printf 'sandbox %s: %s\n' "$sandbox" "${state:-unknown}"
      [[ $state == 'not found' ]] || failed=1
    done
    state=$(timeout 30 wip --config "$config" volume status llm-models | cut -f2)
    printf 'volume llm-models: %s\n' "${state:-unknown}"
    [[ $state == 'not found' ]] || failed=1
    # The backend names wip derives for the two declared networks, the egress uplink and
    # the gateway container (NetworkLifecycle.BackendName, EgressGateway).
    # The gateway is looked up by its full name in JSON: the table cuts names short.
    gateway="wip-g-$(hash40 "$namespace:gateway:llm-egress")"
    if networks=$(timeout 30 wslc network list) &&
      containers=$(timeout 30 wslc list --all --filter "name=$gateway" --format json); then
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
      # Older WSLC keeps a removed container as a deleted tombstone; wip treats it as gone.
      if grep -E "\"Names\": *\"$gateway\"" <<< "$containers" | grep -qvE '"State": *"deleted"'; then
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

# Both commands read and write files in the current directory and act on the wip-tapes
# namespace, so they run only in the recording directory, as prepare.sh does.
if [[ ${1:-} == verify || ${1:-} == cleanup ]] && [[ ! -f .wip-tapes-recording ]]; then
  echo 'Run this from the recording directory (README.md), which has .wip-tapes-recording.' >&2
  exit 2
fi
case ${1:-} in
  verify) verify "${2:-}" ;;
  cleanup) cleanup ;;
  *)
    echo 'Usage: bash docs/tapes/llm-take.sh verify SLUG | cleanup' >&2
    exit 2
    ;;
esac
