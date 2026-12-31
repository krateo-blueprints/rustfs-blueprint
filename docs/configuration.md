---
type: Configuration
title: rustfs-blueprint configuration
description: The value surface: a closed root, the upstream passthrough, and what the templates refuse.
resource: rustfs
tags:
  - krateo
  - blueprint
  - object-storage
  - s3
timestamp: 2026-12-20T00:00:00+00:00
---
# Configuration

```
root additionalProperties: false
  global         open     injected by the installer
  rustfs         open     the upstream chart's values (typed only where this chart depends on them)
  storageClass   closed   provisioner, parameters, allowVolumeExpansion
  buckets        []       name, objectLock {mode, days|years}, encryption {keyId}
  identities     []       name, secret {name, namespace}, statements [{actions, objects, buckets}]
  bootstrap      closed   rootSecret, toolsImage, waitTimeoutSeconds, ttlSecondsAfterFinished, periodic, resources
  networkPolicy  closed   enabled, ingress.from, egress.dns, egress.openbao
```

The schema has no `default` keyword and no root `required`: defaults live in `values.yaml`. Values that must come from
the installer (the OpenBao address, the key, the role) are empty there, and the render refuses without them.

## Why `rustfs` is open

Helm validates the chart's schema against coalesced values, which always carry the subchart's own defaults under the
subchart's name, so the key must exist and accept them. Only `replicaCount` (minimum 4) and the two mode switches are
typed. What the schema cannot express is refused by the templates: a static OpenBao token, an http address, a missing
role, the console, an ingress, standalone mode, a root credential in values.

## Policy statements

`actions` is a closed list of the object actions (`s3:PutObject`, `s3:GetObject`, `s3:GetObjectVersion`,
`s3:PutObjectRetention`, `s3:GetObjectRetention`, `s3:PutObjectLegalHold`, `s3:GetObjectLegalHold`,
`s3:AbortMultipartUpload`, `s3:ListMultipartUploadParts`) and the list actions (`s3:ListBucket`, `s3:ListBucketVersions`).
There is no wildcard and no admin action. Object actions need `objects` (`bucket` and `prefix`, rendered as
`arn:aws:s3:::bucket/prefix*`); list actions need `buckets`, and a `listPrefix` becomes an `s3:prefix` condition.
`s3:GetObjectVersionRetention` and `s3:GetObjectVersionLegalHold` are not offered: RustFS 1.1.0 rejects them as invalid
actions, and by-version reads of retention and legal hold work with the unversioned action names.

## Storage class

The chart creates the StorageClass `rustfs-retain` (reclaimPolicy Retain, WaitForFirstConsumer) but cannot know which
CSI driver your cluster has, so `storageClass.provisioner` has no default and the render fails, naming the key, until
you set it. `storageClass.parameters` defaults to empty. Examples only; use the driver and parameters of your platform:

```yaml
# GKE Persistent Disk
storageClass: {provisioner: pd.csi.storage.gke.io, parameters: {type: pd-balanced}}
# OpenStack Cinder CSI
storageClass: {provisioner: cinder.csi.openstack.org, parameters: {type: <volume type>}}
# kind or k3s (local-path, not for production)
storageClass: {provisioner: rancher.io/local-path, allowVolumeExpansion: false}
```

A StorageClass belongs to the whole cluster, so a second store in the same cluster needs its own class name:
`rustfs.storageclass.name`.

The tools image for the two Secret-writing Jobs is pulled from `docker.io` by default and pinned by digest; set
`bootstrap.toolsImage.registry` to use a mirror.

## Telling "missing" from "forbidden"

An identity that must tell a missing object (404) from a forbidden one (403) needs an UNCONDITIONAL `s3:ListBucket` on the
bucket. Give it a dedicated bucket instead of a prefix. Measured on RustFS 1.1.0: with `s3:ListBucket` limited by a
`listPrefix` (an `s3:prefix` condition), HEAD and GET of a missing key under the prefix return 403, because RustFS never
lets a listing prefix disclose absence (`rustfs/src/storage/access_owned/tests/object_read.rs`, "object reads have no
listing prefix"). A `listPrefix` is therefore only a listing limit. The e2e asserts both: 404 in the dedicated bucket and
403 for the prefix-scoped identity.

## Who may connect

`networkPolicy.ingress.from` lists clients for every identity; each identity can also declare its own `client`
(`namespaceSelector` and/or `podSelector`, ANDed inside one peer), which the NetworkPolicy adds to the S3 ingress.

## Changing values later

- Values that change the server's pod (`rustfs.resources`, `rustfs.image`, `rustfs.extraEnv`) restart the four servers one after the other.
- Values under `rustfs.config` reach the servers as environment variables from a ConfigMap. The upstream chart does not restart the
  servers when only that ConfigMap changes, so they keep the old value until
  `kubectl -n <namespace> rollout restart statefulset/rustfs`.
- The first update after the installation restarts the servers once: the upstream chart notes a checksum of the root Secret on the pods, and
  that Secret does not exist yet when the chart is first rendered.
- The PVC size and the drives per node cannot be changed (see [usage.md](usage.md)).

## Upgrade caveats (RustFS 1.1.0)

- Existing volumes must be writable by UID/GID 10001 (the chart sets fsGroup and runAsUser 10001).
- The root access key needs at least 3 bytes and the secret key at least 8 at startup (this chart generates 20 and 40).
- `RUSTFS_S3_STACK` must not be set, not even empty: the render refuses it.
- The upstream chart marks only STANDALONE PVCs with `helm.sh/resource-policy: keep`. This chart relies on the Retain
  StorageClass instead: the e2e uninstalls the release and asserts the distributed PVCs (same uids), the PVs, the data and
  the locks survive and come back identical after a reinstall.

## Identity Secrets

Each identity gets a Secret with `AWS_ACCESS_KEY_ID` (the identity name), `AWS_SECRET_ACCESS_KEY` and
`AWS_ENDPOINT_URL_S3`, created in `secret.namespace` and labelled `app.kubernetes.io/managed-by: rustfs-blueprint-bootstrap`.
