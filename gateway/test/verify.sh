#!/usr/bin/env bash
# Collect independent results even when another check fails.
set -euo pipefail
arch=${1:?expected an architecture}
platform=linux/$arch
out=$RUNNER_TEMP/evidence/$arch
export TRIVY_CACHE_DIR="$RUNNER_TEMP/trivy"
image=wip-egress-gateway:test-$arch
mkdir -p "$out"

build() {
    local context=$1 tag=$2 dir=$3 ref digest
    mkdir -p "$dir"
    ref=$(awk 'toupper($1)=="FROM" {print $2; exit}' "$context/Dockerfile")
    digest=${ref##*@}
    [[ $digest =~ ^sha256:[a-f0-9]{64}$ ]]
    docker buildx imagetools inspect "$ref" --raw > "$dir/index.json"
    jq -e --arg arch "$arch" --arg ref "$ref" --arg digest "$digest" '
        [.manifests[] | select(.platform.os=="linux" and .platform.architecture==$arch)] |
        if length==1 and (.[0].digest | test("^sha256:[a-f0-9]{64}$"))
        then {reference:$ref,index:$digest,platform:.[0].digest}
        else error("Missing or ambiguous platform") end
    ' "$dir/index.json" > "$dir/base.json"
    docker buildx build --platform "$platform" --load -t "$tag" "$context"
    docker image inspect --format '{{.Id}}' "$tag" > "$dir/image-id"
    docker run --rm --platform "$platform" --entrypoint cat "$tag" /lib/apk/db/installed |
        sh gateway/test/evidence.sh list "$dir/packages.tsv"
}

scan() {
    trivy image --image-src docker --scanners vuln,secret --format json --output "$out/trivy.json" "$image"
    jq -e '.UpdatedAt | select(type=="string" and length>0)' \
        "$TRIVY_CACHE_DIR/db/metadata.json" > "$out/db-updated.json"
    sh gateway/test/evidence.sh scan "$out/trivy.json"
}

# Called by the EXIT trap even when the candidate build fails.
# shellcheck disable=SC2329
report_diff() {
    [[ $GITHUB_EVENT_NAME == pull_request ]] || return 0
    if [[ ! -s $out/diff.txt ]]; then
        echo 'unverified: package comparison unavailable' > "$out/diff.txt"
    fi
    {
        echo "### Package changes ($arch)"
        echo '```'
        cat "$out/diff.txt"
        echo '```'
    } >> "$GITHUB_STEP_SUMMARY"
}

trap report_diff EXIT

build gateway "$image" "$out"
status=0
smoke=0
DOCKER_DEFAULT_PLATFORM="$platform" bash gateway/test/smoke.sh "$image" > "$out/smoke.log" 2>&1 || smoke=$?
echo "$smoke" > "$out/smoke.exit"
if (( smoke != 0 )); then status=1; fi

trivy image --image-src docker --format cyclonedx --output "$out/sbom.json" "$image" || status=1
jq -e '.bomFormat=="CycloneDX" and (.components | length>0)' "$out/sbom.json" >/dev/null || status=1
# Run with errexit in a separate shell so a scan error cannot be masked.
set +e
( set -e; scan )
scan_status=$?
set -e
if (( scan_status != 0 )); then status=1; fi

if [[ $GITHUB_EVENT_NAME == pull_request ]]; then
    if [[ ! -d previous/gateway ]]; then
        echo 'unverified: base gateway directory unavailable' > "$out/diff.txt"
    else
        set +e
        ( set -e; build previous/gateway "wip-egress-gateway:base-$arch" "$out/previous" )
        base_status=$?
        set -e
        helper=alpine:3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc
        if (( base_status != 0 )); then
            echo 'unverified: base build or package list unavailable' > "$out/diff.txt"
        elif ! docker run --rm --platform "$platform" --network none --entrypoint sh \
            -v "$out:/data:ro" -v "$PWD/gateway/test/evidence.sh:/compare.sh:ro" \
            "$helper" /compare.sh diff /data/previous/packages.tsv /data/packages.tsv > "$out/diff.txt"; then
            echo 'unverified: package comparison failed' > "$out/diff.txt"
        fi
    fi
fi
exit "$status"
