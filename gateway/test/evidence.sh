#!/bin/sh
# list reads Alpine's installed database. diff compares two lists using apk.
set -eu
export LC_ALL=C

case ${1:-} in
list)
    awk '
        BEGIN { RS=""; FS="\n"; OFS="\t" }
        {
            name=version=arch=""
            for (i=1; i<=NF; i++) {
                if ($i ~ /^P:/) name=substr($i,3)
                if ($i ~ /^V:/) version=substr($i,3)
                if ($i ~ /^A:/) arch=substr($i,3)
            }
            if (name=="" || arch=="" || !match(version, /-r[0-9]+$/)) exit 1
            print name, substr(version,1,RSTART-1), substr(version,RSTART+1), arch
        }
        END { if (!NR) exit 1 }
    ' > "${2:?output list required}"
    sort -o "$2" "$2"
    ;;
scan)
    jq -e 'any(.Results[]; .Class=="os-pkgs" and .Type=="alpine") and
        all(.Results[]; (.Secrets // [] | length) == 0) and
        ([.Results[].Vulnerabilities[]? |
          select((.Severity=="HIGH" or .Severity=="CRITICAL") and ((.FixedVersion // "")!=""))]
         | length==0)' "$2" >/dev/null
    ;;
diff)
    for file in "$2" "$3"; do
        if [ ! -s "$file" ]; then
            echo "unverified: missing or empty package list: $file"
            exit 1
        fi
    done
    changes=$(awk '
        NF != 4 || $3 !~ /^r[0-9]+$/ { exit 1 }
        {
            key=$1 " " $4
            if (!candidate) old[key]=$2 "-" $3
            else new[key]=$2 "-" $3
        }
        END {
            for (k in old)
                if (!(k in new)) print k, old[k], "-"
                else if (old[k]!=new[k]) print k, old[k], new[k]
            for (k in new) if (!(k in old)) print k, "-", new[k]
        }
    ' "$2" candidate=1 "$3")
    if [ -z "$changes" ]; then
        echo "No package changes"
        exit 0
    fi
    printf '%s\n' "$changes" | sort | while read -r name arch before after; do
        if [ "$before" = - ]; then kind=added
        elif [ "$after" = - ]; then kind=removed
        else
            order=$("${APK:-apk}" version -t "$before" "$after")
            case $order in
                '<') kind=upgraded ;;
                '>') kind=downgraded ;;
                '=') kind=changed ;;
                *) exit 1 ;;
            esac
        fi
        printf '%s %s %s %s -> %s\n' "$kind" "$name" "$arch" "$before" "$after"
    done
    ;;
*) echo "Usage: $0 list OUTPUT < installed | diff BASE CANDIDATE | scan REPORT" >&2; exit 2 ;;
esac
