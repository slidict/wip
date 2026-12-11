#!/usr/bin/env bash
# Verification and cleanup of the local AI takes (wip-help-ai, wip-init-ai), run from the
# recording directory after VHS, whether the take succeeded or not.
#   bash docs/tapes/llm-take.sh verify SLUG  # the visible wip command exited 0 and did what was asked
#   bash docs/tapes/llm-take.sh cleanup      # remove both sandboxes, the volume, the networks
# cleanup appends what it removed and what is left to llm-cleanup.log. It destroys under 120
# seconds a command (3 x 120), then checks under 30 seconds a command (7 x 30): a check that
# times out is tried again, up to 3 attempts, while cleanup stays 20 seconds inside
# LLM_CLEANUP_TIMEOUT_SECONDS (600 when unset), the workflow's limit on it. verify's
# per-command limits add up to 240 seconds (4 x 60).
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
# The one dependency the init request asks for, as key=value lines (list items as key[]=)
# in sorted order, from the dependencies block wip config prints.
init_dependency=$'app.command=npm start\napp.image=node:20\napp.ports[]=3000:3000\napp.volumes[]=.:/app\napp.workdir=/app'

# Checks the init take's saved wip.yml ($1) and wip config's output for it ($2) against the
# request: only the keys it names, and exactly the dependency it describes.
check_init() {
  local saved=$1 effective=$2 keys dependency line
  # An empty sync: still turns sync on, so the saved file's own top-level keys are compared,
  # not wip config's, which leaves out keys wip ignores. Every unindented line that is not a
  # comment or a document marker counts, its key without quotes or spaces, so "sync": {},
  # 'sync': {} and sync : {} count as sync. A line that is not a key: value pair keeps its
  # whole text and fails the comparison.
  keys=$(grep -vE '^([[:space:]]|#|---|\.\.\.|$)' <<< "$saved" | sed -E 's/^([^:]*):.*$/\1/' |
    tr -d "\"' \t" | sort -u | paste -sd ' ' -)
  if [[ $keys != "$init_keys" ]]; then
    printf 'wip-init-ai: top-level keys are "%s", the request allows only "%s"\n' "$keys" "$init_keys" >&2
    return 1
  fi
  for line in 'mode: container' 'container: app' 'sync: ~'; do
    if ! grep -qxF -- "$line" <<< "$effective"; then
      printf 'wip-init-ai: wip config does not show "%s"\n' "$line" >&2
      return 1
    fi
  done
  # The dependencies block, flattened: a name at two spaces, its keys at four, list items
  # as "- " at four. Names and keys must be plain words, so no key can spell the "[]" or
  # "=" of the encoding (a scalar key "ports[]" is not the list field ports). Anything else,
  # deeper nesting or a list of mappings included, comes out as "?" and fails.
  dependency=$(awk '
    /^dependencies:$/ { on = 1; next }
    !on { next }
    /^[^ ]/ { exit }
    /^  [A-Za-z0-9_]+:$/ { name = substr($0, 3, length($0) - 3); key = ""; next }
    /^    [A-Za-z0-9_]+:$/ { key = name "." substr($0, 5, length($0) - 5); next }
    /^    [A-Za-z0-9_]+: / { i = index($0, ": "); print name "." substr($0, 5, i - 5) "=" substr($0, i + 2); key = ""; next }
    key != "" && /^    - [^ ]/ && $0 !~ /^    - [^ ]*: / { print key "[]=" substr($0, 7); next }
    { print "?" $0 }
  ' <<< "$effective" | LC_ALL=C sort)
  if [[ $dependency != "$init_dependency" ]]; then
    printf 'wip-init-ai: the saved dependencies do not match the request:\n%s\n' "$dependency" >&2
    return 1
  fi
}

# Runs a command in llm, bounded, without the carriage returns wslc adds.
in_llm() {
  timeout 60 wip --config "$config" sandbox exec --timeout 30 llm -- "$@" | tr -d '\r'
}

# The visible command's exit status and output, which the tape leaves in the container
# (/tmp/take.status from the image's timeout, /tmp/take.out from tee), then what the take
# must have produced. The output goes to the take log whether or not the checks pass.
verify() {
  local slug=${1:?Usage: llm-take.sh verify SLUG} status output folded saved effective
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
      # wip config prints the file as wip parsed it, quoting and flow style normalized.
      if ! effective=$(in_llm wip --config /work/demo-app/wip.yml config) || [[ -z $effective ]]; then
        echo 'wip-init-ai: wip config could not read the saved wip.yml' >&2
        return 1
      fi
      check_init "$saved" "$effective" || return 1
      ;;
  esac
  printf '%s: the visible command exited 0 and its result matches the request\n' "$slug"
}

# Runs one of cleanup's checks under a 30-second limit and prints its output. One slow wslc
# or PowerShell start must not fail the cleanup, so a check that timed out (124) runs again,
# up to 3 attempts, each also bounded by what is left before check_deadline. Returns the
# last attempt's status: 124 when every attempt timed out or no time was left.
check_bounded() {
  local attempt limit output status=124
  for attempt in 1 2 3; do
    limit=$(( check_deadline - SECONDS ))
    (( limit <= 30 )) || limit=30
    if (( limit <= 0 )); then
      printf 'no time left to check: %s\n' "$*" >&2
      break
    fi
    status=0
    output=$(timeout "$limit" "$@") || status=$?
    (( status == 124 )) || break
    printf 'timed out after %s seconds (attempt %s of 3): %s\n' "$limit" "$attempt" "$*" >&2
  done
  if (( status != 124 )); then
    printf '%s\n' "$output"
  fi
  return "$status"
}

cleanup() {
  local failed=0 sandbox state name label kind backend present
  check_deadline=$(( ${LLM_CLEANUP_TIMEOUT_SECONDS:-600} - 20 ))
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
      state=$(check_bounded wip --config "$config" sandbox status "$sandbox" | cut -f2)
      printf 'sandbox %s: %s\n' "$sandbox" "${state:-unknown}"
      [[ $state == 'not found' ]] || failed=1
    done
    state=$(check_bounded wip --config "$config" volume status llm-models | cut -f2)
    printf 'volume llm-models: %s\n' "${state:-unknown}"
    [[ $state == 'not found' ]] || failed=1
    # The backend names wip derives for the two declared networks, the egress uplink and
    # the gateway container (NetworkLifecycle.BackendName, EgressGateway). wslc-present.ps1
    # reads wslc's JSON as wip does: the table output can cut these names short.
    for name in \
      "network llm-internal:network:wip-n-$(hash40 "$namespace:network:llm-internal")" \
      "network llm-egress:network:wip-n-$(hash40 "$namespace:network:llm-egress")" \
      "uplink of llm-egress:network:wip-n-$(hash40 "$namespace:uplink:llm-egress")" \
      "gateway of llm-egress:container:wip-g-$(hash40 "$namespace:gateway:llm-egress")"; do
      IFS=: read -r label kind backend <<< "$name"
      present=0
      check_bounded powershell -NoProfile -ExecutionPolicy Bypass -File docs/tapes/wslc-present.ps1 \
        -Kind "$kind" -Name "$backend" || present=$?
      case $present in
        0) printf '%s: still exists\n' "$label"; failed=1 ;;
        1) printf '%s: removed\n' "$label" ;;
        *) printf '%s: could not check (exit %s)\n' "$label" "$present"; failed=1 ;;
      esac
    done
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
  # The init take's check alone, on files: SAVED is a wip.yml, EFFECTIVE its wip config output.
  check-init) check_init "$(< "${2:?Usage: llm-take.sh check-init SAVED EFFECTIVE}")" "$(< "${3:?Usage: llm-take.sh check-init SAVED EFFECTIVE}")" ;;
  *)
    echo 'Usage: bash docs/tapes/llm-take.sh verify SLUG | cleanup | check-init SAVED EFFECTIVE' >&2
    exit 2
    ;;
esac
