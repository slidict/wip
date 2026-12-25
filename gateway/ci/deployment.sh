#!/usr/bin/env bash
# Tracks one gateway publication attempt as a GitHub Deployment of the release commit.
set -euo pipefail

run=${PUBLICATION_RUN:-$GITHUB_RUN_ID}
attempt=${PUBLICATION_ATTEMPT:-$GITHUB_RUN_ATTEMPT}
sha=${PUBLICATION_SHA:-$GITHUB_SHA}
run_url=$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$run/attempts/$attempt
deployments=repos/$GITHUB_REPOSITORY/deployments
jobs=repos/$GITHUB_REPOSITORY/actions/runs/$run/attempts/$attempt/jobs

set_status() {
    local id=$1 state=$2 description=$3 url=${4:-$run_url}
    gh api --method POST "$deployments/$id/statuses" \
        -f state="$state" -f log_url="$url" -f description="${description:0:140}" > /dev/null
}

# The SHA alone cannot distinguish two dispatches or reruns of one commit.
find_id() {
    gh api --paginate "$deployments?sha=$sha&environment=gateway&per_page=100" |
        jq -sr --arg run "$run" --arg attempt "$attempt" '
            [.[][] | select(.payload | if type == "string" then fromjson? else . end
                | objects | .run == $run and .attempt == $attempt)][0].id // empty'
}

create_deployment() {
    local id
    id=$(jq -n --arg ref "$sha" --arg run "$run" --arg attempt "$attempt" \
        '{ref: $ref, environment: "gateway", payload: {run: $run, attempt: $attempt},
          auto_merge: false, required_contexts: [], description: "Egress gateway publication"}' |
        gh api --method POST "$deployments" --input - --jq .id) || return 1
    [[ $id =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "$id"
}

create() {
    local id
    id=$(create_deployment)
    printf 'id=%s\n' "$id" >> "$GITHUB_OUTPUT"
    set_status "$id" in_progress 'Building and checking amd64 and arm64'
}

# Reads the attempt's jobs on stdin. Succeeds when the changes job found no
# gateway changes, so the attempt deliberately builds and publishes nothing.
no_gateway_change() {
    jq -se 'any(.[].jobs[]; .name == "gateway changes" and .conclusion == "success" and
        any(.steps[]?; .name == "Gateway files changed" and .conclusion == "skipped"))' > /dev/null
}

