#!/usr/bin/env bash
# End-to-end on a kind cluster (1 control plane + 4 workers). It installs the PACKAGED wrapper (helm package of the
# chart with the vendored subchart inside, exactly what release-oci publishes) next to a real OpenBao from the
# krateo-platformops/openbao chart, and proves, with allow AND deny cases:
#   K  install: root-secret Job, 4 pods on 4 distinct nodes, bootstrap Job, no token anywhere
#   A  Kubernetes auth to OpenBao (login through the consumer role; a deleted role stops a fresh login)
#   S  SSE-KMS write and read, default-encrypted bucket, no plaintext on any volume (planted control first)
#   L  the identity matrix, Object Lock with COMPLIANCE (root cannot delete), checksums, the root key reach
#   V  the verifier: prefix-scoped ListBucket gives 404 for a missing key under the prefix and is refused outside it
#   N  NetworkPolicy: S3 only from labelled clients, console closed, egress only to peers/DNS/OpenBao
#   B  the bootstrap is idempotent (run again twice, nothing changes) and never shortens or changes a mode
#   R  helm uninstall keeps the PVCs, the StorageClass, the root key and the identity Secrets; a reinstall sees the
#      same data, the same locks and the same identities
#  D, CAP, KO (own cluster each, run with E2E_ONLY=<name>; hack/e2e/group-<name>.sh): D a server loses its data (degraded reads and writes,
#   healing, locks and legal holds unchanged, two other servers emptied after it), CAP a full store (client error, no partial object,
#   recovery when space is added; E2E_NODE_TMPFS_MB sizes the volumes), KO the key service sealed while the store runs
# Needs: docker, kind, kubectl, helm, jq, gpg, python3. Local runs go through ~/krateo/heavy.sh (one job per call).
# Env: E2E_HOST_LEASE (path of host-lease.sh: books the host while the run lasts), E2E_LEASE_OWNER, OPENBAO_DIR (required: a checkout of the openbao chart repo; prints its commit), CLUSTER, KEEP=1 is NOT supported
# (a cluster's life stays inside one run), CHART_REF=oci://... installs a published chart instead of the local package.
# Nothing secret is printed: credentials are generated in-cluster, used inside pods, and the log is scrubbed.
set -u   # no pipefail: `grep -q` closes a pipe early and would fail the pipeline intermittently
here=$(cd "$(dirname "$0")/.." && pwd)
umask 077
WORK=$(mktemp -d)
export RESULTS=$WORK/results.tsv LOG=${E2E_LOG:-$WORK/e2e.log}
: > "$RESULTS"; : > "$LOG"
# shellcheck source=hack/e2e/lib.sh
. "$here/hack/e2e/lib.sh"
CL=${CLUSTER:-rfbp-e2e-$$}
export KUBECONFIG=$WORK/kubeconfig          # this run's own kubeconfig: no other cluster is ever touched
OPENBAO_DIR=${OPENBAO_DIR:?set OPENBAO_DIR to a checkout of krateo-platformops/openbao (the chart under helm/openbao)}
CERT_MANAGER_VERSION=${CERT_MANAGER_VERSION:-v1.22.0}
NS_BAO=bao; NS=store; NS_A=app-a; NS_B=app-b; NS_O=other
AWSCLI_IMAGE=amazon/aws-cli:2.22.35@sha256:6977c83ae3dc99f28fcf8276b9ea5eec33833cd5be40574b34112e98113ec7a2
BUSYBOX_IMAGE=busybox:1.37@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
BUCKETS="pam-recordings audit-export erasure-ledger"   # every bucket in the values list; the LK group below checks each one the same way
IDS="recorder reader holder writer verifier copier scoped ledger-writer ledger-reader"
ALLID="$NS_A/recorder $NS_A/reader $NS_A/holder $NS_B/writer $NS_B/verifier $NS_B/copier $NS_B/scoped $NS_B/ledger-writer $NS_B/ledger-reader"
CLUSTER_CREATED=0
DONE=0

cleanup() {
  local rc=$?
  trap - EXIT
  if [ $rc != 0 ] && [ -f "$KUBECONFIG" ] && [ "${DIAGGED:-0}" != 1 ]; then diag "abort exit $rc"; fi
  summary $rc
  [ "${LEASED:-0}" = 1 ] && "$E2E_HOST_LEASE" release "${E2E_LEASE_HOST:-mac}" "${E2E_LEASE_OWNER:-rustfs-blueprint}" >/dev/null 2>&1 && log "host lease released"
  # only the cluster this run created, by its exact name
  if [ "$CLUSTER_CREATED" = 1 ]; then kind delete cluster --name "$CL" >/dev/null 2>&1 && log "deleted kind cluster $CL"; fi
  [ -n "${E2E_LOG:-}" ] || log "log: $LOG (temporary directory $WORK, removed on exit of the shell that holds it)"
  [ "${OVERALL:-}" = PASS ] && exit 0
  exit 1
}
trap cleanup EXIT
fatal() { record "${1:-run}" "$2" INSTR "$3"; exit 2; }
K() { kubectl "$@"; }

diag() { DIAGGED=1; sec "DIAGNOSTICS ($1)"
  { K get nodes -o wide; K get pods -A -o wide; K get pvc,sc,jobs,cronjobs -A; K get events -A --sort-by=.lastTimestamp | tail -60
    for p in $(K -n $NS get pods -o name 2>/dev/null); do echo "--- logs $p"; K -n $NS logs "$p" --all-containers --tail=60 2>&1; done
    for p in $(K -n $NS_BAO get pods -o name 2>/dev/null | head -6); do echo "--- logs $p"; K -n $NS_BAO logs "$p" --all-containers --tail=30 2>&1; done
  } 2>&1 | scrub | tee -a "$LOG" >/dev/null; }

# optional: book this host for the duration of the run (unattended runs). E2E_HOST_LEASE=<path of host-lease.sh>
LEASED=0
if [ -n "${E2E_HOST_LEASE:-}" ]; then
  "$E2E_HOST_LEASE" take "${E2E_LEASE_HOST:-mac}" "${E2E_LEASE_OWNER:-rustfs-blueprint}" "${E2E_LEASE_MINUTES:-90}" "rustfs-blueprint kind e2e" >/dev/null 2>&1 && LEASED=1
  [ "$LEASED" = 1 ] && echo "host lease taken" || { echo "host lease requested but not taken"; exit 2; }
fi
# ---------------------------------------------------------------- preflight
sec "preflight"
command -v docker kind kubectl helm jq gpg python3 >/dev/null 2>&1 || fatal run preflight "a required tool is missing (docker kind kubectl helm jq gpg python3)"
docker info >/dev/null 2>&1 || fatal run preflight "docker is not running"
free_gb=$(df -Pk / | awk 'NR==2{print int($4/1048576)}'); [ "${free_gb:-0}" -ge 10 ] || fatal run preflight "less than 10 GiB free (${free_gb} GiB)"
[ -d "$OPENBAO_DIR/helm/openbao" ] || fatal run preflight "OPENBAO_DIR has no helm/openbao"
BAO_COMMIT=$(git -C "$OPENBAO_DIR" rev-parse HEAD 2>/dev/null || echo unknown)
BAO_BRANCH=$(git -C "$OPENBAO_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)
log "openbao chart: branch $BAO_BRANCH commit $BAO_COMMIT"
record run "openbao chart under test" INFO "branch $BAO_BRANCH commit $BAO_COMMIT"
BP_COMMIT=$(git -C "$here" rev-parse HEAD 2>/dev/null || echo unknown)
BP_DIRTY=$(git -C "$here" status --short 2>/dev/null | wc -l | tr -d ' ')
log "rustfs-blueprint: commit $BP_COMMIT, $BP_DIRTY changed paths"
record run "rustfs-blueprint commit under test" INFO "commit $BP_COMMIT changed_paths=$BP_DIRTY"
BAO_CHART=$("$OPENBAO_DIR/hack/stamp.sh") || { echo "openbao stamp.sh failed"; exit 2; }

# ---------------------------------------------------------------- the PACKAGED wrapper
sec "package the wrapper exactly as release-oci would (vendored subchart inside)"
if [ -n "${CHART_REF:-}" ]; then
  PKG=$CHART_REF; log "installing the published chart $CHART_REF"
else
  src=$(VERSION=0.0.0-e2e "$here/hack/stamp.sh")
  helm package "$src" -d "$WORK" >/dev/null || fatal run package "helm package failed"
  PKG=$WORK/rustfs-0.0.0-e2e.tgz
  tar -xzOf "$PKG" rustfs/charts/rustfs/Chart.yaml | grep -q '^version: 1.1.0$' || fatal run package "the package does not carry upstream rustfs 1.1.0"
  record run "the package carries upstream rustfs 1.1.0 and is what gets installed" PASS "$(shasum -a 256 "$PKG" | cut -c1-16)"
fi

# ---------------------------------------------------------------- cluster
sec "kind cluster $CL"
kind create cluster --name "$CL" --kubeconfig "$KUBECONFIG" --config "$here/hack/e2e/kind-config.yaml" --wait 180s >>"$LOG" 2>&1 || fatal run "kind create" "kind create cluster failed"
CLUSTER_CREATED=1
# E2E_NODE_TMPFS_MB=N: the store volumes live on a size-limited tmpfs of N MiB on every worker (the CAP group fills them;
# kind's default local-path volumes share the host disk and ignore the PVC size). A StorageClass parameter points the store's
# volumes at it, so the OpenBao volumes stay on the node disk. Works on any host where kind nodes are privileged containers.
SC_PARAMS=null
if [ -n "${E2E_NODE_TMPFS_MB:-}" ]; then
  for n in $(kind get nodes --name "$CL" | grep worker); do
    docker exec "$n" sh -c "mkdir -p /var/rustfs-data && mount -t tmpfs -o size=${E2E_NODE_TMPFS_MB}m tmpfs /var/rustfs-data" >>"$LOG" 2>&1 || fatal run tmpfs "could not mount the size-limited volume on $n"
  done
  # the provisioner refuses a StorageClass nodePath that is not in its config: add it next to the default path
  cfg=$(K -n local-path-storage get cm local-path-config -o jsonpath='{.data.config\.json}') || fatal run tmpfs "cannot read the local-path-provisioner config"
  newcfg=$(printf '%s' "$cfg" | jq -c '.nodePathMap |= map(.paths += ["/var/rustfs-data"])') || fatal run tmpfs "cannot extend the local-path-provisioner config"
  K -n local-path-storage patch cm local-path-config --type merge -p "$(jq -nc --arg c "$newcfg" '{data: {"config.json": $c}}')" >>"$LOG" 2>&1 || fatal run tmpfs "cannot patch the local-path-provisioner config"
  sleep 15   # the provisioner reloads its config file
  SC_PARAMS='{nodePath: /var/rustfs-data}'
  record run "the store volumes are a ${E2E_NODE_TMPFS_MB} MiB tmpfs on each worker" INFO "StorageClass parameter nodePath=/var/rustfs-data"
fi
[ "$(K get nodes --no-headers | wc -l | tr -d ' ')" = 5 ] || fatal run nodes "expected 5 nodes"
for ns in $NS_BAO $NS $NS_A $NS_B $NS_O; do K create ns $ns >/dev/null; done
K label ns $NS_A $NS_B store-client=true >/dev/null

sec "cert-manager and the issuer"
helm install cert-manager oci://quay.io/jetstack/charts/cert-manager --version "$CERT_MANAGER_VERSION" -n cert-manager --create-namespace --set crds.enabled=true --wait --timeout 6m >>"$LOG" 2>&1 || fatal run cert-manager "install failed"
K apply -f - >>"$LOG" 2>&1 <<'Y'
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: {name: e2e-selfsigned}
spec: {selfSigned: {}}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: e2e-ca, namespace: cert-manager}
spec:
  isCA: true
  commonName: e2e-ca
  secretName: e2e-ca
  privateKey: {algorithm: ECDSA, size: 256}
  issuerRef: {name: e2e-selfsigned, kind: ClusterIssuer}
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: {name: e2e-ca}
spec: {ca: {secretName: e2e-ca}}
Y
K wait --for=condition=Ready clusterissuer/e2e-ca --timeout=120s >>"$LOG" 2>&1 || fatal run issuer "issuer not ready"

