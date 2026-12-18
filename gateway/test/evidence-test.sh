#!/bin/sh
set -eu
script=$(dirname "$0")/evidence.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

sh "$script" list "$tmp/base" <<'DB'
P:helper
V:1.9-r0
A:x86_64

P:lib-old
V:1-r0
A:x86_64

P:client
V:2.0-r2
A:x86_64

P:libssl
V:3.10-r0
A:x86_64
DB
sh "$script" list "$tmp/new" <<'DB'
P:helper
V:1.10-r0
A:x86_64

P:lib-new
V:1-r0
A:x86_64

P:libssl
V:3.9-r1
A:x86_64

P:client
V:2.0-r10
A:x86_64
DB
sh "$script" diff "$tmp/base" "$tmp/new" > "$tmp/result"
diff -u - "$tmp/result" <<'EXPECTED'
upgraded client x86_64 2.0-r2 -> 2.0-r10
upgraded helper x86_64 1.9-r0 -> 1.10-r0
added lib-new x86_64 - -> 1-r0
removed lib-old x86_64 1-r0 -> -
downgraded libssl x86_64 3.10-r0 -> 3.9-r1
EXPECTED

printf 'common 1 r0 aarch64\n' > "$tmp/arm"
printf 'common 1 r0 aarch64\narm-only 2 r1 aarch64\n' > "$tmp/arm-new"
[ "$(sh "$script" diff "$tmp/arm" "$tmp/arm-new")" = 'added arm-only aarch64 - -> 2-r1' ]
[ "$(sh "$script" diff "$tmp/arm" "$tmp/arm")" = 'No package changes' ]
if sh "$script" diff "$tmp/missing" "$tmp/new" > "$tmp/result"; then exit 1; fi
grep -q '^unverified:' "$tmp/result"
printf '%s\n' '{"Results":[{"Class":"os-pkgs","Type":"alpine"}]}' > "$tmp/report"
sh "$script" scan "$tmp/report"
jq '.Results += [{"Secrets":[{"Severity":"LOW"}]}]' "$tmp/report" > "$tmp/secret"
if sh "$script" scan "$tmp/secret"; then exit 1; fi
echo "Evidence tests passed"
