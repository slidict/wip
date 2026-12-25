#!/usr/bin/env bash
# Decides whether a run must check the gateway, and reports one required
# result (`gateway-gate`) for every pull request and merge queue candidate.
set -euo pipefail

# Gateway files and the workflows that build and publish them.
is_gateway_path() {
    case $1 in
        gateway/*|.github/workflows/egress-gateway*.yml) return 0 ;;
        *) return 1 ;;
    esac
}

changes() {
    local event=${GITHUB_EVENT_NAME:?} range list changed=false file
    case $event in
        # Pushes are already filtered by path. A dispatch always checks the gateway.
        push|workflow_dispatch) changed=true ;;
        # The schedule only scans the pinned image.
        schedule) ;;
        # Same comparison as the paths filter: the PR head against its merge base.
        pull_request) range="${BASE_SHA:?}...${HEAD_SHA:?}" ;;
        merge_group) range="${BASE_SHA:?}..${HEAD_SHA:?}" ;;
        *) echo "::error::Unsupported event: $event" >&2; return 1 ;;
    esac
    if [[ -n ${range:-} ]]; then
        list=$(mktemp)
        # Without rename detection, a file moved out of gateway/ still counts.
        git diff -z --name-only --no-renames "$range" -- > "$list" ||
            { rm -f "$list"; echo "::error::Could not list the files changed in $range" >&2; return 1; }
        while IFS= read -r -d '' file; do
            if is_gateway_path "$file"; then
                changed=true
                echo "Gateway change: $file"
            fi
        done < "$list"
        rm -f "$list"
    fi
    printf 'changed=%s\n' "$changed" >> "$GITHUB_OUTPUT"
    printf 'Gateway changed: %s\n' "$changed" | tee -a "$GITHUB_STEP_SUMMARY"
}

gate() {
    local problems=()
    if [[ ${CHANGES_RESULT:-} != success ]]; then
        problems+=("gateway changes: ${CHANGES_RESULT:-unknown}")
    elif [[ ${CHANGED:-} == false ]]; then
        # Nothing to build. Anything other than skipped means the run went wrong.
        [[ ${BUILD_RESULT:-} == skipped ]] || problems+=("build: ${BUILD_RESULT:-unknown} without a gateway change")
        [[ ${EVIDENCE_RESULT:-} == skipped ]] || problems+=("gateway evidence: ${EVIDENCE_RESULT:-unknown} without a gateway change")
    elif [[ ${CHANGED:-} == true ]]; then
        # The build result covers both matrix entries: success only if amd64 and arm64 passed.
        [[ ${BUILD_RESULT:-} == success ]] || problems+=("build (amd64, arm64): ${BUILD_RESULT:-unknown}")
        [[ ${EVIDENCE_RESULT:-} == success ]] || problems+=("gateway evidence: ${EVIDENCE_RESULT:-unknown}")
    else
        problems+=("gateway changes: unexpected output '${CHANGED:-}'")
    fi
    if ((${#problems[@]})); then
        printf '::error::%s\n' "${problems[@]}"
        printf -- '- %s\n' "${problems[@]}" >> "$GITHUB_STEP_SUMMARY"
        return 1
    fi
    if [[ $CHANGED == true ]]; then
        echo 'amd64 and arm64 passed with complete evidence' | tee -a "$GITHUB_STEP_SUMMARY"
    else
        echo 'No gateway change; the gateway builds were not needed' | tee -a "$GITHUB_STEP_SUMMARY"
    fi
}

case ${1:?usage: gate.sh changes|gate} in
    changes) changes ;;
    gate) gate ;;
    *) echo "unknown command: $1" >&2; exit 2 ;;
esac