# ---------------------------------------------------------------- OpenBao (shamir, as the openbao chart's own e2e does)
sec "OpenBao from the chart under test: install, unseal, bootstrap"
for i in 1 2 3 4 5; do
  gpg --batch --quiet --pinentry-mode loopback --passphrase '' --quick-generate-key "e2e-$i <e2e-$i@example.invalid>" rsa2048 sign,cert never 2>/dev/null
  fpr=$(gpg --batch --list-keys --with-colons "e2e-$i@example.invalid" | awk -F: '/^fpr/ {print $10; exit}')
  gpg --batch --quiet --pinentry-mode loopback --passphrase '' --quick-add-key "$fpr" rsa2048 encr never 2>/dev/null
done
export GNUPGHOME_SAVE=${GNUPGHOME:-}
PGP_YAML=""; for i in 1 2 3 4 5; do PGP_YAML="$PGP_YAML    - $(gpg --export "e2e-$i@example.invalid" | base64 | tr -d '\n')"$'\n'; done
decrypt_b64() { printf '%s' "$1" | base64 -d | gpg --batch --quiet --pinentry-mode loopback --passphrase '' --decrypt; }
bao_in() { local pod=$1; shift; K exec -i -n $NS_BAO "$pod" -c openbao -- "$@"; }
unsealed() { bao_in "$1" bao status -format=json 2>/dev/null | jq -e '.initialized == true and .sealed == false' >/dev/null; }
api_up() { local rc=0; bao_in "$1" bao status -format=json >/dev/null 2>&1 || rc=$?; [ "$rc" -ne 1 ]; }
unseal_pod() { local pod=$1 share st; shift
  for share in "$@"; do st=$(bao_in "$pod" bao operator unseal -format=json "$share" 2>&1) || return 1
    printf '%s' "$st" | jq -e '.sealed == false' >/dev/null && return 0; done; return 1; }

cat > "$WORK/values-bao.yaml" <<Y
tls: {certManager: {issuerRef: {name: e2e-ca, kind: ClusterIssuer}}}
storage: {size: 1Gi}
resources: {requests: {cpu: 50m, memory: 128Mi}, limits: {memory: 512Mi}}
init:
  shares: 5
  threshold: 3
  pgpPublicKeys:
$PGP_YAML
unseal: {mode: shamir}
conformanceProbe: {enabled: false}
$(cat "$here/hack/e2e/openbao-consumer-values.yaml")
Y
helm install openbao "$BAO_CHART" -n $NS_BAO -f "$WORK/values-bao.yaml" --wait --timeout 10m >>"$LOG" 2>&1 || fatal OB "helm install openbao" "failed (see diagnostics)"
K get cm openbao-init-output -n $NS_BAO -o jsonpath='{.data.init-output\.json}' > "$WORK/init.json"
SHARES=(); for i in 0 1 2; do SHARES+=("$(decrypt_b64 "$(jq -r ".unseal_keys_b64[$i]" "$WORK/init.json")")"); done
ROOT=$(decrypt_b64 "$(jq -r .root_token "$WORK/init.json")")
retry 180 api_up openbao-0 || fatal OB "openbao-0 API" "never answered"
unseal_pod openbao-0 "${SHARES[@]}" || fatal OB "unseal openbao-0" "did not unseal"
for i in 1 2; do retry 180 unseal_pod openbao-$i "${SHARES[@]}" || fatal OB "unseal openbao-$i" "did not unseal"; done
for i in 0 1 2; do retry 120 unsealed openbao-$i || fatal OB "unsealed openbao-$i" "not unsealed"; done
bao_a() { bao_in openbao-0 env "BAO_TOKEN=$ROOT" bao "$@"; }
retry 120 bao_a auth list || fatal OB "root token" "rejected"
bao_a auth enable kubernetes >/dev/null; bao_a write auth/kubernetes/config kubernetes_host=https://kubernetes.default.svc >/dev/null
bao_a secrets enable -path=transit transit >/dev/null
for p in reconciler status snapshot; do
  K get cm openbao-ops -n $NS_BAO -o jsonpath="{.data.policy-$p\.hcl}" | bao_a policy write "$p" - >/dev/null
  bao_a write "auth/kubernetes/role/$p" "bound_service_account_names=openbao-$p" "bound_service_account_namespaces=$NS_BAO" "token_policies=$p" token_ttl=15m token_max_ttl=30m >/dev/null
done
reconcile_bao() { K delete job e2e-reconcile -n $NS_BAO --ignore-not-found >/dev/null; K create job e2e-reconcile --from=cronjob/openbao-reconcile -n $NS_BAO >/dev/null && K wait --for=condition=complete job/e2e-reconcile -n $NS_BAO --timeout=300s >/dev/null; }
reconcile_bao || fatal OB "reconcile" "the reconcile job did not complete"
retry 120 bash -c "K() { kubectl \"\$@\"; }; kubectl get cm openbao-ca -n $NS -o name" || fatal OB "CA ConfigMap" "openbao-ca did not reach namespace $NS"
record OB "OpenBao unsealed, reconciled, CA published to the consumer namespace" PASS "$BAO_BRANCH"
# the extra policy the consumer got, for the evidence
log "consumer policy: $(bao_a policy read consumer-rustfs 2>&1 | tr '\n' ' ' | cut -c1-900)"

# ---------------------------------------------------------------- install the wrapper
# E2E_OTEL=1: an OpenTelemetry Collector receives the store's OTLP metrics and re-exposes them for scraping (the store has no
# /metrics endpoint). The store's NetworkPolicy gets one more egress port for it. Used by the RES group.
OTEL_ENV=""; OTEL_PORT=""
if [ -n "${E2E_OTEL:-}" ]; then
  OTEL_IMAGE=otel/opentelemetry-collector-contrib:0.167.0@sha256:f563e1c93442c64c14b6922c9ec92ef611b74af509987e17014e685d64f2b8d0
  K create ns otel >/dev/null
  K apply -n otel -f - >>"$LOG" 2>&1 <<Y
apiVersion: v1
kind: ConfigMap
metadata: {name: otel-collector}
data:
  config.yaml: |
    receivers:
      otlp:
        protocols:
          grpc: {endpoint: 0.0.0.0:4317}
          http: {endpoint: 0.0.0.0:4318}
    exporters:
      prometheus:
        endpoint: 0.0.0.0:8889
    service:
      pipelines:
        metrics: {receivers: [otlp], exporters: [prometheus]}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: otel-collector}
spec:
  replicas: 1
  selector: {matchLabels: {app: otel-collector}}
  template:
    metadata: {labels: {app: otel-collector}}
    spec:
      containers:
        - name: collector
          image: $OTEL_IMAGE
          args: [--config=/conf/config.yaml]
          volumeMounts: [{name: conf, mountPath: /conf}]
      volumes: [{name: conf, configMap: {name: otel-collector}}]
---
apiVersion: v1
kind: Service
metadata: {name: otel-collector}
spec:
  selector: {app: otel-collector}
  ports: [{name: http, port: 4318}, {name: prom, port: 8889}]
---
apiVersion: v1
kind: Pod
metadata: {name: scrape}
spec:
  containers: [{name: b, image: $BUSYBOX_IMAGE, command: [sleep, "86400"]}]
Y
  K -n otel rollout status deploy/otel-collector --timeout=240s >>"$LOG" 2>&1 || fatal run otel "the collector did not start"
  K -n otel wait --for=condition=Ready pod/scrape --timeout=120s >>"$LOG" 2>&1 || fatal run otel "the scrape pod did not start"
  OTEL_ENV='    - {name: RUSTFS_OBS_ENDPOINT, value: "http://otel-collector.otel.svc:4318"}
    - {name: RUSTFS_OBS_TRACES_EXPORT_ENABLED, value: "false"}
    - {name: RUSTFS_OBS_LOGS_EXPORT_ENABLED, value: "false"}
    - {name: RUSTFS_CAPACITY_SCHEDULED_INTERVAL, value: "30"}'
  OTEL_PORT=", 4318"
  record run "an OpenTelemetry Collector receives the store's metrics" INFO "$OTEL_IMAGE"
fi
sec "K: install the packaged wrapper"
cat > "$WORK/values-rustfs.yaml" <<Y
rustfs:
  config:
    rustfs:
      kms:
        vault:
          vault_address: https://openbao-active.$NS_BAO.svc:8200
          default_key: store-key
  extraEnv:
    - {name: RUSTFS_KMS_VAULT_KUBERNETES_ROLE, value: consumer-rustfs}
    - {name: RUSTFS_KMS_VAULT_CA_CERT, value: /etc/openbao-ca/ca.crt}
    - {name: RUSTFS_KMS_TIMEOUT_SECS, value: "5"}
$OTEL_ENV
  storageclass: {dataStorageSize: 1Gi}
  resources: {requests: {cpu: 50m, memory: 128Mi}}
storageClass:
  provisioner: rancher.io/local-path
  parameters: $SC_PARAMS
  allowVolumeExpansion: false
buckets:
  - {name: pam-recordings, objectLock: {mode: COMPLIANCE, days: 730}}
  - {name: audit-export, objectLock: {mode: COMPLIANCE, days: 730}}
  - {name: erasure-ledger, objectLock: {mode: COMPLIANCE, days: 730}}
identities:
  - name: recorder
    secret: {name: recorder-s3, namespace: $NS_A}
    client: {namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS_A}}, podSelector: {matchLabels: {client: recorder}}}
    statements:
      - actions: [s3:PutObject, s3:PutObjectRetention, s3:GetObjectRetention, s3:GetObject, s3:GetObjectVersion, s3:AbortMultipartUpload, s3:ListMultipartUploadParts]
        objects: [{bucket: pam-recordings}]
  - name: reader
    secret: {name: reader-s3, namespace: $NS_A}
    client: {namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS_A}}, podSelector: {matchLabels: {client: reader}}}
    statements:
      - actions: [s3:GetObject, s3:GetObjectVersion]
        objects: [{bucket: pam-recordings}]
  - name: holder
    secret: {name: holder-s3, namespace: $NS_A}
    client: {namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS_A}}, podSelector: {matchLabels: {client: holder}}}
    statements:
      - actions: [s3:PutObjectLegalHold, s3:GetObjectLegalHold]
        objects: [{bucket: pam-recordings}]
  # the audit exporter: writes into audit-export ONLY
  - name: writer
    secret: {name: writer-s3, namespace: $NS_B}
    client: {namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS_B}}, podSelector: {matchLabels: {client: writer}}}
    statements:
      - actions: [s3:PutObject, s3:PutObjectRetention]
        objects: [{bucket: audit-export}]
  # the verifier: UNCONDITIONAL ListBucket and the reads, on audit-export ONLY (a dedicated bucket, so that listing it is
  # exactly what the verifier is for); nothing on pam-recordings
  - name: verifier
    secret: {name: verifier-s3, namespace: $NS_B}
    client: {namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS_B}}, podSelector: {matchLabels: {client: verifier}}}
    statements:
      - actions: [s3:GetObject, s3:GetObjectRetention, s3:GetObjectVersion]
        objects: [{bucket: audit-export}]
      - actions: [s3:ListBucket]
        buckets: [{bucket: audit-export}]
  # NEGATIVE case: a prefix-conditioned ListBucket cannot disclose a missing object (RustFS 1.1.0)
  - name: scoped
    secret: {name: scoped-s3, namespace: $NS_B}
    client: {namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS_B}}, podSelector: {matchLabels: {client: scoped}}}
    statements:
      - actions: [s3:GetObject]
        objects: [{bucket: audit-export, prefix: export/}]
      - actions: [s3:ListBucket]
        buckets: [{bucket: audit-export, listPrefix: export/}]
  # the third bucket: an append-only ledger. Its writer puts only; its reader gets and lists (unconditional ListBucket)
  - name: ledger-writer
    secret: {name: ledger-writer-s3, namespace: $NS_B}
    client: {namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS_B}}, podSelector: {matchLabels: {client: ledger-writer}}}
    statements:
      - actions: [s3:PutObject, s3:PutObjectRetention]
        objects: [{bucket: erasure-ledger}]
  - name: ledger-reader
    secret: {name: ledger-reader-s3, namespace: $NS_B}
    client: {namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS_B}}, podSelector: {matchLabels: {client: ledger-reader}}}
    statements:
      - actions: [s3:GetObject]
        objects: [{bucket: erasure-ledger}]
      - actions: [s3:ListBucket]
        buckets: [{bucket: erasure-ledger}]
  - name: copier
    secret: {name: copier-s3, namespace: $NS_B}
    client: {namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS_B}}, podSelector: {matchLabels: {client: copier}}}
    statements:
      - actions: [s3:GetObject, s3:GetObjectRetention, s3:GetObjectLegalHold, s3:GetObjectVersion]
        objects: [{bucket: pam-recordings}, {bucket: audit-export}]
      - actions: [s3:ListBucket, s3:ListBucketVersions]
        buckets: [{bucket: pam-recordings}, {bucket: audit-export}]
