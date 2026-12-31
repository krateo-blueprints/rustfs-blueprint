---
type: Usage
title: rustfs-blueprint usage
description: Prerequisites, what the bootstrap does and refuses, and the operations that follow.
resource: rustfs
tags:
  - krateo
  - blueprint
  - object-storage
  - s3
timestamp: 2026-12-20T00:00:00+00:00
---
# Usage

## Prerequisites

1. At least four schedulable nodes. The upstream pod anti-affinity is `required` on `kubernetes.io/hostname`.
2. The platform OpenBao (`krateo-platformops/openbao`), unsealed and reconciled, with:
   - a consumer bound to ServiceAccount `rustfs` in the release namespace; its role name is `consumer-<name>` and is the
     value of `RUSTFS_KMS_VAULT_KUBERNETES_ROLE` in `rustfs.extraEnv` (keep `RUSTFS_KMS_TIMEOUT_SECS: "5"` in that list);
   - a Transit key (the SSE-KMS key, `rustfs.config.rustfs.kms.vault.default_key`) and the key RustFS probes
     (`rustfs-internal-kms-probe`), both `aes256-gcm96`;
   - `list` on `transit/keys` and the KV2 metadata record paths (`secret/data|metadata/rustfs/kms/transit-metadata/<key>`),
     which RustFS 1.1.0 uses before it will use a key; and `disable_upsert` on the Transit mount, so a deleted key is
     not re-created by an encrypt call;
   - the `openbao-ca` ConfigMap in the release namespace (the openbao chart publishes it into every consumer namespace).
3. A CNI that enforces NetworkPolicy, and the address blocks of cluster DNS and of the OpenBao pods.
4. The namespaces that receive identity Secrets exist.

## What the bootstrap does

It **creates or raises**. It never shortens a retention, changes a retention mode, deletes a bucket, removes an
identity or removes a policy, and it fails loudly on drift instead:

| situation | result |
|---|---|
| bucket absent | created with Object Lock, default retention and SSE-KMS default encryption |
| bucket exists without Object Lock | **fails**; Object Lock cannot be switched on by this job |
| declared retention longer than the live one | raised |
| declared retention shorter than the live one | **fails**, nothing changed |
| declared mode differs from the live one | **fails**, nothing changed |
| bucket or identity removed from values | left in place |
| identity Secret exists | reused, never changed |

Re-running changes nothing. A declared policy is set to the declared state (permissions are not data).

## Operations

- **Rotate an identity's key**: delete its Secret in the consumer namespace, then run the bootstrap again
  (`bootstrap.periodic.enabled` and `kubectl create job --from=cronjob/rustfs-bootstrap-periodic`, or change any value
  to get a new Job). The Secret is recreated and the user's key reset.
- **After a fresh install or a complete stop**: wait until all four servers have been available for 45 seconds, then restart them one after the
  other with `kubectl -n <namespace> rollout restart statefulset/rustfs`. Servers that start together also renew their login to the key service
  together, and then all of them can refuse encrypted requests for the same few seconds once an hour. See
  [evaluation-results.md](evaluation-results.md), "Key-service login reaches its maximum lifetime".
- **Backup**: there is none built in. Two tested ways to copy a bucket, and what each one loses: [backup.md](backup.md).
- **Uninstall**: the StorageClass, the PVCs (and therefore the PVs, which are `Retain`), the root Secret and the identity
  Secrets stay. A reinstall with the same release name and namespace reattaches the same disks.
- **Delete a PVC**: its PV becomes `Released` and must be re-bound by hand. That is the cost of keeping the data.
- **Drives per node** and the PVC size are fixed by the first install (upstream `volumeClaimTemplates`).
