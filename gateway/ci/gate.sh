#!/usr/bin/env bash
# Reports one always-running required result (`gateway-gate`) for every
# pull request, push and merge queue candidate.
set -euo pipefail

gate() {
    local problems=()
    if [[ ${CHANGES_RESULT:-} != success ]]; then
        problems+=("gateway changes: ${CHANGES_RESULT:-unknown}")
    elif [[ ${CHANGED:-} == false ]]; then
        # Nothing to build; the evidence check still runs and passes.
        [[ ${BUILD_RESULT:-} == skipped ]] || problems+=("build: ${BUILD_RESULT:-unknown} without a gateway change")
        [[ ${EVIDENCE_RESULT:-} == success ]] || problems+=("gateway evidence: ${EVIDENCE_RESULT:-unknown} without a gateway change")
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

case ${1:-gate} in
    gate) gate ;;
    *) echo "unknown command: $1" >&2; exit 2 ;;
esac