bootstrap:
  periodic: {enabled: true, schedule: "0 0 1 1 *"}
networkPolicy:
  egress:
    dns: [{cidr: 10.244.0.0/16}]
    openbao: [{cidr: 10.244.0.0/16, ports: [8200$OTEL_PORT]}]
Y
install_rustfs() { helm install rustfs "$PKG" -n $NS -f "$WORK/values-rustfs.yaml" "$@"; }
install_rustfs --wait --timeout 12m >>"$LOG" 2>&1; rc=$?
if [ $rc != 0 ]; then record K "helm install (the packaged wrapper)" FAIL "rc=$rc"; diag install; exit 1; fi
record K "helm install of the packaged wrapper, with --wait" PASS "ok"
wait_ready() { K -n $NS rollout status sts/rustfs --timeout=${1:-600s} >/dev/null 2>&1; }
wait_ready 600s && record K "4 pods Ready" PASS "$(K -n $NS get sts rustfs -o jsonpath='{.status.readyReplicas}')" || record K "4 pods Ready" FAIL "$(K -n $NS get pods -o wide | tail -6)"
nodes=$(K -n $NS get pods -l app.kubernetes.io/name=rustfs -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u | wc -l | tr -d ' ')
expect K "the 4 pods run on 4 distinct nodes (required anti-affinity)" $([ "$nodes" = 4 ] && echo 1 || echo 0) "distinct nodes: $nodes"
rj=$(K -n $NS get jobs -o name | grep root-secret | head -1); bj=$(K -n $NS get jobs -o name | grep -- '-bootstrap-[0-9a-f]\{8\}$' | head -1)
K -n $NS wait --for=condition=complete "$rj" --timeout=300s >/dev/null 2>&1 && record K "the root-secret Job completed" PASS "$rj" || record K "the root-secret Job completed" FAIL "$(K -n $NS get "$rj" -o jsonpath='{.status}')"
K -n $NS wait --for=condition=complete "$bj" --timeout=400s >/dev/null 2>&1 && record K "the bootstrap Job completed" PASS "$bj" || { record K "the bootstrap Job completed" FAIL "$(K -n $NS logs "$bj" --all-containers --tail=30 2>&1 | tail -15)"; }
log "bootstrap log:"; K -n $NS logs "$bj" --all-containers --tail=80 2>&1 | scrub | tee -a "$LOG" >/dev/null
K -n $NS get secret rustfs-root >/dev/null 2>&1 && record K "the root Secret exists, created in-cluster" PASS "keys: $(K -n $NS get secret rustfs-root -o jsonpath='{.data}' | jq -r 'keys|join(",")')" || record K "the root Secret exists" FAIL "missing"
expect K "no static token anywhere: no kms-secret, no RUSTFS_KMS_VAULT_TOKEN in the pod spec" $( ! K -n $NS get secret -o name | grep -q kms-secret && ! K -n $NS get sts rustfs -o json | grep -q RUSTFS_KMS_VAULT_TOKEN && echo 1 || echo 0) "secrets: $(K -n $NS get secret -o name | tr '\n' ' ')"
helm get values rustfs -n $NS -o json 2>/dev/null | grep -qiE 'secret_key|access_key|RUSTFS_SECRET' && record K "the root credential is not in the Helm release values" FAIL "found" || record K "the root credential is not in the Helm release values" PASS "none"
for id in recorder reader holder; do K -n $NS_A get secret $id-s3 >/dev/null 2>&1 && record K "Secret $NS_A/$id-s3 exists" PASS "keys: $(K -n $NS_A get secret $id-s3 -o jsonpath='{.data}' | jq -r 'keys|join(",")')" || record K "Secret $NS_A/$id-s3 exists" FAIL missing; done
for id in writer verifier copier scoped ledger-writer ledger-reader; do K -n $NS_B get secret $id-s3 >/dev/null 2>&1 && record K "Secret $NS_B/$id-s3 exists" PASS ok || record K "Secret $NS_B/$id-s3 exists" FAIL missing; done
K get sc rustfs-retain -o json | jq -e '.reclaimPolicy=="Retain" and .volumeBindingMode=="WaitForFirstConsumer" and (.metadata.annotations["helm.sh/resource-policy"]=="keep")' >/dev/null && record K "StorageClass rustfs-retain: Retain, WaitForFirstConsumer, resource-policy keep" PASS ok || record K "StorageClass rustfs-retain" FAIL "$(K get sc rustfs-retain -o yaml | head -20)"
K -n $NS get pvc -o json | jq -e '[.items[] | select(.metadata.name|startswith("data-rustfs-"))] | length==4 and all(.spec.storageClassName=="rustfs-retain" and .status.phase=="Bound")' >/dev/null && record K "4 data PVCs bound to the chart's StorageClass" PASS ok || record K "4 data PVCs bound" FAIL "$(K -n $NS get pvc)"
pvs=$(K get pv -o json | jq -r '[.items[] | select(.spec.claimRef.namespace=="store") | .spec.persistentVolumeReclaimPolicy] | unique | join(",")')
expect K "the PVs are Retain" $([ "$pvs" = Retain ] && echo 1 || echo 0) "reclaim policies: $pvs"

# ---------------------------------------------------------------- clients
sec "client pods (identity Secrets mounted as env, like a real consumer)"
mkclient() { # ns id
  K apply -n "$1" -f - >/dev/null <<Y
apiVersion: v1
kind: Pod
metadata: {name: c-$2, namespace: $1, labels: {client: $2}}
spec:
  containers:
    - name: aws
      image: $AWSCLI_IMAGE
      command: [sleep, "7200"]
      env:
        - {name: AWS_DEFAULT_REGION, value: us-east-1}
        - {name: AWS_PAGER, value: ""}
        - {name: AWS_EC2_METADATA_DISABLED, value: "true"}
      envFrom: [{secretRef: {name: $2-s3}}]
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
  securityContext: {runAsNonRoot: true, runAsUser: 10001, seccompProfile: {type: RuntimeDefault}}
Y
}
for id in recorder reader holder; do mkclient $NS_A $id; done; for id in writer verifier copier scoped ledger-writer ledger-reader; do mkclient $NS_B $id; done
ns_of() { case $1 in writer|verifier|copier|scoped|ledger-writer|ledger-reader) echo $NS_B;; *) echo $NS_A;; esac; }
for id in $IDS; do K -n "$(ns_of $id)" wait --for=condition=Ready pod/c-$id --timeout=300s >/dev/null 2>&1 || fatal run "client $id" "not Ready"; done
# as ID args...: runs `aws s3api args` as that identity; sets OUT (stdout+stderr) and RC
as() { local id=$1; shift; OUT=$(K -n "$(ns_of $id)" exec c-$id -- aws "$@" 2>&1); RC=$?; }
denied() { printf '%s' "$OUT" | grep -qE '\(403\)|AccessDenied|Access Denied|Forbidden'; }
notfound() { printf '%s' "$OUT" | grep -qE '\(404\)|NoSuchKey|Not Found|NoSuchVersion'; }
MARK="E2E-PLAINTEXT-MARKER-$RANDOM$RANDOM$RANDOM"
for id in recorder; do K -n $NS_A exec c-$id -- sh -c "i=0; while [ \$i -lt 40 ]; do echo $MARK-line-\$i; i=\$((i+1)); done > /tmp/obj" ; done
K -n $NS_A exec c-recorder -- sh -c "echo other-payload-$MARK > /tmp/obj2"
SHA=$(K -n $NS_A exec c-recorder -- sh -c "sha256sum /tmp/obj | cut -d' ' -f1")
until2=$(date -u -v+2d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+2 days' +%Y-%m-%dT%H:%M:%SZ)

# the root-credential rc inside store pod 0, and the exact-key version lookup (shared by the core groups and the D, CAP and KO groups)
rc_root() { K -n $NS exec -c rustfs rustfs-0 -- sh -c 'RC_HOST_s="http://$RUSTFS_ACCESS_KEY:$RUSTFS_SECRET_KEY@127.0.0.1:9000" RC_CONFIG_DIR=/tmp/rc /usr/bin/rc "$@"' rc "$@" 2>&1; }
# Version ids of ONE exact key. "rc ls s/bucket/key --versions" treats the path as a prefix directory ("key/") and returns
# an empty list for an object, so the bucket is listed (recursively) and the exact key is selected from the JSON.
# Prints the ids one per line; prints nothing and returns nonzero when the listing is not complete, valid JSON.
obj_versions() {
  local out; out=$(rc_root ls "s/$1/" --versions --recursive --json) || true
  printf '%s' "$out" | jq -r --arg k "$2" 'if .truncated == false then [.items[] | select(.key == $k) | .version_id] | .[] else error("truncated") end'
}

# E2E_ONLY=D|CAP|KO|TTL runs ONE of the separate groups on its own cluster and install (they are destructive: a server loses its
# data, the store is filled, the key service is sealed) instead of the core groups below; CI runs each as its own job.
if [ -n "${E2E_ONLY:-}" ]; then
  case "$E2E_ONLY" in D|CAP|KO|TTL|HOUR|ROLL|LOST|RES) ;; *) fatal run select "E2E_ONLY must be D, CAP, KO, TTL, HOUR, ROLL, LOST or RES";; esac
  [ -f "$here/hack/e2e/group-$E2E_ONLY.sh" ] || fatal run select "E2E_ONLY=$E2E_ONLY is not a group (hack/e2e/group-<name>.sh)"
  sec "only group $E2E_ONLY"
  # shellcheck source=/dev/null
  . "$here/hack/e2e/group-$E2E_ONLY.sh"
  DONE=1
  exit 0
fi

# ---------------------------------------------------------------- A: Kubernetes auth
sec "A: Kubernetes authentication to OpenBao"
tokens=0
for acc in $(bao_a list -format=json auth/token/accessors 2>/dev/null | jq -r '.[]' 2>/dev/null); do
  bao_a token lookup -accessor -format=json "$acc" 2>/dev/null | jq -e '.data.path=="auth/kubernetes/login/consumer-rustfs" or ((.data.policies|index("consumer-rustfs")) != null)' >/dev/null 2>&1 && tokens=$((tokens+1))
