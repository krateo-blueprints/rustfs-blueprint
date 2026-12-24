#!/bin/sh
# Fails when the vendored upstream chart is missing, is not the pinned version, or is not the bytes the
# upstream index publishes. The upstream is an https Helm repository (not OCI), so the archive is committed and
# pinned by content: Chart.yaml and Chart.lock name the version, and this check compares the archive's sha256
# with the digest in https://charts.rustfs.com/index.yaml. OFFLINE=1 skips only the index fetch and compares
# with the constant below, which is the digest recorded in the index when 1.1.0 was vendored.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
chart=$here/helm/rustfs
VERSION=1.1.0
DIGEST=5d476dd8327d0a2d25d1c4483c512fd54f1aa766040f617a80933930146196db
fail() { echo "FAIL: $*" >&2; exit 1; }

archive=$chart/charts/rustfs-$VERSION.tgz
[ -f "$archive" ] || fail "$archive is missing: the published chart would carry no subchart"
n=$(ls "$chart"/charts | wc -l | tr -d ' ')
[ "$n" = 1 ] || fail "charts/ holds $n entries, expected exactly rustfs-$VERSION.tgz"

have=$(shasum -a 256 "$archive" | cut -d' ' -f1)
[ "$have" = "$DIGEST" ] || fail "sha256 of the vendored archive is $have, the pinned digest is $DIGEST"
echo "vendored archive sha256 matches the pinned digest"

if [ "${OFFLINE:-0}" != 1 ]; then
  idx=$(curl -fsSL --retry 3 https://charts.rustfs.com/index.yaml) || fail "cannot fetch the upstream index (set OFFLINE=1 to skip this one comparison)"
  up=$(printf '%s\n' "$idx" | awk -v v="$VERSION" '
    /^  - / { if (ver == v && dig != "") { print dig; exit } dig=""; ver="" }
    /^    digest:/ { dig=$2 }
    /^    version:/ { ver=$2 }
    END { if (ver == v && dig != "") print dig }' | head -1)
  [ -n "$up" ] || fail "the upstream index has no entry for $VERSION"
  [ "$up" = "$have" ] || fail "the upstream index digest for $VERSION is $up, the vendored archive is $have"
  echo "upstream index digest matches the vendored archive"
fi

grep -q "^    version: \"$VERSION\"$" "$chart/Chart.yaml" || fail "Chart.yaml does not pin the dependency to exactly $VERSION"
grep -q "^  version: $VERSION$" "$chart/Chart.lock" || fail "Chart.lock does not lock $VERSION"
grep -q '^    repository: https://charts.rustfs.com$' "$chart/Chart.yaml" || fail "Chart.yaml dependency repository changed"
echo "Chart.yaml and Chart.lock agree on $VERSION"

# the packaged chart must carry the subchart (this is what release-oci pushes)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
c=$("$here/hack/stamp.sh")
helm package "$c" -d "$tmp" >/dev/null
tar -xzOf "$tmp"/rustfs-0.0.0-ci.tgz rustfs/charts/rustfs/Chart.yaml 2>/dev/null | grep -q "^version: $VERSION$" \
  || fail "the packaged chart does not carry the upstream rustfs $VERSION chart under charts/rustfs"
echo "the packaged chart carries the subchart"
