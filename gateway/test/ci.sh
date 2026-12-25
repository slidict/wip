#!/usr/bin/env bash
# Exercise the evidence and deployment logic offline with synthetic OCI blobs
# and API responses. No registry, GitHub credentials or Docker daemon required.
set -euo pipefail

ci=$(cd "$(dirname "$0")/../ci" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
export GITHUB_SHA=abc GITHUB_SERVER_URL=https://github.test GITHUB_REPOSITORY=org/repo
export GITHUB_RUN_ID=11 GITHUB_RUN_ATTEMPT=1 GITHUB_OUTPUT=$work/output GITHUB_STEP_SUMMARY=$work/summary

reject() {
    if "$@" > failure.log 2>&1; then
        echo "Expected failure: $*" >&2
        exit 1
    fi
}

digest() {
    sha256sum "$1" | awk '{print "sha256:" $1}'
}

docker() {
    case "$*" in
        'image inspect '*)
            jq -n --arg user "${IMPORTED_USER:-0}" '[{Id:"local-id", RootFS:{Layers:["layer"]},
                Config:{Entrypoint:["gateway"], User:$user, Cmd:null}}]' ;;
        'run '*'/etc/apk/repositories') echo 'https://example.test/alpine/main' ;;
        'run '*'/lib/apk/db/installed')
            if [[ ${MISSING_VERSION:-} == yes ]]; then
                echo 'P:busybox-binsh'
                return
            fi
            case "$*" in
                *:base*|*alpine:old*) printf 'P:busybox-binsh\nV:1.38.0-r9\n\nP:old\nV:1-r0\n' ;;
                *) printf 'P:busybox-binsh\nV:1.38.0-r12\n\nP:new\nV:1-r0\n' ;;
            esac ;;
        'buildx build '*|'buildx imagetools create '*) ;;
        *) return 1 ;;
    esac
}

skopeo() {
    case "$*" in
        'inspect --raw docker://docker.io/library/alpine@'*) cat "${3##*@}" ;;
        'inspect --raw docker://registry.test/gateway:sha-abc-'*) cat "remote-${3##*-}" ;;
        'inspect --raw docker://registry.test/gateway:sha-abc') cat index.json ;;
        'copy oci:image docker-daemon:'*|'copy --preserve-digests oci:images/'*) ;;
        *) return 1 ;;
    esac
}
export -f docker skopeo

# Use actual Git objects for the previous gateway tree.
git init -q
mkdir gateway images
for side in old new; do
    jq -n --arg side "$side" '{manifests: ["amd64", "arm64"] | map({
        platform: {os: "linux", architecture: .}, digest: ("sha256:" + ("a"*64)), annotations: {side: $side}})}' > base
    pin=$(digest base)
    mv base "$pin"
    echo "FROM alpine:$side@$pin" > gateway/Dockerfile
    if [[ $side == old ]]; then
        git add gateway
        BEFORE_SHA=$(git write-tree)
        export BEFORE_SHA
    fi
done

for arch in amd64 arm64; do
    blobs=image/blobs/sha256
    mkdir -p "$blobs"
    jq -n --arg arch "$arch" '{os:"linux", architecture:$arch, rootfs:{diff_ids:["layer"]},
        config:{Entrypoint:["gateway"], User:"0"}}' > config
    config=$(digest config)
    mv config "$blobs/${config#*:}"
    echo "layer-$arch" > layer
    layer=$(digest layer)
    mv layer "$blobs/${layer#*:}"
    jq -n --arg c "$config" --arg l "$layer" '{config:{digest:$c}, layers:[{digest:$l}]}' > "remote-$arch"
    manifest=$(digest "remote-$arch")
    cp "remote-$arch" "$blobs/${manifest#*:}"
    jq -n --arg m "$manifest" '{manifests:[{digest:$m}]}' > image/index.json
    bash "$ci/evidence.sh" image gateway:test-"$arch" "$arch"
    grep -Fx "$arch=$manifest" "$GITHUB_OUTPUT"
    jq -e --arg m "$manifest" '.manifest_digest == $m and .commit == "abc"' evidence/image.json
    bash "$ci/evidence.sh" base-change "$arch"
    jq -e '.source == "docker.io/library/alpine" and .annotations.side == "old"' evidence/base-change/old.json
    diff -u <(printf 'added\tnew\t-\t1-r0\nchanged\tbusybox-binsh\t1.38.0-r9\t1.38.0-r12\nremoved\told\t1-r0\t-\n') \
        evidence/base-change/gateway-packages.diff.tsv
    mv image "images/$arch"
    bash "$ci/evidence.sh" verify "images/$arch" "$arch" "$manifest"
    bash "$ci/evidence.sh" push registry.test/gateway "$arch" "$manifest"
