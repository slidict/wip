#!/usr/bin/env bash
# Tracks one gateway publication as a GitHub Deployment of the release commit.
set -euo pipefail

run_url=$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID

set_status() {
    local id=$1 state=$2 description=$3
    gh api --method POST "repos/$GITHUB_REPOSITORY/deployments/$id/statuses" \
        -f state="$state" -f log_url="$run_url" -f description="${description:0:140}" > /dev/null
}

create() {
    local id
    id=$(jq -n --arg ref "$GITHUB_SHA" '{ref: $ref, environment: "gateway",
            auto_merge: false, required_contexts: [], description: "Egress gateway publication"}' |
        gh api --method POST "repos/$GITHUB_REPOSITORY/deployments" --input - --jq .id)
    # Output first, so the final job can close the deployment if the next call fails.
    printf 'id=%s\n' "$id" >> "$GITHUB_OUTPUT"
    set_status "$id" in_progress 'Building and checking amd64 and arm64'
}

finish() {
    local id=$1 state reasons
    if [[ $BUILD_RESULT == success && $PUBLISH_RESULT == success ]]; then
        state=success
        reasons='amd64 and arm64 passed all checks and were published'
    else
        if [[ $BUILD_RESULT == failure || $PUBLISH_RESULT == failure ]]; then
            state=failure
        else
            state=error
        fi
        # Name each unsuccessful job (one per platform) and its first failed step.
        reasons=$(gh api --paginate \
            "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/attempts/$GITHUB_RUN_ATTEMPT/jobs" \
            --jq '.jobs[]
                | select((.name | startswith("build (")) or .name == "publish")
                | select(.conclusion != "success")
                | "\(.name): \([.steps[]? | select(.conclusion == "failure" or .conclusion == "cancelled") | .name][0] // .conclusion)"' |
            paste -s -d ';' -) || reasons=
        reasons=${reasons:-"build: $BUILD_RESULT; publish: $PUBLISH_RESULT"}
    fi
    set_status "$id" "$state" "$reasons"
    printf 'Deployment %s: %s - %s\n' "$id" "$state" "$reasons" | tee -a "$GITHUB_STEP_SUMMARY"
}

command=${1:?usage: deployment.sh create|finish ID}
shift
case $command in
    create) create ;;
    finish) finish "$@" ;;
    *) echo "unknown command: $command" >&2; exit 2 ;;
esac
