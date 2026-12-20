#!/bin/sh
# Copies the chart to a temp dir with the CHART_VERSION placeholder stamped (helm refuses a non-semver
# version) and prints the path. Never dirties the working tree. VERSION overrides 0.0.0-ci.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
cp -R "$here/helm/rustfs" "$tmp/rustfs"
sed -i.bak "s/CHART_VERSION/${VERSION:-0.0.0-ci}/g" "$tmp/rustfs/Chart.yaml"
rm -f "$tmp"/rustfs/*.bak
echo "$tmp/rustfs"