done

# After a force push, the previous tip is not fetched. Fall back to the first parent.
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.test
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.test
parent=$(git commit-tree "$BEFORE_SHA" -m old)
git add gateway
git update-ref HEAD "$(git commit-tree "$(git write-tree)" -p "$parent" -m new)"
rm -r evidence/base-change
BEFORE_SHA=$(printf '1%.0s' {1..40}) bash "$ci/evidence.sh" base-change arm64
grep -Fx "$parent" evidence/base-change/base-commit.txt

cp -r images/arm64 image
IMPORTED_USER=1000 reject bash "$ci/evidence.sh" image gateway:test-arm64 arm64
grep -F 'Docker imported a different gateway image' failure.log
MISSING_VERSION=yes reject bash "$ci/evidence.sh" image gateway:test-arm64 arm64
echo 'FROM alpine:new' > gateway/Dockerfile
reject bash "$ci/evidence.sh" image gateway:test-arm64 arm64
echo '{"manifests":[]}' > missing
missing=$(digest missing)
mv missing "$missing"
echo "FROM alpine:new@$missing" > gateway/Dockerfile
reject bash "$ci/evidence.sh" image gateway:test-arm64 arm64

amd64=$(digest remote-amd64)
arm64=$(digest remote-arm64)
jq -n --arg a "$amd64" --arg b "$arm64" '{manifests:[
    {platform:{os:"linux",architecture:"arm64"},digest:$b},
    {platform:{os:"linux",architecture:"amd64"},digest:$a}]}' > index.json
bash "$ci/evidence.sh" index registry.test/gateway "$amd64" "$arm64"
jq -e --arg d "$(digest index.json)" '.reference == ("registry.test/gateway@" + $d)' evidence/published.json
reject bash "$ci/evidence.sh" index registry.test/gateway "$arm64" "$amd64"
reject bash "$ci/evidence.sh" verify images/arm64 arm64 "$amd64"
reject bash "$ci/evidence.sh" verify images/arm64 amd64 "$arm64"
echo invalid >> "images/arm64/blobs/sha256/${layer#*:}"
reject bash "$ci/evidence.sh" verify images/arm64 arm64 "$arm64"
echo changed >> remote-arm64
reject bash "$ci/evidence.sh" push registry.test/gateway arm64 "$arm64"

# The aggregate check accepts complete passing evidence for both platforms only.
platform_evidence() {
    local dir=collected/gateway-evidence-$1-$2 manifest
    mkdir -p "$dir"
    echo "{\"arch\":\"$1\"}" > "$dir/manifest-$1.json"
    manifest=$(digest "$dir/manifest-$1.json")
    jq -n --arg platform "linux/$1" --arg digest "$manifest" '{commit: "abc", head_commit: "head",
        platform: $platform, image_id: "local-id", manifest_digest: $digest,
        base_image: "alpine@sha256:base", base_platform_digest: "sha256:platform"}' > "$dir/image.json"
    jq -n --arg platform "linux/$1" '{commit: "abc", platform: $platform,
        build: "success", smoke_test: "success", trivy: "success", job: "success"}' > "$dir/result.json"
    for file in image-id.txt packages.tsv apk-repositories.txt base.json base-upstream-index.json smoke.log; do
        echo x > "$dir/$file"
    done
    echo '{"bomFormat":"CycloneDX","components":[{}]}' > "$dir/sbom.cdx.json"
    echo '{"Metadata":{"OS":{"Family":"alpine"}}}' > "$dir/trivy.json"
}
rm -rf evidence
export BUILD_RESULT=success HEAD_SHA=head
platform_evidence amd64 1
reject bash "$ci/evidence.sh" aggregate collected
grep -F 'linux/arm64: no evidence' failure.log
jq -e '.passed == false and .problems == ["linux/arm64: no evidence"]' evidence/summary.json
# A rerun of one platform leaves the other platform's evidence from an earlier attempt.
platform_evidence arm64 1
jq '.smoke_test = "failure"' collected/gateway-evidence-arm64-1/result.json > result
mv result collected/gateway-evidence-arm64-1/result.json
reject bash "$ci/evidence.sh" aggregate collected
grep -F 'result.json does not record a pass' failure.log
platform_evidence arm64 2
mkdir -p collected/gateway-evidence-publish-1 collected/gateway-evidence-summary-1
bash "$ci/evidence.sh" aggregate collected
jq -e '.passed and .commit == "abc" and .head_commit == "head" and
    ([.platforms[].artifact] == ["gateway-evidence-amd64-1", "gateway-evidence-arm64-2"])' evidence/summary.json
