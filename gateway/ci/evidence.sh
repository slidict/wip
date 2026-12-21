#!/usr/bin/env bash
# Records what the egress gateway workflow checked, under $EVIDENCE.
set -euo pipefail

: "${EVIDENCE:=evidence}"

# Installed packages, transitive ones included, as "name<TAB>version" lines.
packages() {
    local image=$1 arch=$2 list
    list=$(docker run --rm --platform "linux/$arch" --network none --entrypoint apk "$image" info -v)
    sed -E 's/^(.+)-([^-]+-r[0-9]+)$/\1\t\2/' <<< "$list" | LC_ALL=C sort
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

image() {
    local image=$1 arch=$2 id
    mkdir -p "$EVIDENCE"
    id=$(docker image inspect --format '{{.Id}}' "$image")
    printf '%s\n' "$id" > "$EVIDENCE/image-id.txt"
    packages "$image" "$arch" > "$EVIDENCE/packages.tsv"
    jq -n --arg commit "$GITHUB_SHA" --arg head "${HEAD_SHA:-$GITHUB_SHA}" \
        --arg platform "linux/$arch" --arg id "$id" \
        --arg base "$(base_ref < gateway/Dockerfile)" \
        '{commit: $commit, head_commit: $head, platform: $platform, image_id: $id, base_image: $base}' \
        > "$EVIDENCE/image.json"
}

# On a pull request that changes the base image, compare the base branch with the head.
# HEAD is the pull request merge commit, so HEAD^1 is the base branch side.
base_change() {
    local image=$1 arch=$2 old new side ref out work
    old=$(git show HEAD^1:gateway/Dockerfile | base_ref)
    new=$(base_ref < gateway/Dockerfile)
    if [[ $old == "$new" ]]; then
        echo 'The base image is unchanged.'
        return
    fi

    out=$EVIDENCE/base-change
    mkdir -p "$out"
    for side in old new; do
        ref=${!side}
        # The raw index keeps the upstream annotations (source, revision, version).
        docker buildx imagetools inspect --raw "$ref" > "$out/$side-upstream-index.json"
        jq -n --arg ref "$ref" --arg arch "$arch" \
            --slurpfile index "$out/$side-upstream-index.json" '
            [$index[0].manifests[] | select(.platform.os == "linux" and .platform.architecture == $arch)][0]
                as $m
            | if $m == null then error("no linux/\($arch) manifest in \($ref)") else
              {reference: $ref, index_digest: ($ref | split("@")[1]),
               platform: "linux/\($arch)", platform_digest: $m.digest,
               annotations: ($m.annotations // {})} end' > "$out/$side.json"
        packages "$ref" "$arch" > "$out/$side-base-packages.tsv"
    done
    git rev-parse HEAD^1 > "$out/base-commit.txt"
    package_diff "$out/old-base-packages.tsv" "$out/new-base-packages.tsv" > "$out/base-packages.diff.tsv"

    # Also build the gateway as the base branch has it, against today's APK repositories.
    work=$(mktemp -d)
    git archive HEAD^1 gateway | tar -x -C "$work"
    docker buildx build --load --provenance=false --sbom=false --platform "linux/$arch" \
        --tag wip-egress-gateway:base "$work/gateway"
    packages wip-egress-gateway:base "$arch" > "$out/old-gateway-packages.tsv"
    packages "$image" "$arch" > "$out/new-gateway-packages.tsv"
    package_diff "$out/old-gateway-packages.tsv" "$out/new-gateway-packages.tsv" \
        > "$out/gateway-packages.diff.tsv"
    rm -rf "$work"
}

# Push the loaded, already checked images and join them into one index.
publish() {
    local repository=$1 images=$2 arch tag tested manifest digest config
    local -a refs=()
    mkdir -p "$EVIDENCE"
    for arch in amd64 arm64; do
        docker load --input "$images/$arch/image.tar"
        tested=$(cat "$images/$arch/image-id.txt")
        tag=$repository:sha-$GITHUB_SHA-$arch
        docker tag "wip-egress-gateway:test-$arch" "$tag"
        docker push "$tag"
        digest=$(docker buildx imagetools inspect "$tag" --format '{{.Manifest.Digest}}')
        manifest=$(docker buildx imagetools inspect --raw "$repository@$digest")
        config=$(jq -r '.config.digest // empty' <<< "$manifest")
        # The image ID is the config digest, or the manifest digest with the containerd store.
        if [[ $tested != "$config" && $tested != "$digest" ]]; then
            echo "::error::linux/$arch: the pushed image is not the tested image ($tested)."
            return 1
        fi
        printf '%s\n' "$manifest" > "$EVIDENCE/manifest-$arch.json"
        refs+=("$repository@$digest")
    done

    tag=$repository:sha-$GITHUB_SHA
    docker buildx imagetools create --tag "$tag" "${refs[@]}"
    digest=$(docker buildx imagetools inspect "$tag" --format '{{.Manifest.Digest}}')
    docker buildx imagetools inspect --raw "$repository@$digest" > "$EVIDENCE/index.json"
    jq -e --arg amd64 "${refs[0]#*@}" --arg arm64 "${refs[1]#*@}" '
        [.manifests[] | "\(.platform.architecture) \(.digest)"] | sort
            == ["amd64 \($amd64)", "arm64 \($arm64)"]' "$EVIDENCE/index.json" > /dev/null
    jq -n --arg commit "$GITHUB_SHA" --arg reference "$repository@$digest" \
        --arg index "$digest" --arg amd64 "${refs[0]#*@}" --arg arm64 "${refs[1]#*@}" \
        '{commit: $commit, reference: $reference, index_digest: $index,
          platform_digests: {"linux/amd64": $amd64, "linux/arm64": $arm64}}' \
        > "$EVIDENCE/published.json"
}

command=${1:?usage: evidence.sh image|base-change|publish ARGS}
shift
case $command in
    image) image "$@" ;;
    base-change) base_change "$@" ;;
    publish) publish "$@" ;;
    *) echo "unknown command: $command" >&2; exit 2 ;;
esac
