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

## Identity Secrets

Each identity gets a Secret with `AWS_ACCESS_KEY_ID` (the identity name), `AWS_SECRET_ACCESS_KEY` and
`AWS_ENDPOINT_URL_S3`, created in `secret.namespace` and labelled `app.kubernetes.io/managed-by: rustfs-blueprint-bootstrap`.