grep -F 'amd64 and arm64 passed' "$GITHUB_STEP_SUMMARY"
BUILD_RESULT=failure reject bash "$ci/evidence.sh" aggregate collected
grep -F 'build: failure' failure.log
HEAD_SHA=other reject bash "$ci/evidence.sh" aggregate collected
grep -F 'image.json does not match this candidate' failure.log
GITHUB_SHA=other reject bash "$ci/evidence.sh" aggregate collected
grep -F 'result.json does not record a pass for other' failure.log
rm collected/gateway-evidence-arm64-2/smoke.log
reject bash "$ci/evidence.sh" aggregate collected
grep -F 'missing smoke.log' failure.log
platform_evidence arm64 2
echo '{"arch":"changed"}' > collected/gateway-evidence-arm64-2/manifest-arm64.json
reject bash "$ci/evidence.sh" aggregate collected
grep -F 'linux/arm64: manifest does not match' failure.log
platform_evidence arm64 2
mkdir collected/gateway-evidence-arm64-2/base-change
reject bash "$ci/evidence.sh" aggregate collected
grep -F 'missing base-change/old.json' failure.log
rm -r collected/gateway-evidence-arm64-2/base-change
jq '.base_image = "alpine@sha256:other"' collected/gateway-evidence-arm64-2/image.json > image.json
mv image.json collected/gateway-evidence-arm64-2/image.json
reject bash "$ci/evidence.sh" aggregate collected
grep -F 'linux/arm64: different base image' failure.log
unset BUILD_RESULT HEAD_SHA

gh() {
    case "$*" in
        *'POST repos/org/repo/deployments --input -'*) cat > request; echo 23 ;;
        *'POST repos/org/repo/deployments/'*) printf '%s\n' "$@" > status ;;
        *'deployments?sha=abc&environment=gateway'*) cat deployments ;;
        *'/statuses --jq '*) echo "${LAST_STATUS:-in_progress}" ;;
        *'/jobs') cat jobs ;;
        *) return 1 ;;
    esac
}
export -f gh
echo '[{"id":23,"payload":{"run":"11","attempt":"1"}},{"id":24,"payload":{"run":"11","attempt":"2"}}]' > deployments
bash "$ci/deployment.sh" create
jq -e '.environment == "gateway" and .ref == "abc" and .payload == {run:"11",attempt:"1"}' request
grep -Fx 'state=in_progress' status
grep -Fx 'id=23' "$GITHUB_OUTPUT"
export DEPLOYMENT_ID=23 BUILD_RESULT=success PUBLISH_RESULT=success
bash "$ci/deployment.sh" finish
grep -Fx 'state=success' status
cat > jobs <<'JSON'
{"jobs":[{"name":"publish","conclusion":"skipped","html_url":"https://github.test/skipped"},
{"name":"build (arm64)","conclusion":"failure","html_url":"https://github.test/failed",
 "steps":[{"name":"Trivy scan","conclusion":"failure"}]}]}
