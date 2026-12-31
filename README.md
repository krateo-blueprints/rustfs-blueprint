# rustfs-blueprint

## What is this

Krateo blueprint wrapping the upstream [RustFS](https://github.com/rustfs/rustfs) Helm chart (1.1.0) as a
distributed S3 object store with **Object Lock** and **SSE-KMS through the platform OpenBao**, published to
`oci://ghcr.io/krateo-blueprints/charts/rustfs` on the **operators** channel.

It adds what the upstream chart does not have, with no patched upstream code:

- **A Retain StorageClass** created by this chart (`reclaimPolicy: Retain`, `WaitForFirstConsumer`, fixed in the
  template, kept on uninstall), which the store PVCs use. Uninstalling leaves the disks.
- **The root credential generated in-cluster.** A Job creates the Secret if it is absent. The credential is not a
  value, is not in a render or in the Helm release, and is mounted only into the store pods and the one bootstrap
  container that needs it.
- **Declarative buckets and identities.** A bucket is created with Object Lock and a default retention and SSE-KMS
  default encryption. An identity is an IAM user with one policy and one Secret in the namespace of its consumer.
  Bucket and identity names are values; no template knows any of them.
- **Kubernetes authentication to OpenBao.** The store pods log in with their ServiceAccount, through an OpenBao
  consumer role. No token is distributed.
- **A NetworkPolicy**: S3 only from the clients you list, egress only to the store peers, DNS and OpenBao, as explicit
  address blocks.

**What "admin closed" means here.** The console is disabled. The S3 and the admin API share one port (9000), so a port
rule cannot separate them: the admin API is closed by who may connect (the NetworkPolicy), by IAM (no identity can
be granted an admin action; the schema has no such action) and by the root credential never leaving the cluster
after bootstrap. Nothing here pretends otherwise.

**Missing versus forbidden.** An identity that must tell a missing object from a forbidden one needs an unconditional
`s3:ListBucket`, so give it a dedicated bucket plus that permission instead of a prefix: with a prefix-conditioned
listing RustFS 1.1.0 answers 403 for a missing key (see docs/configuration.md).

**Why the data survives an uninstall.** It comes from Kubernetes semantics plus the StorageClass, not from a Helm
annotation: the distributed PVCs are created by the StatefulSet's volumeClaimTemplates, so Helm never owns them and
`helm uninstall` leaves them (the upstream chart's `helm.sh/resource-policy: keep` only covers its standalone PVC); the
class this chart creates has `reclaimPolicy: Retain`, so the PVs stay when a claim is removed. The e2e proves the PVCs (same
uids), the PVs, the objects and the locks come back identical after an uninstall and a reinstall.

## Install

Not installed by hand. It is pinned as a component of the Krateo installer and rendered as a composition by
core-provider, which generates a `Rustfs` CRD from this chart's `values.schema.json`.

```yaml
- name: rustfs
  version: "0.1.1"
  repo: oci://ghcr.io/krateo-blueprints/charts
```

Prerequisites, all in the cluster: at least four schedulable nodes (the upstream pod anti-affinity is required and
there are four replicas), the platform OpenBao with a consumer for ServiceAccount `rustfs` in the namespace, a Transit
key and the KV2 metadata mount (see [docs/usage.md](docs/usage.md)), and a CNI that enforces NetworkPolicy.

**After a first installation, or after all servers were stopped,** wait until all four servers have been available for 45 seconds and restart them one after
the other: `kubectl -n <namespace> rollout restart statefulset/rustfs`. Otherwise several servers can refuse encrypted requests at the same moment, for a few
seconds once an hour. Clients should retry for about 15 seconds. RustFS has fixed the cause ([#10806](https://github.com/rustfs/rustfs/pull/10806)), but not
released it yet; with that release this step goes away. Details: [docs/evaluation-results.md](docs/evaluation-results.md).

## Configure

The root is **closed**. Keys: `rustfs` (the upstream chart's values, with pinned defaults), `storageClass`, `buckets`,
`identities`, `bootstrap`, `networkPolicy`, `global`. The render refuses a missing OpenBao address, key or role, a
static token, an http address, standalone mode, fewer than four replicas, an enabled console or ingress, and any root
credential in values. See [docs/configuration.md](docs/configuration.md).

## Examples

- [examples/basic](examples/basic/README.md): two buckets, two identities and the NetworkPolicy.
- [examples/backup](examples/backup/README.md): copy a bucket with all its versions and locks to a second store.

## Backup

**No backups are included.** Object Lock and four servers don't help when the cluster, its disks or the key in OpenBao are lost. See
[docs/backup.md](docs/backup.md) for two tested ways to copy a bucket, and what each one loses.

## Docs

- [docs/index.md](docs/index.md), [docs/overview.md](docs/overview.md), [docs/usage.md](docs/usage.md),
  [docs/configuration.md](docs/configuration.md), [docs/backup.md](docs/backup.md), [docs/api.md](docs/api.md), [docs/examples.md](docs/examples.md),
  [docs/release.md](docs/release.md), [docs/log.md](docs/log.md)

## Develop & release

```sh
helm plugin install https://github.com/helm-unittest/helm-unittest --version v1.2.1
hack/test.sh          # lint, render, schema refusals, secret scan, unit tests, vendored-archive check
hack/e2e.sh           # kind end-to-end, 4 workers, installs the PACKAGED chart (needs docker, kind, gpg, jq)
```

The upstream chart is **vendored** (`helm/rustfs/charts/rustfs-1.1.0.tgz` with `Chart.lock`) and pinned by content:
CI fails when the archive is missing or its sha256 differs from the digest the upstream index publishes. A release is
a plain `X.Y.Z` tag; see [docs/release.md](docs/release.md).