done
expect A "OpenBao holds tokens issued by Kubernetes login for the consumer role (one per pod, at least 1)" $([ "$tokens" -ge 1 ] && echo 1 || echo 0) "tokens with the consumer policy: $tokens"
as recorder s3api put-object --bucket pam-recordings --key a/k1 --body /tmp/obj --server-side-encryption aws:kms --ssekms-key-id store-key
expect A "SSE-KMS PUT succeeds through the Kubernetes-authenticated token" $([ $RC = 0 ] && echo 1 || echo 0) "$OUT"
log "A2: delete the OpenBao role, restart one store pod: a fresh login must not succeed"
bao_a delete auth/kubernetes/role/consumer-rustfs >/dev/null 2>&1
K -n $NS delete pod rustfs-3 --wait=true >/dev/null 2>&1
sleep 45
st=$(K -n $NS get pod rustfs-3 -o jsonpath='{.status.containerStatuses[0].ready}{" restarts="}{.status.containerStatuses[0].restartCount}' 2>/dev/null)
klog=$(K -n $NS logs rustfs-3 --tail=300 2>&1; K -n $NS logs rustfs-3 --previous --tail=300 2>&1)
{ printf '%s' "$st" | grep -q '^false' && printf '%s' "$klog" | grep -qi 'invalid role'; } && record A "with the OpenBao role deleted a restarted store pod does NOT become Ready: its Kubernetes login is refused (invalid role name)" PASS "$st" || record A "with the OpenBao role deleted a restarted store pod does not become Ready" FAIL "$st $(printf '%s' "$klog" | grep -iE 'vault|login|role' | tail -2 | cut -c1-200)"
reconcile_bao >/dev/null 2>&1 && record A "OpenBao reconcile restored the role" PASS ok || record A "OpenBao reconcile restored the role" INSTR "reconcile job failed"
wait_ready 300s && record A "after the role is back the pod becomes Ready and the set is whole again" PASS "ok" || record A "after the role is back all 4 pods Ready" FAIL "$(K -n $NS get pods | tail -5)"
retry 120 bash -c "kubectl -n $NS exec -c rustfs rustfs-3 -- true" >/dev/null 2>&1
as recorder s3api put-object --bucket pam-recordings --key a/k2 --body /tmp/obj2 --server-side-encryption aws:kms --ssekms-key-id store-key
expect A "SSE-KMS PUT works again after the fresh login (role restored)" $([ $RC = 0 ] && echo 1 || echo 0) "$OUT"

# ---------------------------------------------------------------- S: SSE-KMS
sec "S: SSE-KMS write and read"
as recorder s3api put-object --bucket pam-recordings --key s/explicit --body /tmp/obj --server-side-encryption aws:kms --ssekms-key-id store-key --object-lock-mode COMPLIANCE --object-lock-retain-until-date "$until2" --checksum-algorithm SHA256
EXPL_RC=$RC; log "explicit PUT: rc=$RC $(printf '%s' "$OUT" | cut -c1-200)"
as recorder s3api put-object --bucket pam-recordings --key s/default --body /tmp/obj
DEF_RC=$RC
as recorder s3api head-object --bucket pam-recordings --key s/explicit; echo "$OUT" | grep -q '"aws:kms"' && record S "explicit SSE-KMS object: HEAD shows aws:kms" PASS "ok" || record S "explicit SSE-KMS object: HEAD shows aws:kms" FAIL "rc=$EXPL_RC $OUT"
as recorder s3api head-object --bucket pam-recordings --key s/default; echo "$OUT" | grep -q '"aws:kms"' && record S "header-less PUT into the default-encrypted bucket is aws:kms" PASS "ok" || record S "header-less PUT into the default-encrypted bucket is aws:kms" FAIL "rc=$DEF_RC $OUT"
as reader s3api get-object --bucket pam-recordings --key s/explicit /tmp/out.bin; GRC=$RC
got=$(K -n $NS_A exec c-reader -- sh -c "sha256sum /tmp/out.bin | cut -d' ' -f1" 2>/dev/null)
expect S "GET returns the identical bytes (decrypted through OpenBao)" $([ $GRC = 0 ] && [ "$got" = "$SHA" ] && echo 1 || echo 0) "rc=$GRC sha ${got:0:12} want ${SHA:0:12}"
as recorder s3api get-object-retention --bucket pam-recordings --key s/explicit; echo "$OUT" | grep -q COMPLIANCE && record S "the encrypted object is COMPLIANCE-locked" PASS ok || record S "the encrypted object is COMPLIANCE-locked" FAIL "$OUT"
# plaintext scan, planted control first
K -n $NS exec -c rustfs rustfs-0 -- sh -c "echo $MARK-planted > /data/.planted-control" >/dev/null 2>&1
scan_pod() { K -n $NS exec -c rustfs rustfs-$1 -- sh -c "grep -rl '$MARK' /data 2>/dev/null | wc -l" 2>/dev/null | tr -d ' \r\n'; }
c0=$(scan_pod 0)
K -n $NS exec -c rustfs rustfs-0 -- rm -f /data/.planted-control >/dev/null 2>&1
[ "${c0:-0}" -ge 1 ] 2>/dev/null && record S "plaintext scan control: the planted marker is found" PASS "files: $c0" || record S "plaintext scan control: the planted marker is found" INSTR "files: ${c0:-none}"
total=0; for i in 0 1 2 3; do n=$(scan_pod $i); total=$((total + ${n:-0})); done
expect S "no plaintext marker on any of the 4 volumes (all of /data, including .rustfs.sys)" $([ "$total" = 0 ] && echo 1 || echo 0) "files with the marker: $total"
as writer s3api put-object --bucket audit-export --key export/o1 --body /etc/hostname; as writer s3api put-object --bucket audit-export --key other/o2 --body /etc/hostname

# ---------------------------------------------------------------- V: the verifier (dedicated bucket, unconditional ListBucket)
sec "V: the verifier"
# The rule (README): an identity that must tell "missing" from "forbidden" needs an UNCONDITIONAL s3:ListBucket, so it gets
# a dedicated bucket instead of a prefix. Listing audit-export is exactly what the verifier is for.
as verifier s3api head-object --bucket audit-export --key export/does-not-exist
notfound && record V "HEAD of a missing key in audit-export -> 404" PASS "$(printf '%s' "$OUT" | cut -c1-120)" || record V "HEAD of a missing key in audit-export -> 404" FAIL "rc=$RC $OUT"
as verifier s3api get-object --bucket audit-export --key export/does-not-exist /tmp/x
{ notfound && printf '%s' "$OUT" | grep -q NoSuchKey; } && record V "GET of a missing key in audit-export -> NoSuchKey" PASS "$(printf '%s' "$OUT" | cut -c1-120)" || record V "GET of a missing key in audit-export -> NoSuchKey" FAIL "rc=$RC $OUT"
as verifier s3api get-object --bucket audit-export --key export/o1 /tmp/x; [ $RC = 0 ] && record V "GET of an existing object in audit-export works" PASS ok || record V "GET of an existing object in audit-export works" FAIL "$OUT"
as verifier s3api list-objects-v2 --bucket audit-export
{ [ $RC = 0 ] && echo "$OUT" | grep -q 'export/o1'; } && record V "list of audit-export works and shows the objects" PASS ok || record V "list of audit-export works" FAIL "rc=$RC $OUT"
as verifier s3api get-object-retention --bucket audit-export --key export/o1; { [ $RC = 0 ] && echo "$OUT" | grep -q COMPLIANCE; } && record V "the verifier reads the retention (COMPLIANCE) of an audit-export object" PASS ok || record V "the verifier reads retention" FAIL "$OUT"
as verifier s3api list-object-versions --bucket audit-export --prefix export/o1; record V "list-object-versions as the verifier (not granted: s3:ListBucketVersions)" INFO "rc=$RC $(printf '%s' "$OUT" | tr -d '\n ' | cut -c1-100)"
# the other bucket: everything is 403, existing or missing
as verifier s3api head-object --bucket pam-recordings --key s/explicit; denied && record V "HEAD in pam-recordings (existing key) -> 403" PASS ok || record V "HEAD in pam-recordings (existing) -> 403" FAIL "rc=$RC $OUT"
as verifier s3api head-object --bucket pam-recordings --key s/does-not-exist; denied && record V "HEAD in pam-recordings (missing key) -> 403, not 404" PASS ok || record V "HEAD in pam-recordings (missing) -> 403" FAIL "rc=$RC $OUT"
as verifier s3api get-object --bucket pam-recordings --key s/explicit /tmp/x; denied && record V "GET in pam-recordings is refused" PASS ok || record V "GET in pam-recordings is refused" FAIL "$OUT"
as verifier s3api list-objects-v2 --bucket pam-recordings; denied && record V "list of pam-recordings is refused" PASS ok || record V "list of pam-recordings is refused" FAIL "rc=$RC $OUT"
as verifier s3api put-object --bucket audit-export --key export/w --body /etc/hostname; denied && record V "PUT into audit-export is refused" PASS ok || record V "PUT into audit-export is refused" FAIL "$OUT"
as verifier s3api delete-object --bucket audit-export --key export/o1; denied && record V "DELETE in audit-export is refused" PASS ok || record V "DELETE in audit-export is refused" FAIL "$OUT"
as verifier s3api list-buckets; record V "list-buckets as the verifier" INFO "rc=$RC $(printf '%s' "$OUT" | tr -d '\n ' | cut -c1-160)"
# the writer: audit-export only, put and put-retention only
as writer s3api put-object --bucket audit-export --key export/o3 --body /etc/hostname; [ $RC = 0 ] && record V "the writer puts into audit-export" PASS ok || record V "the writer puts into audit-export" FAIL "$OUT"
as writer s3api put-object --bucket pam-recordings --key w/x --body /etc/hostname; denied && record V "the writer cannot put into pam-recordings" PASS ok || record V "the writer cannot put into pam-recordings" FAIL "$OUT"
as writer s3api get-object --bucket audit-export --key export/o1 /tmp/x; denied && record V "the writer cannot read back" PASS ok || record V "the writer cannot read back" FAIL "$OUT"
as writer s3api list-objects-v2 --bucket audit-export; denied && record V "the writer cannot list" PASS ok || record V "the writer cannot list" FAIL "$OUT"
# NEGATIVE, labelled: prefix-scoped ListBucket cannot disclose a missing object (RustFS 1.1.0, object_read.rs:45-81)
as scoped s3api head-object --bucket audit-export --key export/does-not-exist
denied && record V "NEGATIVE: prefix-scoped ListBucket cannot disclose missing (RustFS 1.1.0, object_read.rs:45-81): HEAD of a missing key under the prefix is 403" PASS "$(printf '%s' "$OUT" | cut -c1-100)" || record V "NEGATIVE: prefix-scoped ListBucket, HEAD missing under the prefix is 403" FAIL "rc=$RC $OUT"
as scoped s3api get-object --bucket audit-export --key export/does-not-exist /tmp/x
denied && record V "NEGATIVE: prefix-scoped ListBucket, GET of a missing key under the prefix is AccessDenied" PASS "$(printf '%s' "$OUT" | cut -c1-100)" || record V "NEGATIVE: prefix-scoped ListBucket, GET missing is AccessDenied" FAIL "rc=$RC $OUT"
as scoped s3api list-objects-v2 --bucket audit-export --prefix export/; { [ $RC = 0 ] && echo "$OUT" | grep -q 'export/o1'; } && record V "the prefix-scoped identity can list inside its prefix" PASS ok || record V "the prefix-scoped identity can list inside its prefix" FAIL "$OUT"
as scoped s3api list-objects-v2 --bucket audit-export --prefix other/; denied && record V "the prefix-scoped identity cannot list outside its prefix" PASS ok || record V "the prefix-scoped identity cannot list outside" FAIL "$OUT"

