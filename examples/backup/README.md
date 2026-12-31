---
type: Example
title: Copy a bucket to a second store
description: A script that copies every version of a bucket, with its locks and metadata, to a second store.
resource: rustfs
tags:
  - krateo
  - example
  - object-storage
timestamp: 2026-12-31T00:00:00+00:00
---
# Copy a bucket to a second store

`copy.sh` copies every version of one bucket to the bucket of the same name in a second store. What it keeps and what it
loses, and what else you can do: [docs/backup.md](../../docs/backup.md).

It needs:

- a second store from this blueprint, in another namespace, with another StorageClass name (`storageClass.name`) and with
  the same bucket, still empty;
- an identity in each store: in the first one with permission to list and read versions, retention and legal hold; in the
  second one with permission to write objects, retention and legal hold;
- a pod with the AWS command line that the `networkPolicy` of both stores admits.

```sh
kubectl -n <namespace> exec -i <pod> -- env BUCKET=records sh -s < examples/backup/copy.sh
```

The pod gets the addresses and logins as variables (`SRC_URL`, `SRC_ID`, `SRC_KEY`, `DST_URL`, `DST_ID`, `DST_KEY`) from the
two identity Secrets. Don't write them on the command line.
