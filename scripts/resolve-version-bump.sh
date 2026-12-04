#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

if (( $# != 2 )); then
  printf 'Usage: %s <base-commit> <head-commit>\n' "${0##*/}" >&2
  exit 1
fi

base=$(git rev-parse --verify --end-of-options "$1^{commit}") || exit 1
head=$(git rev-parse --verify --end-of-options "$2^{commit}") || exit 1

resolve_bump() {
  local sha parents header body rank
  local seen=0 highest=1 count=0
  local -a levels=(ignored patch minor major) deciding=()
  local breaking_header='^[a-z]+(\([^)]*\))?!: '
  local feature_header='^feat(\([^)]*\))?: '
  local conventional_header='^[a-z]+(\([^)]*\))?: '
  local breaking_body=$'(^|\n)BREAKING[ -]CHANGE:'

  while IFS= read -r -d '' sha &&
        IFS= read -r -d '' parents &&
        IFS= read -r -d '' header &&
        IFS= read -r -d '' body; do
    seen=1
    if [[ $parents == *' '* ]]; then
      header=${body%%$'\n'*}
    fi

    if [[ $header =~ $breaking_header || $body =~ $breaking_body ]]; then
      rank=3
    elif [[ $header =~ $feature_header ]]; then
      rank=2
    elif [[ $header =~ $conventional_header ]]; then
      rank=1
    else
      continue
    fi

    if (( rank > highest )); then
      highest=$rank
      count=0
      deciding=()
    fi
    if (( rank == highest )); then
      count=$((count + 1))
      if (( count <= 20 )); then
        deciding+=("$sha $header")
      fi
    fi
  done

  if (( ! seen )); then
    return 2
  fi

  printf '%s\n' "${levels[highest]}"
  if (( count > 0 )); then
    printf '%s\n' "${deciding[@]}"
  fi
  if (( count > 20 )); then
    printf 'and %d more\n' "$((count - 20))"
  fi
}

# NUL delimiters preserve the commit text while separating the fields and records.
git log -z --format='%h%x00%P%x00%s%x00%b' "$base..$head" -- | resolve_bump