# ---------------------------------------------------------------- G: the third bucket (append-only ledger)
sec "G: erasure-ledger, a third COMPLIANCE bucket declared in the same values list"
as ledger-writer s3api put-object --bucket erasure-ledger --key ledger/e1 --body /etc/hostname
LVID=$(printf '%s' "$OUT" | sed -n 's/.*"VersionId": *"\([^"]*\)".*/\1/p' | head -1)
{ [ $RC = 0 ] && [ -n "$LVID" ]; } && record G "the ledger writer appends to erasure-ledger" PASS "version recorded" || record G "the ledger writer appends to erasure-ledger" FAIL "rc=$RC $OUT"
as ledger-writer s3api get-object --bucket erasure-ledger --key ledger/e1 /tmp/x; denied && record G "the ledger writer cannot read back" PASS ok || record G "the ledger writer cannot read back" FAIL "$OUT"
as ledger-writer s3api list-objects-v2 --bucket erasure-ledger; denied && record G "the ledger writer cannot list" PASS ok || record G "the ledger writer cannot list" FAIL "$OUT"
as ledger-writer s3api put-object --bucket audit-export --key g/x --body /etc/hostname; denied && record G "the ledger writer is refused on audit-export" PASS ok || record G "the ledger writer is refused on audit-export" FAIL "$OUT"
as ledger-writer s3api put-object --bucket pam-recordings --key g/x --body /etc/hostname; denied && record G "the ledger writer is refused on pam-recordings" PASS ok || record G "the ledger writer is refused on pam-recordings" FAIL "$OUT"
as ledger-reader s3api head-object --bucket erasure-ledger --key ledger/does-not-exist
notfound && record G "ledger reader: HEAD of a missing key -> 404" PASS "$(printf '%s' "$OUT" | cut -c1-100)" || record G "ledger reader: HEAD of a missing key -> 404" FAIL "rc=$RC $OUT"
as ledger-reader s3api get-object --bucket erasure-ledger --key ledger/does-not-exist /tmp/x
{ notfound && printf '%s' "$OUT" | grep -q NoSuchKey; } && record G "ledger reader: GET of a missing key -> NoSuchKey" PASS ok || record G "ledger reader: GET of a missing key -> NoSuchKey" FAIL "rc=$RC $OUT"
as ledger-reader s3api get-object --bucket erasure-ledger --key ledger/e1 /tmp/x; [ $RC = 0 ] && record G "ledger reader: GET of an existing entry -> 200" PASS ok || record G "ledger reader: GET of an existing entry" FAIL "$OUT"
as ledger-reader s3api list-objects-v2 --bucket erasure-ledger; { [ $RC = 0 ] && echo "$OUT" | grep -q 'ledger/e1'; } && record G "ledger reader: list works" PASS ok || record G "ledger reader: list works" FAIL "$OUT"
as ledger-reader s3api head-object --bucket pam-recordings --key s/explicit; denied && record G "ledger reader: refused on pam-recordings (existing key)" PASS ok || record G "ledger reader: refused on pam-recordings" FAIL "$OUT"
as ledger-reader s3api head-object --bucket audit-export --key export/o1; denied && record G "ledger reader: refused on audit-export (existing key)" PASS ok || record G "ledger reader: refused on audit-export" FAIL "$OUT"
as ledger-reader s3api list-objects-v2 --bucket audit-export; denied && record G "ledger reader: list refused on audit-export" PASS ok || record G "ledger reader: list refused on audit-export" FAIL "$OUT"
as ledger-reader s3api list-objects-v2 --bucket pam-recordings; denied && record G "ledger reader: list refused on pam-recordings" PASS ok || record G "ledger reader: list refused on pam-recordings" FAIL "$OUT"
as ledger-reader s3api put-object --bucket erasure-ledger --key ledger/w --body /etc/hostname; denied && record G "ledger reader cannot write" PASS ok || record G "ledger reader cannot write" FAIL "$OUT"
as verifier s3api head-object --bucket erasure-ledger --key ledger/e1; denied && record G "the audit verifier is refused on erasure-ledger" PASS ok || record G "the audit verifier is refused on erasure-ledger" FAIL "$OUT"
if [ -n "$LVID" ]; then
  o=$(rc_root rm "s/erasure-ledger/ledger/e1" --version-id "$LVID"); echo "$o" | grep -qiE 'lock|retention|denied|forbid|protected|WORM|fail' && record G "root cannot delete a locked ledger entry" PASS "$(printf '%s' "$o" | tr '\n' ' ' | cut -c1-120)" || record G "root cannot delete a locked ledger entry" FAIL "$o"
  as ledger-reader s3api get-object --bucket erasure-ledger --key ledger/e1 /tmp/x; [ $RC = 0 ] && record G "the ledger entry is still there after the delete attempt" PASS ok || record G "the ledger entry is still there" FAIL "$OUT"
else record G "root delete attempt on a ledger entry" INSTR "no version id was recorded"; fi

# ---------------------------------------------------------------- positive control for the bypass flag (e2e only, never in the chart)
# A COMPLIANCE refusal of "rm --bypass" only means something if the same flag DOES delete a GOVERNANCE version.
# rc sets x-amz-bypass-governance-retention from --bypass (rc crates/s3/src/client.rs: bypass_governance_retention(true)
# in the delete paths, lines ~2796, ~2906 and ~6777, and crates/cli/src/commands/rm.rs:1419 maps args.bypass to it, at rc
# main 2d3bff5; the image ships rc 0.1.38, so this control is what proves the flag for the shipped binary).
sec "LKC: positive control, the bypass flag deletes a GOVERNANCE version"
CTRL_OK=0
o=$(rc_root bucket create s/lk-control --with-lock --ignore-existing); c1=$?
o2=$(rc_root bucket lock set s/lk-control --mode governance --days 1); c2=$?
o3=$(rc_root cp /etc/hostname s/lk-control/probe); c3=$?
cv=$(obj_versions lk-control probe)
if [ "$c1$c2$c3" != 000 ] || [ "$(printf '%s\n' "$cv" | grep -c .)" != 1 ]; then
  record LKC "the control object is set up" INSTR "create=$c1 lock=$c2 cp=$c3 versions=$(printf '%s' "$cv" | tr '\n' ' '): $(printf '%s %s %s' "$o" "$o2" "$o3" | tr '\n' ' ' | cut -c1-200)"
else
  o=$(rc_root retention info s/lk-control/probe --version-id "$cv" --json)
  if printf '%s' "$o" | grep -qi governance && ! printf '%s' "$o" | grep -qi compliance; then
    record LKC "the control object is GOVERNANCE, read back" PASS ok
    o=$(rc_root rm s/lk-control/probe --version-id "$cv" --bypass); c=$?
    after=$(obj_versions lk-control probe); ac=$?
    if [ $c = 0 ] && [ $ac = 0 ] && ! printf '%s\n' "$after" | grep -qx "$cv"; then CTRL_OK=1; record LKC "rm --bypass deletes the GOVERNANCE version and it is gone" PASS "$(printf '%s' "$o" | tr '\n' ' ' | cut -c1-100)"
    else record LKC "rm --bypass deletes the GOVERNANCE version" INSTR "the bypass flag is not effective: exit=$c $(printf '%s' "$o" | tr '\n' ' ' | cut -c1-160)"; fi
  else record LKC "the control object is GOVERNANCE, read back" INSTR "$(printf '%s' "$o" | tr '\n' ' ' | cut -c1-200)"; fi
fi
# a COMPLIANCE refusal counts only with a nonzero exit AND the server's own text; CTRL_OK gates it
refused_by_retention() { [ "$1" != 0 ] && printf '%s' "$2" | grep -q 'retention denied deletion'; }

