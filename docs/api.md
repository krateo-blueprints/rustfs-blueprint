---
type: API
title: rustfs API
description: The Rustfs CRD generated from this chart's values.schema.json.
resource: rustfs
tags:
  - krateo
  - blueprint
  - object-storage
  - s3
timestamp: 2026-12-20T00:00:00+00:00
---
# API

core-provider generates a composition CRD from `helm/rustfs/values.schema.json`: kind `Rustfs`, group
`composition.krateo.io`, version derived from the chart version (`0.1.0` is served at `v0-1-0`).

The schema is plain JSON Schema draft 7 with **no `$ref`, `oneOf` or `default`**, so that the generated CRD is
structural. `spec.rustfs` carries `x-kubernetes-preserve-unknown-fields`: the upstream chart's values are open, because
Helm validates this schema against coalesced values that include the subchart's defaults.

```yaml
apiVersion: composition.krateo.io/v0-1-0
kind: Rustfs
metadata:
  name: rustfs
  namespace: store
spec:
  buckets: [...]
  identities: [...]
```
