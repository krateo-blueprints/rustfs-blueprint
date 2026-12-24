---
type: Runbook
title: Releasing the rustfs blueprint
description: The tag rule, the vendored dependency and what release-oci.yaml does and refuses.
resource: rustfs
tags:
  - krateo
  - blueprint
  - object-storage
  - s3
timestamp: 2026-12-20T00:00:00+00:00
---
# Release

## The tag rule

**The tag is the chart version.** Push a plain `X.Y.Z` tag (no `v`, no pre-release) and that exact version is
published. `helm/rustfs/Chart.yaml` carries the `CHART_VERSION` placeholder, which `release-oci.yaml` stamps from the
tag. The chart version is independent of the upstream chart it wraps.

## What a release does

`release-oci.yaml` calls the organisation's shared `release-oci` workflow with `vendored_dependencies: true`:

1. `lint.yaml` must already have **succeeded** on the commit.
2. Before anything is pushed: the version is a plain `X.Y.Z`, the `PACKAGES_TOKEN` secret is present, the chart's images
   are gated, and the index's own content checks run.
3. The shared workflow checks that `charts/rustfs-<version>.tgz` exists and agrees with `Chart.lock`, and **fails** when
   it does not. It never downloads the dependency.
4. The chart is pushed to `oci://ghcr.io/krateo-blueprints/charts/rustfs:<tag>` and then to the index, **operators** channel.
5. A final job asserts the package is exactly `rustfs-<tag>.tgz`.

After the first push, make the GHCR package public: the kubelet and core-provider pull anonymously.

## Bumping the upstream chart

1. Download the new archive from `https://charts.rustfs.com`, replace `helm/rustfs/charts/rustfs-<old>.tgz`.
2. Update the dependency version in `Chart.yaml`, regenerate `Chart.lock` (`helm dependency update` with the repository
   added), and update `VERSION` and `DIGEST` in `hack/check-vendored.sh` to the digest in the upstream index.
3. Re-read the upstream chart's diff for values this chart depends on, and re-run `hack/test.sh` and `hack/e2e.sh`.
4. Tag the next free number.