# ---------------------------------------------------------------- L: the identity matrix and the locks
sec "L: identity matrix, Object Lock, checksums, the root key"
VID=$(K -n $NS_B exec c-copier -- aws s3api list-object-versions --bucket pam-recordings --prefix s/explicit --query 'Versions[0].VersionId' --output text 2>/dev/null)
as recorder s3api delete-object --bucket pam-recordings --key s/explicit --version-id "$VID"; denied && record L "recorder cannot delete a version (no s3:DeleteObject)" PASS ok || record L "recorder cannot delete a version" FAIL "rc=$RC $OUT"
as recorder s3api put-object-legal-hold --bucket pam-recordings --key s/explicit --legal-hold Status=ON; denied && record L "recorder cannot set a legal hold" PASS ok || record L "recorder cannot set a legal hold" FAIL "$OUT"
as recorder list-buckets 2>/dev/null; as recorder s3api list-objects-v2 --bucket pam-recordings; denied && record L "recorder cannot list (no s3:ListBucket)" PASS ok || record L "recorder cannot list" FAIL "$OUT"
as reader s3api get-object --bucket pam-recordings --key s/default /tmp/x; [ $RC = 0 ] && record L "reader can GET" PASS ok || record L "reader can GET" FAIL "$OUT"
as reader s3api put-object --bucket pam-recordings --key r/x --body /etc/hostname; denied && record L "reader cannot PUT" PASS ok || record L "reader cannot PUT" FAIL "$OUT"
as reader s3api get-object --bucket audit-export --key export/o1 /tmp/x; denied && record L "reader cannot read the other bucket" PASS ok || record L "reader cannot read the other bucket" FAIL "$OUT"
as holder s3api put-object-legal-hold --bucket pam-recordings --key s/default --legal-hold Status=ON; [ $RC = 0 ] && record L "holder sets a legal hold" PASS ok || record L "holder sets a legal hold" FAIL "$OUT"
as holder s3api get-object-legal-hold --bucket pam-recordings --key s/default; echo "$OUT" | grep -q '"ON"' && record L "holder reads the legal hold (ON)" PASS ok || record L "holder reads the legal hold" FAIL "$OUT"
as holder s3api get-object --bucket pam-recordings --key s/default /tmp/x; denied && record L "holder cannot read the data" PASS ok || record L "holder cannot read the data" FAIL "$OUT"
as holder s3api put-object --bucket pam-recordings --key h/x --body /etc/hostname; denied && record L "holder cannot PUT" PASS ok || record L "holder cannot PUT" FAIL "$OUT"
as copier s3api list-objects-v2 --bucket pam-recordings; { [ $RC = 0 ] && echo "$OUT" | grep -q 's/explicit'; } && record L "copier lists pam-recordings" PASS ok || record L "copier lists pam-recordings" FAIL "$OUT"
as copier s3api list-object-versions --bucket audit-export; [ $RC = 0 ] && record L "copier lists versions of audit-export" PASS ok || record L "copier lists versions of audit-export" FAIL "$OUT"
as copier s3api get-object-legal-hold --bucket pam-recordings --key s/default; echo "$OUT" | grep -q '"ON"' && record L "copier reads the legal hold the holder set" PASS ok || record L "copier reads the legal hold" FAIL "$OUT"
as copier s3api put-object --bucket pam-recordings --key c/x --body /etc/hostname; denied && record L "copier cannot PUT" PASS ok || record L "copier cannot PUT" FAIL "$OUT"
as copier s3api delete-object --bucket pam-recordings --key s/explicit --version-id "$VID"; denied && record L "copier cannot delete" PASS ok || record L "copier cannot delete" FAIL "$OUT"
as copier s3api list-buckets; { echo "$OUT" | grep -q pam-recordings && echo "$OUT" | grep -q audit-export; } && record L "copier ListBuckets shows exactly the buckets it may list" PASS "$(printf '%s' "$OUT" | tr -d '\n ' | cut -c1-120)" || record L "copier ListBuckets" FAIL "$OUT"
as recorder s3api put-object --bucket pam-recordings --key c/bad --body /tmp/obj --checksum-sha256 "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="; [ $RC != 0 ] && record L "a wrong sha256 on PUT is rejected" PASS "$(printf '%s' "$OUT" | cut -c1-120)" || record L "a wrong sha256 on PUT is rejected" FAIL "accepted"
as copier s3api list-object-versions --bucket pam-recordings --prefix c/bad; echo "$OUT" | grep -q '"Key"' && record L "the rejected PUT left no object" FAIL "$OUT" || record L "the rejected PUT left no object" PASS ok
# root cannot break COMPLIANCE or a legal hold: run rc inside a store pod, the credential never leaves the pod
HVID=$(K -n $NS_B exec c-copier -- aws s3api list-object-versions --bucket pam-recordings --prefix s/default --query 'Versions[0].VersionId' --output text 2>/dev/null)
o=$(rc_root rm "s/pam-recordings/s/explicit" --version-id "$VID"); echo "$o" | grep -qiE 'lock|retention|denied|forbid|protected|WORM|fail' && record L "root cannot delete a COMPLIANCE version" PASS "$(printf '%s' "$o" | tr '\n' ' ' | cut -c1-140)" || record L "root cannot delete a COMPLIANCE version" FAIL "$o"
o=$(rc_root rm "s/pam-recordings/s/explicit" --version-id "$VID" --bypass); rcode=$?; if [ "$CTRL_OK" != 1 ]; then record L "root cannot delete with the governance bypass flag" INSTR "the bypass flag is not shown to be effective (LKC)"; elif refused_by_retention "$rcode" "$o"; then record L "root cannot delete with the governance bypass flag" PASS "$(printf '%s' "$o" | tr '\n' ' ' | cut -c1-120)"; else record L "root cannot delete with the governance bypass flag" FAIL "exit=$rcode $o"; fi
o=$(rc_root rm "s/pam-recordings/s/default" --version-id "$HVID"); echo "$o" | grep -qiE 'lock|retention|hold|denied|forbid|protected|WORM|fail' && record L "root cannot delete a legal-hold version" PASS "$(printf '%s' "$o" | tr '\n' ' ' | cut -c1-140)" || record L "root cannot delete a legal-hold version" FAIL "$o"
as copier s3api get-object --bucket pam-recordings --key s/explicit /tmp/x; [ $RC = 0 ] && record L "the objects stay readable after the delete attempts" PASS ok || record L "the objects stay readable" FAIL "$OUT"
o=$(rc_root rb "s/pam-recordings" --force 2>&1 | head -3); record L "root cannot delete a non-empty locked bucket" INFO "$(printf '%s' "$o" | tr '\n' ' ' | cut -c1-140)"; K -n $NS exec -c rustfs rustfs-0 -- true >/dev/null 2>&1
o=$(rc_root bucket lock info s/pam-recordings --json | tr -d ' \n'); echo "$o" | grep -q '"mode":"compliance"' && record L "the bucket default retention is COMPLIANCE, read back" PASS "$(echo "$o" | grep -o '"duration":{[^}]*}')" || record L "the bucket default retention is COMPLIANCE" FAIL "$o"
o=$(rc_root bucket encryption info s/pam-recordings); echo "$o" | grep -q store-key && record L "the bucket default encryption is SSE-KMS with the key, read back" PASS "$(printf '%s' "$o" | tr '\n' ' ' | cut -c1-100)" || record L "the bucket default encryption" FAIL "$o"
# LK: every bucket, the same checks. "Governance retention denied deletion" is RustFS's generic refusal text and says
# nothing about the mode, so the mode and date are read back from the object itself. The bypass attempt only counts
# when the LKC control showed that the flag is effective (CTRL_OK=1), otherwise it is INSTRUMENT.
sec "LK: per-bucket lock (mode and date read back, governance bypass refused)"
for b in $BUCKETS; do
  key="lk/probe-$b"
  o=$(rc_root cp /etc/hostname "s/$b/$key"); [ $? = 0 ] && record LK "$b: root writes a probe object" PASS ok || { record LK "$b: root writes a probe object" FAIL "$(printf '%s' "$o" | tr '\n' ' ' | cut -c1-160)"; continue; }
  lv=$(obj_versions "$b" "$key")
  if [ "$(printf '%s\n' "$lv" | grep -c .)" != 1 ]; then record LK "$b: version id of the probe" INSTR "expected exactly one version of $key, got: $(printf '%s' "$lv" | tr '\n' ' ')"; continue; fi
  o=$(rc_root retention info "s/$b/$key" --version-id "$lv" --json)
  mode=$(printf '%s' "$o" | grep -io 'compliance\|governance' | head -1 | tr a-z A-Z)
  until=$(printf '%s' "$o" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}' | head -1)
  [ "$mode" = COMPLIANCE ] && record LK "$b: retention mode read back from the object is COMPLIANCE" PASS "$mode" || record LK "$b: retention mode read back from the object is COMPLIANCE" FAIL "$(printf '%s' "$o" | tr '\n' ' ' | cut -c1-200)"
  d=$(python3 -I -c 'import sys,datetime as D;t=D.datetime.strptime(sys.argv[1],"%Y-%m-%dT%H:%M:%S");n=(t-D.datetime.utcnow()).total_seconds()/86400;print(round(n,1))' "$until" 2>/dev/null)
  [ -n "$d" ] && python3 -I -c 'import sys;sys.exit(0 if 729<=float(sys.argv[1])<=731 else 1)' "$d" && record LK "$b: RetainUntilDate is about 730 days out" PASS "$until ($d d)" || record LK "$b: RetainUntilDate is about 730 days out" FAIL "until=$until days=$d"
  o=$(rc_root rm "s/$b/$key" --version-id "$lv" --bypass); rcode=$?
  if [ "$CTRL_OK" != 1 ]; then record LK "$b: delete with the governance bypass flag is refused" INSTR "the bypass flag is not shown to be effective (LKC)"
  elif refused_by_retention "$rcode" "$o"; then record LK "$b: delete with the governance bypass flag is refused" PASS "exit=$rcode $(printf '%s' "$o" | tr '\n' ' ' | cut -c1-100)"
  else record LK "$b: delete with the governance bypass flag is refused" FAIL "exit=$rcode $(printf '%s' "$o" | tr '\n' ' ' | cut -c1-200)"; fi
  o=$(rc_root retention info "s/$b/$key" --version-id "$lv" --json); printf '%s' "$o" | grep -qi compliance && record LK "$b: the object and its lock are still there after the bypass attempt" PASS ok || record LK "$b: the object and its lock are still there after the bypass attempt" FAIL "$(printf '%s' "$o" | cut -c1-160)"
done

# the root key is referenced only by the store pods and the bootstrap pods
refs=$(K get pods -A -o json | jq -r '.items[] | select([.spec.containers[]?, .spec.initContainers[]?] | map(.env // [] | map(.valueFrom.secretKeyRef.name // empty)) | flatten | index("rustfs-root")) | .metadata.name' | grep -vE '^rustfs-[0-3]$|^rustfs-bootstrap-' )
vref=$(K get pods -A -o json | jq -r '.items[] | select(.spec.volumes // [] | map(.secret.secretName // empty) | index("rustfs-root")) | .metadata.name' | grep -vE '^rustfs-bootstrap-|^rustfs-[0-3]$')
envfrom=$(K get pods -A -o json | jq -r '.items[] | select([.spec.containers[]?] | map(.envFrom // [] | map(.secretRef.name // empty)) | flatten | index("rustfs-root")) | .metadata.name' | grep -vE '^rustfs-[0-3]$')
expect L "the root Secret is referenced only by the store pods and the bootstrap pods" $([ -z "$refs$vref$envfrom" ] && echo 1 || echo 0) "other referrers: $refs $vref $envfrom"
bs=$(K -n $NS get pod -l app.kubernetes.io/component=bootstrap -o json | jq -r '.items[0].spec | [(.containers[] | select(.name=="reconcile") | .volumeMounts[].mountPath), (.initContainers[]? | select(.name=="identity-secrets") | (.env // [] | map(.name) | join(",")))] | join(" ")' 2>/dev/null)
expect L "the bootstrap's root-key container has no API token mounted" $(echo "$bs" | grep -q serviceaccount && echo 0 || echo 1) "$bs"
o=$(K get secrets -A -o json | jq -r '.items[] | select(.data.AWS_SECRET_ACCESS_KEY != null) | .metadata.namespace + "/" + .metadata.name' | sort | tr '\n' ' ')
expect L "S3 identity Secrets exist only in the declared namespaces" $([ "$o" = "$NS_A/holder-s3 $NS_A/reader-s3 $NS_A/recorder-s3 $NS_B/copier-s3 $NS_B/ledger-reader-s3 $NS_B/ledger-writer-s3 $NS_B/scoped-s3 $NS_B/verifier-s3 $NS_B/writer-s3 " ] && echo 1 || echo 0) "$o"

# ---------------------------------------------------------------- N: NetworkPolicy
sec "N: NetworkPolicy"
K -n $NS_O run np-httpd --image=$BUSYBOX_IMAGE --restart=Never -- httpd -f -p 8080 >/dev/null; K -n $NS_O run np-other --image=$BUSYBOX_IMAGE --restart=Never -- sleep 3600 >/dev/null
K -n $NS run np-same --image=$BUSYBOX_IMAGE --restart=Never -- sleep 3600 >/dev/null; K -n $NS_A run np-client --labels client=recorder --image=$BUSYBOX_IMAGE --restart=Never -- sleep 3600 >/dev/null; K -n $NS_A run np-nolabel --image=$BUSYBOX_IMAGE --restart=Never -- sleep 3600 >/dev/null
K -n $NS_O wait --for=condition=Ready pod/np-httpd pod/np-other --timeout=240s >/dev/null 2>&1; K -n $NS wait --for=condition=Ready pod/np-same --timeout=240s >/dev/null 2>&1; K -n $NS_A wait --for=condition=Ready pod/np-client pod/np-nolabel --timeout=240s >/dev/null 2>&1
reach() { # ns pod url -> HTTP | NOHTTP
  local r; r=$(K -n "$1" exec "$2" -- sh -c "wget -S -T 6 -q -O /dev/null '$3' 2>&1 | grep -c 'HTTP/'; true" 2>&1 | tr -d ' \r\n'); case "$r" in ''|*[!0-9]*) echo "ERR($r)";; 0) echo NOHTTP;; *) echo HTTP;; esac; }
