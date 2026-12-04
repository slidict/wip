#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

if (( $# != 2 )); then
  printf 'Usage: %s <base-commit> <head-commit>\n' "${0##*/}" >&2
  exit 1
fi

base=$(git rev-parse --verify --end-of-options "$1^{commit}") || exit 1
head=$(git rev-parse --verify --end-of-options "$2^{commit}") || exit 1

breaking_footer() {
  local line paragraph_start=1 footer_started=0
  local breaking='^BREAKING[ -]CHANGE:'
  local trailer='^[[:alnum:]_-]+(: | #)'

  # A footer block starts with a trailer at the start of a paragraph. Once
  # started, later paragraphs can continue its values.
  while IFS= read -r line; do
    if [[ $line =~ ^[[:space:]]*$ ]]; then
      paragraph_start=1
      continue
    fi
    if (( paragraph_start || footer_started )) && [[ $line =~ $breaking ]]; then
      return 0
    fi
    if (( paragraph_start )) && [[ $line =~ $trailer ]]; then
      footer_started=1
    fi
    paragraph_start=0
  done <<< "$1"
  return 1
}

resolve_bump() {
  local sha parents header normalized_header body rank merge
  local seen=0 highest=1 count=0
  local -a levels=(ignored patch minor major) deciding=()
  local breaking_header='^[a-z]+(\([^)]*\))?!: '
  local feature_header='^feat(\([^)]*\))?: '
  local conventional_header='^[a-z]+(\([^)]*\))?: '
  local bookkeeping='^Merge pull request #[0-9]+ from [^/[:space:]]+/(bump-version-v|update-scoop-v)[^[:space:]]+$'

  while IFS= read -r -d '' sha &&
        IFS= read -r -d '' parents &&
        IFS= read -r -d '' header &&
        IFS= read -r -d '' body; do
    merge=0
    if [[ $parents == *' '* ]]; then
      [[ $header =~ $bookkeeping ]] && continue
      merge=1
      header=${body%%$'\n'*}
    fi
    seen=1
    normalized_header=${header,,}

    if [[ $normalized_header =~ $breaking_header ]] || { (( ! merge )) && breaking_footer "$body"; }; then
      rank=3
    elif [[ $normalized_header =~ $feature_header ]]; then
      rank=2
    elif [[ $normalized_header =~ $conventional_header ]]; then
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
git log --first-parent -z --format='%h%x00%P%x00%s%x00%b' "$base..$head" -- | resolve_bump
