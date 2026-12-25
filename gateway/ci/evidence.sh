#!/usr/bin/env bash
# Records what the egress gateway workflow checked, under $EVIDENCE.
set -euo pipefail

: "${EVIDENCE:=evidence}"

# Read the installed database, including transitive dependencies. Human-readable
# apk info output can omit versions. Reject incomplete inventories.
packages() {
    local image=$1 arch=$2
    docker run --rm --platform "linux/$arch" --network none --entrypoint cat "$image" /lib/apk/db/installed |
        awk -v RS='' -F '\n' -v OFS='\t' '
            {
                name = version = ""
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^P:/) name = substr($i, 3)
                    if ($i ~ /^V:/) version = substr($i, 3)
                }
                if (!name || !version) exit 1
                print name, version
            }
            END { if (!NR) exit 1 }
        ' | LC_ALL=C sort
}

# Lines of "added|changed|removed<TAB>name<TAB>old<TAB>new".
package_diff() {
    awk -F '\t' -v OFS='\t' '
        NR == FNR { old[$1] = $2; next }
        !($1 in old) { print "added", $1, "-", $2; next }
        { if (old[$1] != $2) print "changed", $1, old[$1], $2; delete old[$1] }
        END { for (name in old) print "removed", name, old[name], "-" }
    ' "$1" "$2" | LC_ALL=C sort
}

base_ref() {
    awk 'toupper($1) == "FROM" { print $2; exit }'
}

