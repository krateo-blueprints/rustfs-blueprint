---
type: Architecture
title: rustfs-blueprint overview
description: How the wrapper, the vendored upstream chart, the bootstrap Jobs and OpenBao fit together.
resource: rustfs
tags:
  - krateo
  - blueprint
  - object-storage
  - s3
timestamp: 2026-12-20T00:00:00+00:00
---
# Overview

```
 installer / core-provider
        |  composition (Rustfs)
        v
 +-------------------------- this chart --------------------------+
 | StorageClass (Retain)   NetworkPolicy   root-secret Job          |
 | bootstrap Job (identity-secrets -> reconcile)   [CronJob]        |
 | +--------------- upstream rustfs 1.1.0 (vendored) -----------+  |
 | | StatefulSet x4, headless + S3 Service, PDB, ServiceAccount |  |
 | +-------------------------------------------------------------+  |
 +------------------------------------------------------------------+
        |  Kubernetes auth (ServiceAccount token)     ^
        v                                             | SSE-KMS (Transit) + KV2 metadata
   OpenBao consumer role  <---------------------------+
```

- **Dependency.** The upstream chart lives on an https Helm repository, not OCI, so it is vendored with `Chart.lock`
  and pinned by sha256 against the upstream index. The release workflow runs with `vendored_dependencies: true`, which
  fails (does not warn) if the archive is missing.
- **Values.** Helm cannot derive subchart values from the wrapper's values, so the KMS wiring is written under
  `rustfs:` and the wrapper's templates read it back (the default key id, the object names).
- **Storage.** The store PVCs are created by the StatefulSet, not by Helm, so they survive `helm uninstall`. Their
  StorageClass is created by this chart with `Retain` and `helm.sh/resource-policy: keep`.
- **Root credential.** Created by a Job with kubectl, not by Helm, so it also survives uninstall: the key must outlive
  the data. The server pods wait in `CreateContainerConfigError` until it exists.
- **Bootstrap.** One immutable Job per distinct configuration (its name carries a hash). Step one (kubectl image)
  gets or creates each identity's Secret and holds the API token but not the root key. Step two (the server image,
  which bundles the `rc` CLI) holds the root key but no API token. They share a memory-backed volume.
  No credential is in any process argument or environment: the root Secret is mounted as a file (mode 0440, pod
  fsGroup), turned into a 0600 `rc` config and a 0600 curl `-K` file on a memory volume; a user's secret key reaches the
  admin API as a request body file (`curl --aws-sigv4 --data-binary @file`, signed with the root key) and the file is
  deleted after the call, because the bundled `rc` 0.1.38 only accepts a user secret as a positional argument. The e2e
  samples `/proc/*/cmdline` and `environ` of the running Job for every secret value.
- **Network.** One NetworkPolicy on the store pods. Egress is explicit address blocks: on a post-DNAT dataplane
  (Calico) these are pod addresses, not Service addresses.
