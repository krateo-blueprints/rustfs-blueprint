#!/bin/sh
# Local and CI test run, no cluster: lint, render, schema refusals, secret scan, helm-unittest, vendored check.
# Needs helm and the helm-unittest plugin (helm plugin install https://github.com/helm-unittest/helm-unittest --version v1.2.1).
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
c=$("$here/hack/stamp.sh")
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
fix="$c/ci/values-full.yaml"

echo "== helm lint and template (full fixture)"
helm lint "$c" -f "$fix" </dev/null | grep -E 'ERROR|chart\(s\)'
helm template rs "$c" -n store -f "$fix" > "$out/full.yaml" </dev/null
echo "objects: $(grep -c '^kind:' "$out/full.yaml")"

echo "== defaults refuse to render (nothing is guessed: OpenBao address, key and role are the installer's)"
if helm template rs "$c" </dev/null >/dev/null 2>&1; then echo "FAIL: default values rendered"; exit 1; fi
echo "refused, as designed"

echo "== the schema is closed and refuses what it should (each case must fail; a control must pass first)"
helm template rs "$c" -n store -f "$fix" </dev/null >/dev/null || { echo "FAIL: control render failed"; exit 1; }
refuse() { # name yaml
  printf '%s\n' "$2" > "$out/case.yaml"
  if helm template rs "$c" -n store -f "$fix" -f "$out/case.yaml" </dev/null >/dev/null 2>&1; then echo "FAIL: accepted: $1"; exit 1; fi
  echo "refused: $1"
}
refuse "unknown root key" 'bogus: 1'
refuse "replicaCount 3" 'rustfs: {replicaCount: 3}'
refuse "standalone" 'rustfs: {mode: {standalone: {enabled: true}}}'
refuse "unknown key in an identity" 'identities: [{name: abc, secret: {name: a, namespace: ns1}, bogus: 1, statements: [{actions: [s3:GetObject], objects: [{bucket: bb}]}]}]'
refuse "s3:* action" 'identities: [{name: abc, secret: {name: a, namespace: ns1}, statements: [{actions: ["s3:*"], objects: [{bucket: bb}]}]}]'
refuse "an invalid-in-1.1.0 action" 'identities: [{name: abc, secret: {name: a, namespace: ns1}, statements: [{actions: [s3:GetObjectVersionRetention], objects: [{bucket: bb}]}]}]'
refuse "an admin action" 'identities: [{name: abc, secret: {name: a, namespace: ns1}, statements: [{actions: [admin:CreateUser], objects: [{bucket: bb}]}]}]'
refuse "an empty ingress peer" 'networkPolicy: {ingress: {from: [{}]}}'
refuse "an empty selector" 'networkPolicy: {ingress: {from: [{podSelector: {}}]}}'
refuse "an egress block without ports" 'networkPolicy: {egress: {openbao: [{cidr: 10.0.0.0/8}]}}'
refuse "a malformed cidr" 'networkPolicy: {egress: {dns: [{cidr: anywhere}]}}'
refuse "a bucket name with capitals" 'buckets: [{name: BadName, objectLock: {mode: COMPLIANCE, days: 1}}]'
refuse "an object lock mode outside the enum" 'buckets: [{name: good-name, objectLock: {mode: NONE, days: 1}}]'
refuse "a provisioner with whitespace" 'storageClass: {provisioner: "a b"}'
refuse "an identity without statements" 'identities: [{name: abc, secret: {name: a, namespace: ns1}}]'

echo "== the StorageClass provisioner guard: the chart refuses an empty one naming the key, and a mutant without the guard renders (control)"
printf 'storageClass: {provisioner: ""}\n' > "$out/noprov.yaml"
msg=$(helm template rs "$c" -n store -f "$fix" -f "$out/noprov.yaml" -s templates/storageclass.yaml 2>&1 </dev/null) && { echo "FAIL: an empty provisioner rendered"; exit 1; }
printf '%s' "$msg" | grep -q 'storageClass.provisioner must be set' || { echo "FAIL: the refusal does not name the key: $msg"; exit 1; }
mut=$(mktemp -d); cp -R "$c" "$mut/rustfs"
sed 's/{{ required "storageClass.provisioner must be set" \(.*\) }}/{{ \1 }}/' "$c/templates/storageclass.yaml" > "$mut/rustfs/templates/storageclass.yaml"
cmp -s "$c/templates/storageclass.yaml" "$mut/rustfs/templates/storageclass.yaml" && { echo "FAIL: the mutation did not change the template"; exit 1; }
helm template rs "$mut/rustfs" -n store -f "$fix" -f "$out/noprov.yaml" -s templates/storageclass.yaml </dev/null >/dev/null 2>&1 || { echo "FAIL: the mutant without the guard did not render, so the refusal above proves nothing"; exit 1; }
rm -rf "$mut"
echo "refused naming the key; the guard-less mutant renders (the guard is what refuses)"