# Prints the attempt's jobs. A partial rerun does not list the jobs it kept, so
# add the changes job from the latest earlier attempt when this one has none.
attempt_jobs() {
    local jobs_json
    jobs_json=$(gh api --paginate "$jobs") || return 1
    printf '%s\n' "$jobs_json"
    if ! jq -se 'any(.[].jobs[]; .name == "gateway changes")' <<< "$jobs_json" > /dev/null; then
        gh api --paginate "repos/$GITHUB_REPOSITORY/actions/runs/$run/jobs?filter=all&per_page=100" |
            jq -sc --argjson attempt "$attempt" '
                {jobs: [[.[].jobs[] | select(.name == "gateway changes" and .run_attempt <= $attempt)]
                        | max_by(.run_attempt) // empty]}' || return 1
    fi
}

# Reads the attempt's jobs on stdin. Succeeds while the changes job has not finished.
changes_pending() {
    jq -se 'any(.[].jobs[]; .name == "gateway changes" and .status != "completed")' > /dev/null
}

# Rerunning just the pinned scan or a status job is not a publication.
retry() {
    local i id jobs_json pending=0
    for ((i=0; i<30; i++)); do
        # A transient API failure must not drop the deployment for this attempt.
        if ! jobs_json=$(attempt_jobs); then
            sleep 5
            continue
        fi
        # A candidate without gateway changes has no publication to track.
        if no_gateway_change <<< "$jobs_json"; then
            return
        fi
        # A queued changes job does not use up the attempts, but the builds wait
        # at most ten minutes for the deployment, so stop waiting by then.
        if changes_pending <<< "$jobs_json" && ((++pending < 120)); then
            ((i--)) || true
            sleep 5
            continue
        fi
        if jq -se '
            any(.[].jobs[]; (.name == "deployment" or (.name | startswith("build (")) or .name == "gateway evidence" or .name == "publish")
                and .status != "completed")' <<< "$jobs_json" > /dev/null; then
            id=$(find_id)
            if [[ -z $id ]]; then create; fi
            return
        fi
        if [[ $(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$run/attempts/$attempt" --jq .status) == completed ]]; then
            return
        fi
        sleep 5
    done
}

wait_for_deployment() {
    local id i
    # The companion workflow can queue for a while before creating the deployment.
    for ((i=0; i<120; i++)); do
        id=$(find_id)
        if [[ -n $id ]] && [[ $(gh api "$deployments/$id/statuses" --jq '.[0].state') == in_progress ]]; then
            return
        fi
        sleep 5
    done
    echo "::error::No active gateway deployment for run $run attempt $attempt"
    return 1
}

finish() {
    local id=$1 state reasons url=$run_url details
    if [[ $BUILD_RESULT == cancelled || $PUBLISH_RESULT == cancelled ]]; then
        state=error
        reasons='Publication cancelled'
    elif [[ $BUILD_RESULT == success && $PUBLISH_RESULT == success ]]; then
        state=success
        reasons='amd64 and arm64 passed all checks and were published'
    elif [[ $BUILD_RESULT == failure || ${EVIDENCE_RESULT:-} == failure || $PUBLISH_RESULT == failure ]]; then
        state=failure
        reasons="build: $BUILD_RESULT; evidence: ${EVIDENCE_RESULT:-unknown}; publish: $PUBLISH_RESULT"
    else
        state=error
        reasons="build: $BUILD_RESULT; evidence: ${EVIDENCE_RESULT:-unknown}; publish: $PUBLISH_RESULT"
    fi
    if [[ $state != success ]]; then
        # Prefer the failing job over its skipped dependants. Failure to read
        # the diagnostics must not prevent posting the terminal state.
        details=$(gh api --paginate "$jobs" | jq -sc '
            [.[].jobs[] | select(.name == "gateway changes" or .name == "deployment" or (.name | startswith("build ("))
                or .name == "gateway evidence" or .name == "publish")
             | select(.conclusion != "success" and .conclusion != null)
             | [.steps[]? | select(.conclusion == "failure" or .conclusion == "cancelled") | .name] as $failed
             | {url: .html_url, skipped: (.conclusion == "skipped"),
                reason: "\(.name): \(if $failed == [] then .conclusion else $failed | join(", ") end)"}]
            | sort_by(.skipped)') || details='[]'
        if [[ -n $details && $details != '[]' ]]; then
            url=$(jq -r --arg run "$run_url" '.[0].url // $run' <<< "$details")
            if [[ $reasons == 'Publication cancelled' ]]; then
                reasons+='; '
            else
                reasons=
            fi
            reasons+=$(jq -r 'map(.reason) | join("; ")' <<< "$details")
        fi
    fi
    set_status "$id" "$state" "$reasons" "$url"
    if [[ -n ${details:-} ]]; then
        jq -r '.[] | "- [\(.reason)](\(.url))"' <<< "$details" >> "$GITHUB_STEP_SUMMARY"
    fi
    printf 'Deployment %s: %s - %s\n' "$id" "$state" "$reasons" | tee -a "$GITHUB_STEP_SUMMARY"
}

# Runs independently of the publication workflow, even when its runner was
# terminated before the deployment ID or final status could be written.
recover() {
    local id state= jobs_json
    id=$(find_id)
    if [[ -n $id ]]; then
        state=$(gh api "$deployments/$id/statuses" --jq '.[0].state')
    else
        # A main publication can be cancelled before GitHub lists any jobs.
        # Only retries can be limited to the pinned scan or status job.
        jobs_json=$(attempt_jobs) || jobs_json=
        if no_gateway_change <<< "$jobs_json"; then
            return 0
        fi
        if [[ $attempt != 1 ]]; then
            jq -se 'any(.[].jobs[]; .name == "deployment" or (.name | startswith("build (")) or .name == "gateway evidence" or .name == "publish")' \
                <<< "$jobs_json" > /dev/null || return 0
        fi
        id=$(create_deployment)
    fi
    # A final state was posted by the status job. Cancelling a job that runs
    # after it, such as the pinned scan, does not undo a finished publication.
    case $state in
        success|failure|error|inactive) return 0 ;;
    esac
    if [[ $PUBLICATION_CONCLUSION == cancelled ]]; then
        BUILD_RESULT=cancelled PUBLISH_RESULT=cancelled finish "$id"
    else
        # A successful publish requires both builds, even on a publish-only retry.
        jobs_json=$(gh api --paginate "$jobs") || jobs_json=
        PUBLISH_RESULT=$(jq -sr '[.[].jobs[] | select(.name == "publish")][0].conclusion // "unknown"' <<< "$jobs_json")
        EVIDENCE_RESULT=$(jq -sr '[.[].jobs[] | select(.name == "gateway evidence")][0].conclusion // "unknown"' <<< "$jobs_json")
        BUILD_RESULT=$(jq -sr '[.[].jobs[] | select(.name | startswith("build (")) | .conclusion]
            | if any(. == "failure") then "failure"
              elif any(. != "success") then "error"
              else "success" end' <<< "$jobs_json")
        finish "$id"
    fi
}

case ${1:?usage: deployment.sh create|retry|wait|finish|recover} in
    create) create ;;
    retry) retry ;;
    wait) wait_for_deployment ;;
    finish)
        # A partial rerun can inherit the first attempt's job outputs.
        id=${DEPLOYMENT_ID:-}
        if [[ $attempt != 1 || -z $id ]]; then id=$(find_id); fi
        if [[ -n $id ]]; then finish "$id"; fi ;;
    recover) recover ;;
    *) echo "unknown command: $1" >&2; exit 2 ;;
esac