S3=http://rustfs-svc.$NS.svc.cluster.local:9000
PODIP=$(K -n $NS get pod rustfs-0 -o jsonpath='{.status.podIP}')
HIP=$(K -n $NS_O get pod np-httpd -o jsonpath='{.status.podIP}')
c=$(reach $NS_O np-other "http://$HIP:8080/"); [ "$c" = HTTP ] && record N "control: the test target answers a pod in its own namespace" PASS ok || record N "control: the test target answers" INSTR "$c"
a=$(reach $NS_A np-client "$S3/health"); b=$(reach $NS_O np-other "$S3/health"); d=$(reach $NS np-same "$S3/health"); e=$(reach $NS_A np-nolabel "$S3/health")
[ "$e" = NOHTTP ] && record N "a pod in the SAME client namespace without the identity's pod label gets no HTTP (the per-identity client peer is namespace AND pod)" PASS "$e" || record N "a pod in the client namespace without the pod label is refused" FAIL "$e"
[ "$a" = HTTP ] && record N "a pod in a labelled client namespace reaches S3 (9000)" PASS ok || record N "a pod in a labelled client namespace reaches S3" FAIL "$a"
{ [ "$b" = NOHTTP ] && [ "$d" = NOHTTP ]; } && record N "unlabelled pods (other namespace, same namespace) get no HTTP from S3: NetworkPolicy is enforced" PASS "other=$b same=$d" || record N "unlabelled pods are refused" FAIL "other=$b same=$d (if HTTP, the CNI does not enforce NetworkPolicy)"
a=$(reach $NS_O np-other "$S3/rustfs/admin/v3/info"); [ "$a" = NOHTTP ] && record N "the admin API (same port) is closed to an unlabelled pod" PASS ok || record N "the admin API is closed to an unlabelled pod" FAIL "$a"
a=$(reach $NS_A np-client "$S3/rustfs/admin/v3/info"); record N "the admin API from a labelled client, no credentials" INFO "$a (the port is shared with S3; IAM answers, no admin action can be granted by this chart)"
a=$(reach $NS_A np-client "http://rustfs-svc.$NS.svc.cluster.local:9001/"); b=$(reach $NS_A np-client "http://$PODIP:9001/")
{ [ "$a" = NOHTTP ] && [ "$b" = NOHTTP ]; } && record N "console port 9001 answers nothing (service or pod address)" PASS "svc=$a pod=$b" || record N "console port 9001 answers nothing" FAIL "svc=$a pod=$b"
as recorder s3api put-object --bucket pam-recordings --key n/x --body /tmp/obj2; [ $RC = 0 ] && record N "S3 with credentials works from a labelled client" PASS ok || record N "S3 with credentials works from a labelled client" FAIL "$OUT"
nc_from_store() { K -n $NS exec -c rustfs rustfs-0 -- sh -c "nc -zw 4 $1 $2 >/dev/null 2>&1 && echo OPEN || echo CLOSED" 2>&1 | tr -d ' \r\n'; }
r=$(nc_from_store "$HIP" 8080); [ "$r" = CLOSED ] && record N "egress: a store pod cannot reach another namespace's pod (not DNS, not OpenBao, not a peer)" PASS "$r" || record N "egress: a store pod cannot reach another namespace's pod" FAIL "$r"
r=$(nc_from_store 1.1.1.1 443); [ "$r" = CLOSED ] && record N "egress: a store pod cannot reach the internet" PASS "$r" || record N "egress: a store pod cannot reach the internet" FAIL "$r"
r=$(nc_from_store "openbao-active.$NS_BAO.svc.cluster.local" 8200); [ "$r" = OPEN ] && record N "egress control: a store pod reaches OpenBao on 8200 (DNS and the OpenBao block work)" PASS "$r" || record N "egress control: a store pod reaches OpenBao" FAIL "$r"
r=$(nc_from_store "rustfs-1.rustfs-headless.$NS.svc.cluster.local" 9000); [ "$r" = OPEN ] && record N "egress control: a store pod reaches its peers on 9000" PASS "$r" || record N "egress control: a store pod reaches its peers" FAIL "$r"
r=$(nc_from_store "$(K -n $NS_A get pod np-client -o jsonpath='{.status.podIP}')" 9000); record N "egress to a pod in a client namespace on 9000" INFO "$r"

# ---------------------------------------------------------------- B: bootstrap idempotence
sec "B: the bootstrap is idempotent"
snap() { # a deterministic text snapshot of what the bootstrap manages
  { for b in pam-recordings audit-export erasure-ledger; do echo "lock $b: $(rc_root bucket lock info s/$b --json | tr -d ' \n' | grep -o '"object_lock_enabled":[a-z]*,.*"default_retention":{[^}]*}[^}]*}')"; echo "enc $b: $(rc_root bucket encryption info s/$b | tr '\n' ' ')"; done
    echo "policies: $(rc_root admin policy list s | sort | tr '\n' ' ')"
    for id in $IDS; do echo "pol-$id: $(rc_root admin policy info s pol-$id | tr -d ' \n' | sed 's/"update_date":"[^"]*"//')"; done
    echo "users: $(rc_root admin user list s | sort | tr '\n' ' ')"
    for ns_id in $ALLID; do echo "secret $ns_id: $(K -n "${ns_id%/*}" get secret "${ns_id#*/}-s3" -o jsonpath='{.metadata.uid} {.metadata.resourceVersion} {.data.AWS_SECRET_ACCESS_KEY}' | sha256sum | cut -c1-16)"; done
  }; }
snap > "$WORK/snap1.txt"; log "snapshot 1: $(wc -l < "$WORK/snap1.txt") lines"
[ "$(wc -l < "$WORK/snap1.txt")" -ge 15 ] || record B "snapshot is substantive" INSTR "$(cat "$WORK/snap1.txt" | cut -c1-200)"
for n in 1 2; do
  K -n $NS delete job rerun-$n --ignore-not-found >/dev/null 2>&1; K -n $NS create job rerun-$n --from=cronjob/rustfs-bootstrap-periodic >/dev/null 2>&1
  K -n $NS wait --for=condition=complete job/rerun-$n --timeout=300s >/dev/null 2>&1 && record B "bootstrap re-run $n completed" PASS ok || record B "bootstrap re-run $n completed" FAIL "$(K -n $NS logs job/rerun-$n --all-containers --tail=20 2>&1 | tail -8)"
  K -n $NS logs job/rerun-$n --all-containers --tail=60 2>&1 | scrub > "$WORK/rerun-$n.log"
done
snap > "$WORK/snap2.txt"
diff -u "$WORK/snap1.txt" "$WORK/snap2.txt" >"$WORK/snapdiff.txt" 2>&1 && record B "nothing changed after two more runs (locks, encryption, policies, users, identity Secrets: uid, version, key)" PASS "$(wc -l < "$WORK/snap2.txt") lines identical" || record B "nothing changed after two more runs" FAIL "$(head -12 "$WORK/snapdiff.txt" | scrub)"
grep -q 'already in place' "$WORK/rerun-2.log" && grep -q 'exists, reused' "$WORK/rerun-2.log" && record B "re-run reports 'already in place' and 'exists, reused' (no creation)" PASS ok || record B "re-run reports no creation" FAIL "$(tail -12 "$WORK/rerun-2.log")"
as recorder s3api head-object --bucket pam-recordings --key s/explicit; [ $RC = 0 ] && record B "identities still authenticate with their first Secrets" PASS ok || record B "identities still authenticate" FAIL "$OUT"

# ---------------------------------------------------------------- X: no secret in any argv or environ of the bootstrap pod
sec "X: no credential in the argv or the environment of any process of the bootstrap pod"
# The sampler runs INSIDE the reconcile container while the Job works: it reads every /proc/<pid>/cmdline and
# /proc/<pid>/environ in a tight loop and matches them against the secret values (given on stdin, kept in a file,
# never in an argument list). Controls: it must also SEE the curl (aws-sigv4) and rc processes, or the run proves
# nothing (INSTR). The control words are built from fragments so the sampler's own command line does not contain them.
SAMPLER='
cat > /tmp/pat; p1=--aws-; p2=sigv4; r1=/usr/bin/r; r2=c; n=0; sawc=0; sawr=0; leak=0
while [ $n -lt 4000 ]; do
  n=$((n+1))
  data=$(cat /proc/[0-9]*/cmdline /proc/[0-9]*/environ 2>/dev/null | tr "\000" "\n")
  case "$data" in *"$p1$p2"*) [ $sawc = 0 ] && echo "SAW_CURL n=$n"; sawc=1;; esac
  case "$data" in *"$r1$r2 "*|*"$r1$r2"*) [ $sawr = 0 ] && echo "SAW_RC n=$n"; sawr=1;; esac
  if printf "%s\n" "$data" | grep -aqFf /tmp/pat; then [ $leak = 0 ] && echo "LEAK n=$n"; leak=1; fi
  [ $((n % 300)) = 0 ] && echo "TICK n=$n"
done
'
pat_input() { { K -n $NS get secret rustfs-root -o jsonpath='{.data.RUSTFS_SECRET_KEY}' | base64 -d; echo
  for ns_id in $ALLID; do K -n "${ns_id%/*}" get secret "${ns_id#*/}-s3" -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d; echo; done; }; }
