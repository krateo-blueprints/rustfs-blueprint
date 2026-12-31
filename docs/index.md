---
type: Component
title: rustfs-blueprint
description: Krateo blueprint wrapping the upstream RustFS chart: a distributed S3 object store with Object Lock and SSE-KMS through OpenBao, published on the operators channel.
resource: rustfs
tags:
  - krateo
  - blueprint
  - object-storage
  - s3
timestamp: 2026-12-20T00:00:00+00:00
---
# rustfs-blueprint

Wraps the upstream [RustFS](https://github.com/rustfs/rustfs) Helm chart as a Krateo blueprint.

| | |
|---|---|
| published | `oci://ghcr.io/krateo-blueprints/charts/rustfs` |
| channel | operators |
| chart version | the release tag, a plain `X.Y.Z` (first: `0.1.0`); the dependency is upstream `1.1.0`, vendored |
| generated kind | `Rustfs` |

It adds a Retain StorageClass, an in-cluster root credential, declarative buckets (Object Lock, SSE-KMS) and identities
with one Secret each, Kubernetes authentication to OpenBao, and a NetworkPolicy.

## Where to go next

- [overview.md](overview.md): how the pieces fit
- [usage.md](usage.md): prerequisites, bootstrap semantics, operations
- [configuration.md](configuration.md): the value surface
- [backup.md](backup.md): what protects the data, and how to copy it
- [api.md](api.md): the generated CRD
- [release.md](release.md): releasing