JSON
BUILD_RESULT=failure PUBLISH_RESULT=skipped bash "$ci/deployment.sh" finish
grep -Fx 'state=failure' status
grep -Fx 'log_url=https://github.test/failed' status
grep -F 'build (arm64): Trivy scan' status
rm status
PUBLICATION_CONCLUSION=failure bash "$ci/deployment.sh" recover
grep -Fx 'state=failure' status
grep -Fx 'log_url=https://github.test/failed' status
# Both pre-publication scans can fail in the same job.
cat > jobs <<'JSON'
{"jobs":[{"name":"publish","conclusion":"failure","html_url":"https://github.test/publish",
 "steps":[{"name":"Trivy scan amd64 before publishing","conclusion":"failure"},
          {"name":"Trivy scan arm64 before publishing","conclusion":"failure"}]}]}
JSON
PUBLISH_RESULT=failure bash "$ci/deployment.sh" finish
grep -Fx 'log_url=https://github.test/publish' status
grep -F 'Trivy scan amd64 before publishing, Trivy scan arm64 before publishing' status

# An initial publication can be cancelled before even the deployment job starts.
mv deployments saved-deployments
echo '[]' > deployments
echo '{"jobs":[]}' > jobs
rm status request
PUBLICATION_CONCLUSION=cancelled bash "$ci/deployment.sh" recover
grep -Fx 'state=error' status
grep -Fx 'log_url=https://github.test/org/repo/actions/runs/11/attempts/1' status
jq -e '.payload.attempt == "1"' request
mv saved-deployments deployments

# A skipped publication still needs a red deployment, but unrelated reruns do not.
echo '{"jobs":[{"name":"publish","conclusion":"skipped"}]}' > jobs
PUBLICATION_ATTEMPT=3 PUBLICATION_CONCLUSION=success bash "$ci/deployment.sh" recover
grep -Fx 'description=publish: skipped' status
grep -Fx 'state=error' status
rm status request
echo '{"jobs":[{"name":"scan-pinned (arm64)","conclusion":"cancelled"},{"name":"deployment-status","conclusion":"skipped"}]}' > jobs
PUBLICATION_ATTEMPT=3 PUBLICATION_CONCLUSION=cancelled bash "$ci/deployment.sh" recover
[[ ! -e request && ! -e status ]]

echo '{"jobs":[{"name":"deployment","conclusion":"cancelled"}]}' > jobs
PUBLICATION_ATTEMPT=3 PUBLICATION_CONCLUSION=cancelled bash "$ci/deployment.sh" recover
grep -Fx 'state=error' status
jq -e '.payload.attempt == "3"' request
echo '{"jobs":[]}' > jobs
PUBLISH_RESULT=skipped bash "$ci/deployment.sh" finish
grep -Fx 'state=error' status
# Incomplete evidence stops the publication and fails the deployment.
EVIDENCE_RESULT=failure PUBLISH_RESULT=skipped bash "$ci/deployment.sh" finish
grep -Fx 'state=failure' status
grep -Fx 'description=build: success; evidence: failure; publish: skipped' status
cat > jobs <<'JSON'
{"jobs":[{"name":"publish","conclusion":"skipped","html_url":"https://github.test/skipped"},
{"name":"gateway evidence","conclusion":"failure","html_url":"https://github.test/evidence",
 "steps":[{"name":"Check both platforms","conclusion":"failure"}]}]}
JSON
PUBLICATION_CONCLUSION=failure bash "$ci/deployment.sh" recover
grep -Fx 'state=failure' status
grep -Fx 'log_url=https://github.test/evidence' status
grep -F 'gateway evidence: Check both platforms' status
# A failed change check skips the builds and is linked as the cause.
cat > jobs <<'JSON'
{"jobs":[{"name":"build (amd64)","conclusion":"skipped","html_url":"https://github.test/skipped"},
{"name":"gateway changes","conclusion":"failure","html_url":"https://github.test/changes",
 "steps":[{"name":"Check for gateway changes","conclusion":"failure"}]}]}
