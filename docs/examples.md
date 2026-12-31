---
type: ExampleIndex
title: rustfs-blueprint examples
description: Index of the examples.
resource: rustfs
tags:
  - krateo
  - blueprint
  - object-storage
  - s3
timestamp: 2026-12-20T00:00:00+00:00
---
# Examples

## basic

[examples/basic/composition.yaml](../examples/basic/composition.yaml): two buckets with Object Lock, two identities
(one limited to a prefix for listing) and the NetworkPolicy peers.

[examples/backup/copy.sh](../examples/backup/README.md): copies a bucket with all its versions and locks to a second store.
