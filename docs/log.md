---
type: Log
title: rustfs changelog
description: Notable changes to the rustfs blueprint.
resource: rustfs
tags:
  - krateo
  - blueprint
  - object-storage
  - s3
timestamp: 2026-12-20T00:00:00+00:00
---
# Log

## 0.1.1 (first release; 0.1.0 was never published)

Initial chart: upstream rustfs 1.1.0 vendored; distributed only, at least four replicas; Retain StorageClass created by
the chart; root credential generated in-cluster; declarative buckets with Object Lock and SSE-KMS default encryption;
identities with one policy and one Secret each; Kubernetes authentication to OpenBao; NetworkPolicy with explicit
address blocks; bootstrap that creates or raises and fails on drift.