JSON
BUILD_RESULT=skipped EVIDENCE_RESULT=skipped PUBLISH_RESULT=skipped bash "$ci/deployment.sh" finish
grep -Fx 'state=error' status
grep -Fx 'log_url=https://github.test/changes' status
grep -F 'gateway changes: Check for gateway changes' status
echo '{"jobs":[]}' > jobs
export PUBLICATION_ATTEMPT=2
bash "$ci/deployment.sh" wait
bash "$ci/deployment.sh" finish
grep -Fx 'repos/org/repo/deployments/24/statuses' status
# Cancelling the run after the status job finished keeps the final state.
rm status
PUBLICATION_CONCLUSION=cancelled LAST_STATUS=success bash "$ci/deployment.sh" recover
[[ ! -e status ]]
PUBLICATION_CONCLUSION=cancelled bash "$ci/deployment.sh" recover
grep -Fx 'state=error' status
echo '{"jobs":[{"name":"publish","conclusion":"success"}]}' > jobs
PUBLICATION_CONCLUSION=success bash "$ci/deployment.sh" recover
grep -Fx 'state=success' status
echo '{"jobs":[{"name":"publish","status":"queued"}]}' > jobs
PUBLICATION_ATTEMPT=4 bash "$ci/deployment.sh" retry
jq -e '.payload.attempt == "4"' request
unset PUBLICATION_ATTEMPT DEPLOYMENT_ID BUILD_RESULT PUBLISH_RESULT

# Change detection: every pull request runs, and only gateway changes build.
mkdir changes
(
    cd changes
    git init -q
    commit() { git add -A && git -c user.name=test -c user.email=test@example.test commit -qm "$1" && git rev-parse HEAD; }
    detect() {
        rm -f out
        GITHUB_OUTPUT=out bash "$ci/gate.sh" changes > /dev/null
        cat out
    }
    echo docs > README.md
    base=$(commit base)
    git checkout -qb feature
    echo more >> README.md
    docs=$(commit docs)
    # The base branch moving on does not count against the pull request.
    git checkout -q -
    mkdir gateway
    echo base-only > gateway/Dockerfile
    moved=$(commit moved)
    [[ $(GITHUB_EVENT_NAME=pull_request BASE_SHA=$moved HEAD_SHA=$docs detect) == changed=false ]]
    git checkout -q feature
    mkdir -p gateway/ci
    echo x > gateway/ci/new.sh
    gw=$(commit gateway)
    [[ $(GITHUB_EVENT_NAME=pull_request BASE_SHA=$moved HEAD_SHA=$gw detect) == changed=true ]]
    mkdir -p .github/workflows
    echo x > .github/workflows/egress-gateway-deployment.yml
    wf=$(commit workflow)
    [[ $(GITHUB_EVENT_NAME=merge_group BASE_SHA=$gw HEAD_SHA=$wf detect) == changed=true ]]
    echo x > .github/workflows/test.yml
    other=$(commit other)
    [[ $(GITHUB_EVENT_NAME=merge_group BASE_SHA=$wf HEAD_SHA=$other detect) == changed=false ]]
    # Moving a file out of gateway/ changes the gateway.
    git mv gateway/ci/new.sh new.sh
    out=$(commit out)
    [[ $(GITHUB_EVENT_NAME=pull_request BASE_SHA=$other HEAD_SHA=$out detect) == changed=true ]]
    [[ $(GITHUB_EVENT_NAME=push detect) == changed=true ]]
    [[ $(GITHUB_EVENT_NAME=workflow_dispatch detect) == changed=true ]]
    [[ $(GITHUB_EVENT_NAME=schedule detect) == changed=false ]]
    # An unknown commit or event fails instead of skipping the builds.
    GITHUB_EVENT_NAME=pull_request BASE_SHA=$base HEAD_SHA=$(printf '1%.0s' {1..40}) reject detect
    [[ ! -e out ]]
    GITHUB_EVENT_NAME=pull_request_target reject detect
    GITHUB_EVENT_NAME=pull_request reject detect
)

# The gate passes only for unchanged gateways or two passing platforms.
gate() {
    CHANGES_RESULT=$1 CHANGED=$2 BUILD_RESULT=$3 EVIDENCE_RESULT=$4 bash "$ci/gate.sh" gate
}
gate success false skipped skipped
gate success true success success
reject gate success true failure skipped
grep -F 'build (amd64, arm64): failure' failure.log
reject gate success true success failure
reject gate success true cancelled skipped
reject gate success true skipped skipped
reject gate success false cancelled skipped
reject gate success false skipped cancelled
reject gate failure '' skipped skipped
grep -F 'gateway changes: failure' failure.log
reject gate cancelled '' skipped skipped
reject gate success '' skipped skipped

echo "Gateway CI tests passed."