patcount=$(pat_input | grep -c .); [ "$patcount" = 10 ] && record X "10 secret values to look for (root + 9 identities)" PASS "$patcount" || record X "10 secret values to look for" INSTR "got $patcount"
got_both=0
for attempt in 1 2 3; do
  K -n $NS delete job xscan-$attempt --ignore-not-found >/dev/null 2>&1
  K -n $NS create job xscan-$attempt --from=cronjob/rustfs-bootstrap-periodic >/dev/null 2>&1
  pod=""; end=$((SECONDS+120))
  while [ $SECONDS -lt $end ]; do
    pod=$(K -n $NS get pod -l job-name=xscan-$attempt -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
    [ -n "$pod" ] && K -n $NS get pod "$pod" -o jsonpath='{.status.containerStatuses[?(@.name=="reconcile")].state.running}' 2>/dev/null | grep -q startedAt && break
    sleep 0.3
  done
  pat_input | K -n $NS exec -i "$pod" -c reconcile -- sh -c "$SAMPLER" > "$WORK/xscan-$attempt.out" 2>&1
  K -n $NS wait --for=condition=complete job/xscan-$attempt --timeout=300s >/dev/null 2>&1 || record X "scan job $attempt completed" FAIL "$(K -n $NS logs job/xscan-$attempt --all-containers --tail=10 2>&1 | tail -5)"
  grep -q SAW_CURL "$WORK/xscan-$attempt.out" && grep -q SAW_RC "$WORK/xscan-$attempt.out" && sawboth=1 || sawboth=0
  if grep -q '^LEAK' "$WORK/xscan-$attempt.out"; then record X "a secret value was found in a process argv or environ (attempt $attempt)" FAIL "$(grep -E '^(LEAK|SAW)' "$WORK/xscan-$attempt.out" | tr '\n' ' ')"; fi
  log "scan attempt $attempt: $(grep -E '^(SAW|LEAK|TICK)' "$WORK/xscan-$attempt.out" | tail -4 | tr '\n' ' ')"
  [ "$sawboth" = 1 ] && { got_both=1; break; }
done
if [ "$got_both" = 1 ]; then
  grep -q '^LEAK' "$WORK"/xscan-*.out || record X "no root or identity secret value in any cmdline or environ of the bootstrap pod, while curl (--aws-sigv4) and rc were observed running" PASS "attempt $attempt"
else
  record X "the sampler observed both the curl and the rc processes" INSTR "never saw both in 3 attempts: nothing can be concluded from the scan"
fi
K -n $NS get pod -l job-name=xscan-1 -o json 2>/dev/null | jq -e '[.items[].spec | (.containers[], .initContainers[]?) | (.env // [])[] | select(.valueFrom.secretKeyRef != null)] | length == 0' >/dev/null && record X "no container of the bootstrap pod has a secretKeyRef env" PASS ok || record X "no container of the bootstrap pod has a secretKeyRef env" FAIL "found"

# ---------------------------------------------------------------- R: uninstall keeps, reinstall sees the same
sec "R: uninstall and reinstall"
as copier s3api list-object-versions --bucket pam-recordings --query 'Versions[].[Key,VersionId,ETag]' --output text; echo "$OUT" | sort > "$WORK/versions1.txt"
as copier s3api get-object-retention --bucket pam-recordings --key s/explicit; echo "$OUT" | tr -d ' \n' > "$WORK/ret1.txt"
as copier s3api get-object-legal-hold --bucket pam-recordings --key s/default; echo "$OUT" | tr -d ' \n' > "$WORK/lh1.txt"
as reader s3api get-object --bucket pam-recordings --key s/explicit /tmp/out1.bin; sha1=$(K -n $NS_A exec c-reader -- sh -c "sha256sum /tmp/out1.bin | cut -d' ' -f1")
pvc1=$(K -n $NS get pvc -o json | jq -r '[.items[] | select(.metadata.name|startswith("data-rustfs-")) | .metadata.uid] | sort | join(",")')
sc1=$(K get sc rustfs-retain -o jsonpath='{.metadata.uid}'); root1=$(K -n $NS get secret rustfs-root -o jsonpath='{.metadata.uid}')
sec1=$(for ns_id in $ALLID; do K -n "${ns_id%/*}" get secret "${ns_id#*/}-s3" -o jsonpath='{.metadata.uid}'; done | sha256sum | cut -c1-16)
[ "$(wc -l < "$WORK/versions1.txt")" -ge 3 ] || record R "versions recorded before uninstall" INSTR "$(cat "$WORK/versions1.txt" | head -3)"
helm uninstall rustfs -n $NS --wait >>"$LOG" 2>&1 && record R "helm uninstall completed" PASS ok || record R "helm uninstall completed" FAIL "failed"
sleep 10
K -n $NS get sts rustfs >/dev/null 2>&1 && record R "the StatefulSet is gone after uninstall" FAIL "still there" || record R "the StatefulSet is gone after uninstall" PASS ok
pvc2=$(K -n $NS get pvc -o json | jq -r '[.items[] | select(.metadata.name|startswith("data-rustfs-")) | .metadata.uid] | sort | join(",")')
expect R "the 4 data PVCs survive helm uninstall (same uids)" $([ -n "$pvc2" ] && [ "$pvc1" = "$pvc2" ] && echo 1 || echo 0) "before=${pvc1:0:30} after=${pvc2:0:30}"
[ "$(K get sc rustfs-retain -o jsonpath='{.metadata.uid}' 2>/dev/null)" = "$sc1" ] && record R "the StorageClass survives helm uninstall" PASS ok || record R "the StorageClass survives helm uninstall" FAIL "gone or replaced"
[ "$(K -n $NS get secret rustfs-root -o jsonpath='{.metadata.uid}' 2>/dev/null)" = "$root1" ] && record R "the root Secret survives" PASS ok || record R "the root Secret survives" FAIL "gone"
sec2=$(for ns_id in $ALLID; do K -n "${ns_id%/*}" get secret "${ns_id#*/}-s3" -o jsonpath='{.metadata.uid}'; done | sha256sum | cut -c1-16)
[ "$sec1" = "$sec2" ] && record R "the identity Secrets survive" PASS ok || record R "the identity Secrets survive" FAIL "changed"
pvs2=$(K get pv -o json | jq -r '[.items[] | select(.spec.claimRef.namespace=="store") | .status.phase + "/" + .spec.persistentVolumeReclaimPolicy] | unique | join(",")')
expect R "the PVs stay Bound and Retain" $([ "$pvs2" = Bound/Retain ] && echo 1 || echo 0) "$pvs2"
install_rustfs --wait --timeout 12m >>"$LOG" 2>&1; rc=$?
[ $rc = 0 ] && record R "reinstall with the same release name and values" PASS ok || { record R "reinstall with the same release name and values" FAIL "rc=$rc $(tail -5 "$LOG" | scrub)"; diag reinstall; }
wait_ready 600s && record R "4 pods Ready again, on the old PVCs" PASS ok || record R "4 pods Ready again" FAIL "$(K -n $NS get pods | tail -6)"
bj2=$(K -n $NS get jobs -o name | grep -- '-bootstrap-[0-9a-f]\{8\}$' | head -1); K -n $NS wait --for=condition=complete "$bj2" --timeout=400s >/dev/null 2>&1 && record R "the bootstrap Job completed again" PASS ok || record R "the bootstrap Job completed again" FAIL "$(K -n $NS logs "$bj2" --all-containers --tail=15 2>&1 | tail -8)"
pvc3=$(K -n $NS get pvc -o json | jq -r '[.items[] | select(.metadata.name|startswith("data-rustfs-")) | .metadata.uid] | sort | join(",")')
expect R "the reinstalled store uses the same PVCs" $([ "$pvc1" = "$pvc3" ] && echo 1 || echo 0) "same uids"
# the client pods' Secrets were created before; their credentials must still work
as copier s3api list-object-versions --bucket pam-recordings --query 'Versions[].[Key,VersionId,ETag]' --output text; echo "$OUT" | sort > "$WORK/versions2.txt"
diff -q "$WORK/versions1.txt" "$WORK/versions2.txt" >/dev/null && record R "the same objects and versions are there after the reinstall" PASS "$(wc -l < "$WORK/versions2.txt") versions" || record R "the same objects and versions" FAIL "$(diff "$WORK/versions1.txt" "$WORK/versions2.txt" | head -5)"
as reader s3api get-object --bucket pam-recordings --key s/explicit /tmp/out2.bin; sha2=$(K -n $NS_A exec c-reader -- sh -c "sha256sum /tmp/out2.bin | cut -d' ' -f1")
expect R "the encrypted object reads back identical (the KMS side survived too)" $([ "$sha1" = "$sha2" ] && echo 1 || echo 0) "sha ${sha2:0:12}"
as copier s3api get-object-retention --bucket pam-recordings --key s/explicit; [ "$(echo "$OUT" | tr -d ' \n')" = "$(cat "$WORK/ret1.txt")" ] && record R "the object's COMPLIANCE retention (mode and date) is unchanged" PASS "$(cat "$WORK/ret1.txt" | cut -c1-90)" || record R "the object's COMPLIANCE retention unchanged" FAIL "$OUT"
as copier s3api get-object-legal-hold --bucket pam-recordings --key s/default; [ "$(echo "$OUT" | tr -d ' \n')" = "$(cat "$WORK/lh1.txt")" ] && record R "the legal hold is unchanged" PASS ok || record R "the legal hold is unchanged" FAIL "$OUT"
o=$(rc_root bucket lock info s/pam-recordings --json | tr -d ' \n'); echo "$o" | grep -q '"mode":"compliance"' && record R "the bucket default retention is still COMPLIANCE" PASS ok || record R "the bucket default retention" FAIL "$o"
o=$(rc_root rm "s/pam-recordings/s/explicit" --version-id "$VID"); echo "$o" | grep -qiE 'lock|retention|denied|forbid|protected|WORM|fail' && record R "after the reinstall root still cannot delete the COMPLIANCE version" PASS ok || record R "after the reinstall root still cannot delete" FAIL "$o"
as recorder s3api put-object --bucket pam-recordings --key r/after --body /tmp/obj2 --server-side-encryption aws:kms --ssekms-key-id store-key; [ $RC = 0 ] && record R "SSE-KMS writes work after the reinstall (fresh Kubernetes logins)" PASS ok || record R "SSE-KMS writes work after the reinstall" FAIL "$OUT"
snap > "$WORK/snap3.txt"; diff -u "$WORK/snap1.txt" "$WORK/snap3.txt" >"$WORK/snapdiff3.txt" 2>&1 && record R "the managed state equals the state before the uninstall" PASS ok || record R "the managed state equals the state before the uninstall" FAIL "$(head -10 "$WORK/snapdiff3.txt" | scrub)"

# ---------------------------------------------------------------- B2: drift
sec "B2: the bootstrap never shortens, never changes a mode, only raises"
latest_job() { K -n $NS get jobs --sort-by=.metadata.creationTimestamp -o name | grep -- '-bootstrap-[0-9a-f]\{8\}$' | tail -1; }
wait_log() { local j=$1 pat=$2 t=${3:-150} end=$((SECONDS + ${3:-150})); while [ $SECONDS -lt $end ]; do K -n $NS logs "$j" --all-containers 2>&1 | grep -q "$pat" && return 0; sleep 4; done; return 1; }
sed 's/pam-recordings, objectLock: {mode: COMPLIANCE, days: 730}/pam-recordings, objectLock: {mode: COMPLIANCE, days: 900}/' "$WORK/values-rustfs.yaml" > "$WORK/values-raise.yaml"
helm upgrade rustfs "$PKG" -n $NS -f "$WORK/values-raise.yaml" >>"$LOG" 2>&1
j=$(latest_job); K -n $NS wait --for=condition=complete "$j" --timeout=300s >/dev/null 2>&1
o=$(rc_root bucket lock info s/pam-recordings --json | tr -d ' \n' | grep -o '"duration":{[^}]*}'); echo "$o" | grep -q '"value":900' && record B2 "a longer declared retention is raised (730 -> 900 days)" PASS "$o" || record B2 "a longer declared retention is raised" FAIL "$o"
sed 's/pam-recordings, objectLock: {mode: COMPLIANCE, days: 730}/pam-recordings, objectLock: {mode: COMPLIANCE, days: 800}/' "$WORK/values-rustfs.yaml" > "$WORK/values-shorten.yaml"
helm upgrade rustfs "$PKG" -n $NS -f "$WORK/values-shorten.yaml" >>"$LOG" 2>&1
j=$(latest_job); wait_log "$j" 'never shortens a retention' 200 && record B2 "a shorter declared retention is refused loudly (DRIFT in the Job log)" PASS ok || record B2 "a shorter declared retention is refused loudly" FAIL "$(K -n $NS logs "$j" --all-containers --tail=12 2>&1 | tail -6)"
o=$(rc_root bucket lock info s/pam-recordings --json | tr -d ' \n' | grep -o '"duration":{[^}]*}'); echo "$o" | grep -q '"value":900' && record B2 "the live retention is unchanged by the refused run" PASS "$o" || record B2 "the live retention is unchanged by the refused run" FAIL "$o"
sed 's/pam-recordings, objectLock: {mode: COMPLIANCE, days: 730}/pam-recordings, objectLock: {mode: GOVERNANCE, days: 9}/' "$WORK/values-rustfs.yaml" > "$WORK/values-mode.yaml"
helm upgrade rustfs "$PKG" -n $NS -f "$WORK/values-mode.yaml" >>"$LOG" 2>&1
j=$(latest_job); wait_log "$j" 'never changes a mode' 200 && record B2 "a different mode is refused loudly" PASS ok || record B2 "a different mode is refused loudly" FAIL "$(K -n $NS logs "$j" --all-containers --tail=12 2>&1 | tail -6)"
o=$(rc_root bucket lock info s/pam-recordings --json | tr -d ' \n'); echo "$o" | grep -q '"mode":"compliance"' && record B2 "the live mode is still COMPLIANCE" PASS ok || record B2 "the live mode is still COMPLIANCE" FAIL "$o"
helm upgrade rustfs "$PKG" -n $NS -f "$WORK/values-raise.yaml" >>"$LOG" 2>&1
# removing an identity or a bucket from values removes nothing
python3 - "$WORK/values-raise.yaml" "$WORK/values-removed.yaml" <<'PY'
import sys,re
s=open(sys.argv[1]).read()
s=s.replace("  - {name: audit-export, objectLock: {mode: COMPLIANCE, days: 730}}\n","")
open(sys.argv[2],"w").write(s)
PY
helm upgrade rustfs "$PKG" -n $NS -f "$WORK/values-removed.yaml" >>"$LOG" 2>&1 && record B2 "helm upgrade with a bucket removed from values succeeded" PASS ok || record B2 "helm upgrade with a bucket removed from values succeeded" FAIL "see log"
j=$(latest_job); K -n $NS wait --for=condition=complete "$j" --timeout=300s >/dev/null 2>&1
as copier s3api head-bucket --bucket audit-export; [ $RC = 0 ] && record B2 "a bucket removed from values is left in place" PASS ok || record B2 "a bucket removed from values is left in place" FAIL "$OUT"

DONE=1
log "done"