record_base() {
    local ref=$1 arch=$2 out=$3 source
    if [[ ! $ref =~ @sha256:[[:xdigit:]]{64}$ ]]; then
        echo "::error::Expected a digest-pinned base image, got $ref" >&2
        return 1
    fi
    source=${ref%@*}
    if [[ ${source##*/} == *:* ]]; then source=${source%:*}; fi
    if [[ $source != */* ]]; then source=docker.io/library/$source; fi
    # Keep the upstream annotations as well as the repository and pinned digests.
    skopeo inspect --raw "docker://$source@${ref#*@}" > "$out-upstream-index.json"
    printf '%s  %s\n' "${ref##*:}" "$out-upstream-index.json" | sha256sum --check
    jq -e --arg ref "$ref" --arg source "$source" --arg arch "$arch" '
        [.manifests[] | select(.platform.os == "linux" and .platform.architecture == $arch)]
        | if length != 1 or (.[0].digest | test("^sha256:[0-9a-f]{64}$") | not)
          then error("expected one linux/\($arch) manifest in \($ref)") else
          {reference: $ref, source: $source, index_digest: ($ref | split("@")[1]),
           platform: "linux/\($arch)", platform_digest: .[0].digest,
           annotations: (.[0].annotations // {})} end' "$out-upstream-index.json" > "$out.json"
}

# Check the complete single-platform OCI layout before scanning or pushing.
verify() {
    local layout=$1 arch=$2 expected=$3 manifest config
    manifest=$(jq -er 'select(.manifests | length == 1) | .manifests[0].digest' "$layout/index.json")
    if [[ ! $manifest =~ ^sha256:[0-9a-f]{64}$ || $manifest != "$expected" ]]; then
        echo "::error::linux/$arch: expected $expected, got $manifest" >&2
        return 1
    fi
    local blob=$layout/blobs/sha256/${manifest#*:}
    printf '%s  %s\n' "${manifest#*:}" "$blob" | sha256sum --check
    jq -er '(.config.digest, .layers[].digest)
        | if test("^sha256:[0-9a-f]{64}$") then ltrimstr("sha256:") | "\(.)  blobs/sha256/\(.)"
          else error("invalid blob digest") end' "$blob" |
        (cd "$layout" && sha256sum --check)
    config=$(jq -er '.config.digest' "$blob")
    jq -e --arg arch "$arch" '.os == "linux" and .architecture == $arch' \
        "$layout/blobs/sha256/${config#*:}" > /dev/null
    cp "$blob" "$EVIDENCE/manifest-$arch.json"
}

image() {
    local image=$1 arch=$2 id digest config
    mkdir -p "$EVIDENCE"
    digest=$(jq -er '.manifests[0].digest' image/index.json)
    verify image "$arch" "$digest"
    # Only the native smoke test and package inventory need a Docker daemon.
    skopeo copy oci:image "docker-daemon:$image"
    # Docker can change the manifest media type on import. Check the
    # uncompressed filesystem layers and the settings used to run the gateway.
    config=$(jq -er '.config.digest' "$EVIDENCE/manifest-$arch.json")
    id=$(docker image inspect "$image" |
        jq -er --slurpfile config "image/blobs/sha256/${config#*:}" '
            def runtime:
                {Entrypoint, Cmd: (.Cmd // []), Env: (.Env // []),
                 User: (.User // ""), WorkingDir: (.WorkingDir // "")};
            .[0] | if .RootFS.Layers == $config[0].rootfs.diff_ids and
                      (.Config | runtime) == ($config[0].config | runtime)
                   then .Id else error("Docker imported a different gateway image") end')
    printf '%s\n' "$id" > "$EVIDENCE/image-id.txt"
    printf '%s=%s\n' "$arch" "$digest" >> "$GITHUB_OUTPUT"
    packages "$image" "$arch" > "$EVIDENCE/packages.tsv"
    docker run --rm --platform "linux/$arch" --network none --entrypoint cat "$image" \
        /etc/apk/repositories > "$EVIDENCE/apk-repositories.txt"
    test -s "$EVIDENCE/apk-repositories.txt"
    record_base "$(base_ref < gateway/Dockerfile)" "$arch" "$EVIDENCE/base"
    jq -n --arg commit "$GITHUB_SHA" --arg head "${HEAD_SHA:-$GITHUB_SHA}" \
        --arg platform "linux/$arch" --arg id "$id" --arg digest "$digest" \
        --slurpfile base "$EVIDENCE/base.json" \
        '{commit: $commit, head_commit: $head, platform: $platform, image_id: $id,
          manifest_digest: $digest, base_image: $base[0].reference, base_platform_digest: $base[0].platform_digest}' \
        > "$EVIDENCE/image.json"
}

# Compare the PR merge commit with its first parent, or a push with the
# previous main tip (which can be several commits behind).
base_change() {
    local arch=$1 before=${BEFORE_SHA:-HEAD^1} old new out work
    # A force push or a new branch reports a previous tip that is not fetched.
    if ! git cat-file -e "$before" 2> /dev/null; then
        echo "::warning::$before is not available. Comparing with the first parent instead."
        before=HEAD^1
    fi
    old=$(git show "$before:gateway/Dockerfile" | base_ref)
    new=$(base_ref < gateway/Dockerfile)
    if [[ $old == "$new" ]]; then
        echo 'The base image is unchanged.'
        return
    fi

    out=$EVIDENCE/base-change
    mkdir -p "$out"
    record_base "$old" "$arch" "$out/old"
    cp "$EVIDENCE/base.json" "$out/new.json"
    cp "$EVIDENCE/base-upstream-index.json" "$out/new-upstream-index.json"
    packages "$old" "$arch" > "$out/old-base-packages.tsv"
    packages "$new" "$arch" > "$out/new-base-packages.tsv"
    git rev-parse "$before" > "$out/base-commit.txt"
    package_diff "$out/old-base-packages.tsv" "$out/new-base-packages.tsv" > "$out/base-packages.diff.tsv"

    # Also build the previous gateway against today's APK repositories.
    work=$(mktemp -d)
    git archive "$before" gateway | tar -x -C "$work"
    docker buildx build --load --provenance=false --sbom=false --platform "linux/$arch" \
        --tag wip-egress-gateway:base "$work/gateway"
    packages wip-egress-gateway:base "$arch" > "$out/old-gateway-packages.tsv"
    cp "$EVIDENCE/packages.tsv" "$out/new-gateway-packages.tsv"
    package_diff "$out/old-gateway-packages.tsv" "$out/new-gateway-packages.tsv" \
        > "$out/gateway-packages.diff.tsv"
    rm -rf "$work"
}

findings() {
    jq -r --arg arch "$1" '.Results[]?.Vulnerabilities[]? |
        "::error::linux/\($arch): \(.VulnerabilityID) \(.Severity) \(.PkgName) \(.InstalledVersion), fixed in \(.FixedVersion)"' "$2"
}

push_platform() {
    local arch=$2 digest=$3 tag=$1:sha-$GITHUB_SHA-$2
    skopeo copy --preserve-digests "oci:images/$arch" "docker://$tag"
    skopeo inspect --raw "docker://$tag" > "$EVIDENCE/pushed-$arch.json"
    printf '%s  %s\n' "${digest#*:}" "$EVIDENCE/pushed-$arch.json" | sha256sum --check
}

publish_index() {
    local repository=$1 amd64=$2 arm64=$3 tag=$1:sha-$GITHUB_SHA digest
    docker buildx imagetools create --tag "$tag" "$repository@$amd64" "$repository@$arm64"
    skopeo inspect --raw "docker://$tag" > "$EVIDENCE/index.json"
    digest=$(sha256sum "$EVIDENCE/index.json")
    digest=sha256:${digest%% *}
    jq -e --arg amd64 "$amd64" --arg arm64 "$arm64" '
        [.manifests[] | "\(.platform.os)/\(.platform.architecture) \(.digest)"] | sort
            == ["linux/amd64 \($amd64)", "linux/arm64 \($arm64)"]' "$EVIDENCE/index.json" > /dev/null
    jq -n --arg commit "$GITHUB_SHA" --arg reference "$repository@$digest" \
        --arg index "$digest" --arg amd64 "$amd64" --arg arm64 "$arm64" \
        '{commit: $commit, reference: $reference, index_digest: $index,
          platform_digests: {"linux/amd64": $amd64, "linux/arm64": $arm64}}' \
        > "$EVIDENCE/published.json"
}

# Whether the candidate changes the gateway or its workflows, compared with the
# PR or merge queue base or the previous branch tip. Dispatches always build.
# When the base is unknown or not fetched, build rather than skip.
changes() {
    local base=${BEFORE_SHA:-} changed=true status=0
    # Pathspecs instead of matching the printed names: git quotes names with
    # non-ASCII or special characters, and a quoted gateway path would not match.
    local paths=(gateway/ ':(glob).github/workflows/egress-gateway*.yml')
    if [[ ${GITHUB_EVENT_NAME:-} == workflow_dispatch ]]; then
        echo 'A manual dispatch always builds the gateway.'
    elif [[ -z $base || $base =~ ^0+$ ]] || ! git cat-file -e "$base^{commit}" 2> /dev/null; then
        echo "::warning::The base ${base:-(none)} is not available. Building the gateway."
    else
        # Without rename detection, a file moved out of the gateway lists its old path too.
        git diff --quiet --no-renames "$base" HEAD -- "${paths[@]}" || status=$?
        case $status in
            0)
                changed=false
                echo "No gateway files changed since $base."
                ;;
            1)
                git diff --no-renames --name-only "$base" HEAD -- "${paths[@]}"
                echo "Gateway files changed since $base."
                ;;
            *)
                echo "::error::Could not compare $base with HEAD."
                return "$status"
                ;;
        esac
    fi
    printf 'gateway=%s\n' "$changed" >> "$GITHUB_OUTPUT"
}

# One check for the candidate: both platforms passed and left complete evidence
# for this commit. Partial reruns keep the evidence of jobs that were not rerun,
# so use the latest attempt of each platform.
aggregate() {
    local collected=$1 arch candidate dir attempt latest base= problems=() summary=()
    mkdir -p "$EVIDENCE"
    if [[ ${CHANGES_RESULT:-} == success && ${GATEWAY_CHANGED:-} == false ]]; then
        jq -n --arg commit "$GITHUB_SHA" --arg head "${HEAD_SHA:-$GITHUB_SHA}" \
            '{commit: $commit, head_commit: $head, gateway_changed: false, build: "skipped",
              passed: true, problems: [], platforms: []}' > "$EVIDENCE/summary.json"
        echo "No gateway changes in $GITHUB_SHA. Nothing to check." | tee -a "$GITHUB_STEP_SUMMARY"
        return
    fi
    if [[ ${CHANGES_RESULT:-} != success || ${GATEWAY_CHANGED:-} != true ]]; then
        problems+=("gateway changes: ${CHANGES_RESULT:-unknown}")
    fi
    if [[ ${BUILD_RESULT:-} != success ]]; then
        problems+=("build: ${BUILD_RESULT:-unknown}")
    fi
    for arch in amd64 arm64; do
        dir= latest=0
        for candidate in "$collected"/gateway-evidence-"$arch"-*; do
            attempt=${candidate##*-}
            if [[ -d $candidate && $attempt =~ ^[0-9]+$ ]] && ((attempt > latest)); then
                latest=$attempt dir=$candidate
            fi
        done
        if [[ -z $dir ]]; then
            problems+=("linux/$arch: no evidence")
            continue
        fi
        if ! check_platform "$dir" "$arch"; then
            problems+=("linux/$arch: incomplete evidence in ${dir##*/}")
            continue
        fi
        if [[ -n $base && $base != "$(jq -r .base_image "$dir/image.json")" ]]; then
            problems+=("linux/$arch: different base image")
        fi
        base=$(jq -r .base_image "$dir/image.json")
        summary+=("$(jq -c --arg artifact "${dir##*/}" '{platform, manifest_digest, image_id,
            base_image, base_platform_digest, head_commit, artifact: $artifact}' "$dir/image.json")")
    done
    printf '%s\n' "${summary[@]}" |
        jq -s --arg commit "$GITHUB_SHA" --arg head "${HEAD_SHA:-$GITHUB_SHA}" \
            --arg build "${BUILD_RESULT:-unknown}" --argjson ok "$((${#problems[@]} == 0))" \
            '{commit: $commit, head_commit: $head, gateway_changed: true, build: $build,
              passed: ($ok == 1), problems: $ARGS.positional, platforms: .}' \
            --args "${problems[@]}" > "$EVIDENCE/summary.json"
    if ((${#problems[@]})); then
        printf '::error::%s\n' "${problems[@]}"
        printf -- '- %s\n' "${problems[@]}" >> "$GITHUB_STEP_SUMMARY"
        return 1
    fi
    jq -r '"amd64 and arm64 passed with complete evidence for \(.commit)\n",
        (.platforms[] | "- `\(.platform)`: `\(.manifest_digest)` (\(.artifact))")' \
        "$EVIDENCE/summary.json" >> "$GITHUB_STEP_SUMMARY"
}

# Every outcome passed for this commit and every evidence file is present.
check_platform() {
    local dir=$1 arch=$2 file manifest
    for file in result.json image.json image-id.txt "manifest-$arch.json" packages.tsv \
        apk-repositories.txt base.json base-upstream-index.json sbom.cdx.json trivy.json smoke.log; do
        if [[ ! -s $dir/$file ]]; then
            echo "::error::linux/$arch: missing $file" >&2
            return 1
        fi
    done
    jq -e --arg commit "$GITHUB_SHA" --arg platform "linux/$arch" '
        .commit == $commit and .platform == $platform and
        ([.build, .smoke_test, .trivy, .job] | all(. == "success"))' "$dir/result.json" > /dev/null ||
        { echo "::error::linux/$arch: result.json does not record a pass for $GITHUB_SHA" >&2; return 1; }
    jq -e --arg commit "$GITHUB_SHA" --arg head "${HEAD_SHA:-$GITHUB_SHA}" --arg platform "linux/$arch" '
        .commit == $commit and .head_commit == $head and .platform == $platform and
        (.manifest_digest | test("^sha256:[0-9a-f]{64}$"))' "$dir/image.json" > /dev/null ||
        { echo "::error::linux/$arch: image.json does not match this candidate" >&2; return 1; }
    manifest=$(jq -r .manifest_digest "$dir/image.json")
    printf '%s  %s\n' "${manifest#*:}" "$dir/manifest-$arch.json" | sha256sum --check --quiet ||
        { echo "::error::linux/$arch: manifest does not match $manifest" >&2; return 1; }
    jq -e '.bomFormat == "CycloneDX" and (.components | length > 0)' "$dir/sbom.cdx.json" > /dev/null &&
        jq -e '.Metadata.OS.Family == "alpine"' "$dir/trivy.json" > /dev/null ||
        { echo "::error::linux/$arch: invalid SBOM or Trivy result" >&2; return 1; }
    # A base change must carry both inventories and their differences.
    if [[ -d $dir/base-change ]]; then
        # The package differences can be empty. Everything else must have content.
        for file in old.json old-upstream-index.json new.json new-upstream-index.json base-commit.txt \
            old-base-packages.tsv new-base-packages.tsv old-gateway-packages.tsv new-gateway-packages.tsv; do
            if [[ ! -s $dir/base-change/$file ]]; then
                echo "::error::linux/$arch: missing base-change/$file" >&2
                return 1
            fi
        done
        for file in base-packages.diff.tsv gateway-packages.diff.tsv; do
            if [[ ! -e $dir/base-change/$file ]]; then
                echo "::error::linux/$arch: missing base-change/$file" >&2
                return 1
            fi
        done
    fi
}

command=${1:?usage: evidence.sh changes|image|base-change|verify|findings|push|index|aggregate ARGS}
shift
case $command in
    changes) changes ;;
    image) image "$@" ;;
    base-change) base_change "$@" ;;
    verify) verify "$@" ;;
    findings) findings "$@" ;;
    push) push_platform "$@" ;;
    index) publish_index "$@" ;;
    aggregate) aggregate "$@" ;;
    *) echo "unknown command: $command" >&2; exit 2 ;;
esac