echo "== a value that changes the pod of a Job also changes the Job's name (Kubernetes refuses a change to the pod of an existing Job)"
jobs() { # extra helm arguments: one line per Job, "name hash-of-its-pod"
  helm template rs "$c" -n store -f "$fix" "$@" </dev/null | awk '/^---/{f=0;n="";p=0} /^kind: Job$/{f=1} f&&/^  name:/&&n==""{n=$2} f&&/^  template:/{p=1} f&&p{print n"|"$0}' > "$out/jobs.raw"
  for j in $(cut -d'|' -f1 "$out/jobs.raw" | sort -u); do echo "$j $(grep "^$j|" "$out/jobs.raw" | cut -d'|' -f2- | grep -v "$j" | cksum | cut -d' ' -f1)"; done
}
jobs > "$out/j0"; [ "$(wc -l < "$out/j0" | tr -d ' ')" = 2 ] || { echo "FAIL: expected the root-secret and the bootstrap Job: $(cat "$out/j0")"; exit 1; }
jobs > "$out/j1"; cmp -s "$out/j0" "$out/j1" || { echo "FAIL: two identical renders differ"; exit 1; }
for v in bootstrap.resources.requests.cpu=17m bootstrap.toolsImage.pullPolicy=Always bootstrap.waitTimeoutSeconds=77 rustfs.image.rustfs.pullPolicy=Always; do
  jobs --set "$v" > "$out/j1"
  cmp -s "$out/j0" "$out/j1" && { echo "FAIL: $v changes no Job, so it proves nothing"; exit 1; }
  while read -r n h; do
    old=$(awk -v n="$n" '$1==n{print $2}' "$out/j0")
    [ -z "$old" ] || [ "$old" = "$h" ] || { echo "FAIL: $v changes the pod of $n under the same name"; exit 1; }
  done < "$out/j1"
  echo "new name: $v"
done

echo "== no key material and no Secret in the render (detector proven on planted controls first)"
scan() {
  grep -q '^kind: Secret' "$1" && echo "a Secret is rendered"
  grep -Eq 'AWS_SECRET_ACCESS_KEY: *[A-Za-z0-9+/=]{16}|RUSTFS_SECRET_KEY: *[A-Za-z0-9+/=]{16}|BEGIN (RSA |EC )?PRIVATE KEY|hvs\.[A-Za-z0-9]{20}' "$1" && echo "key or token material"
  return 0
}
printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: planted\n' > "$out/p1.yaml"
printf 'AWS_SECRET_ACCESS_KEY: abcdefghijklmnopqrstuvwxyz0123\n' > "$out/p2.yaml"
[ -n "$(scan "$out/p1.yaml")" ] && [ -n "$(scan "$out/p2.yaml")" ] || { echo "FAIL: the detector missed a planted Secret or key"; exit 1; }
r=$(scan "$out/full.yaml"); [ -z "$r" ] || { echo "FAIL: $r"; exit 1; }
echo "clean"
echo "== the scripts never trace and never echo a secret"
# no credential reaches a bootstrap container through the environment: no secretKeyRef, no envFrom, in the Job or the CronJob
for f in helm/rustfs/ci/values-full.yaml; do
  rendered=$(helm template rfbp "$c" -f "$here/$f" -s templates/bootstrap-job.yaml) || { echo "FAIL: bootstrap does not render"; exit 1; }
  printf '%s\n' "$rendered" | grep -nE 'secretKeyRef|secretRef|envFrom|RUSTFS_SECRET_KEY|ROOT_SK|USER_SK' && { echo "FAIL: a bootstrap container takes a credential from the environment"; exit 1; }
  printf '%s\n' "$rendered" | grep -q 'name: root-secret' || { echo "FAIL: the bootstrap does not mount the root Secret as a file (control)"; exit 1; }
done
echo "bootstrap containers take no credential from the environment (control: the file mount is present)"
if grep -nE 'set -x|set -o xtrace|echo[^|]*(ROOT_SK|USER_SK|\.sk|ROOT_AK)|--from-literal|--secret-key |secretKey=' "$here"/helm/rustfs/files/*.sh; then echo "FAIL: a script traces or prints a secret"; exit 1; fi
echo "clean"
echo "== shell syntax of the scripts"
for f in "$here"/helm/rustfs/files/*.sh; do sh -n "$f"; done; echo ok

echo "== reconcile.sh raise-only rules against a stub rc, then the same test on mutants with each guard removed (must go red)"
sh "$here/hack/test-reconcile.sh" || { echo "FAIL: reconcile unit test"; exit 1; }
sh "$here/hack/test-reconcile-mutants.sh" || { echo "FAIL: a guard mutant survived"; exit 1; }
echo "== every e2e group file has a CI job and the reverse (a mutant with an uncovered group must be refused)"
"$here/hack/check-e2e-groups.sh" || { echo "FAIL: e2e groups and jobs differ"; exit 1; }
m=$(mktemp -d); mkdir -p "$m/hack/e2e" "$m/.github/workflows"; cp "$here"/hack/check-e2e-groups.sh "$m/hack/"; cp "$here"/hack/e2e/group-*.sh "$m/hack/e2e/"; cp "$here/.github/workflows/e2e.yaml" "$m/.github/workflows/"
: > "$m/hack/e2e/group-ZZ.sh"
if "$m/hack/check-e2e-groups.sh" >/dev/null 2>&1; then echo "FAIL: a group file without a job was accepted"; exit 1; fi
rm -f "$m/hack/e2e/group-ZZ.sh"; "$m/hack/check-e2e-groups.sh" >/dev/null || { echo "FAIL: the control copy was refused"; exit 1; }
rm -rf "$m"; echo "uncovered group refused; the unmodified copy passes"
echo "== shell syntax of the e2e scripts"
for f in "$here"/hack/e2e.sh "$here"/hack/e2e/*.sh; do bash -n "$f"; done; echo ok
echo "== helm unittest"
helm unittest "$c"

echo "== vendored dependency"
"$here/hack/check-vendored.sh"
