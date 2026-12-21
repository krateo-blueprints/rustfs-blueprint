#!/bin/sh
# Every hack/e2e/group-<name>.sh has an e2e workflow matrix entry (only: <name>) and every entry has a file.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
wf="$here/.github/workflows/e2e.yaml"
files=$(ls "$here"/hack/e2e/group-*.sh 2>/dev/null | sed 's|.*/group-||; s|\.sh$||' | sort)
jobs=$(grep -E '^ +- \{name: ' "$wf" | sed -n 's/.*only: "\{0,1\}\([A-Za-z0-9]*\)"\{0,1\},.*/\1/p' | grep . | sort)
[ -n "$files" ] || { echo "FAIL: no group files found"; exit 1; }
[ -n "$jobs" ] || { echo "FAIL: no matrix entries found in $wf"; exit 1; }
if [ "$files" != "$jobs" ]; then echo "FAIL: group files and matrix entries differ"; echo "files: $(echo $files)"; echo "jobs:  $(echo $jobs)"; exit 1; fi
echo "groups covered: $(echo $files)"
