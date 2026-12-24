---
type: Log
title: rustfs-blueprint evaluation results
description: What was tested, what was only read in the upstream documentation, and what is unknown.
resource: rustfs
tags:
  - krateo
  - blueprint
  - object-storage
timestamp: 2026-12-24T00:00:00+00:00
---
# Evaluation results (RustFS 1.1.0, four servers, one drive each)

Each line says how it is known: **T** tested, **D** read in the upstream documentation, **S** read in the upstream source, **U** unknown.
Setup: the packaged chart on kind (four workers, required anti-affinity), one erasure set of four drives with the default parity (two data, two parity: reads need 2 drives, writes need 3), Object Lock COMPLIANCE on every bucket, encryption through an OpenBao transit key, store login by Kubernetes auth.
Image: `rustfs/rustfs:1.1.0@sha256:2b7ab5b97481d4670de29826b09999ec809ad94e1825cec39642023477742620`.

## Results

| Case | Result | How |
|---|---|---|
| One server loses its data | Reads identical (bytes, version id, retention, legal hold). Writes continue on 3 of 4. Heals by itself in 16 s (empty volume returns) to 30-79 s (live wipe plus restart). | T (group D) |
| Two servers gone, volumes kept | Returns by itself, no manual step: graceful delete 12 s until all Ready, forced delete 62 s. | T (earlier VM run) |
| Two servers lose their volumes | Reads work, writes fail, pods Running. Waiting 150 s, `rc admin heal start` and a restart of all four servers did not help. Writing each empty drive's identity file (`.rustfs.sys/format.json`, copied from a survivor, only `xl.this` set to that drive's own id) and restarting those two servers recovered it in 15 s; every server then held every object. The documented route (replace the drive, mount it at the same path, automatic heal) did not recover this case. The identity-file step is **undocumented**: do not rely on it for audit data; keep a copy elsewhere. | T once; D (pages below) |
| Rolling restart of all four servers under 4 writers (64 KB, 0.1 s pause) | Client default retries: 552 PUTs, 0 failed, 0 failed GETs, longest gap between successful PUTs 2 s, all acknowledged PUTs present, restart took 192 s. Client retries off: failures seen (15 PUT, 14 GET of about 80 requests, longest gap 13 s) but that pass failed its own controls, so it is indicative only. Never fewer than three servers were Ready (read once a second, two restarts of 188 s). **Known limit:** a restart while no server has been Ready for 45 s yet, for example right after a first installation or a complete stop, replaces all four together, and requests fail for about 13 s (once 9 writes and 8 reads with client retries off). Every confirmed write was kept in that case. Wait until the StatefulSet shows 4 available replicas before the next change. | T |
| Key service sealed | Encrypted and header-less writes refused (503), nothing stored, no plaintext on any volume, reads return an error never wrong bytes, HEAD works. After unseal, writes work again within 0-9 s and reads within 0-8 s, no restart. | T (group KO) |
| Key-service login reaches its maximum lifetime | **Known limit.** Each server logs in again by itself, without a restart, but refuses encrypted requests with 503 for a moment first. Measured on every server directly, with a 90 s maximum, 32 expiries with 30 s and 37 with 5 s in two runs: up to 5 s each time with a key-service timeout of 5 s, 27 to 30 s with RustFS's default of 30 s. With the real lifetimes (15 minutes, at most 1 hour) and 5 s, each server refused 4 or 5 of about 3,850 writes in 65 minutes, once, for 3 to 5 s, and accepted writes afterwards. The pauses of the servers can fall together when they started at the same moment, as after a fresh install or a complete stop: with logins 6 s apart, three of the four refused at once for 3 to 4 s with 5 s, and all four for 22 to 23 s with 30 s. Clients should keep trying for about 15 s. After a fresh install the four logins are 0 to 6 s apart; at the one-hour maximum each server then refused for 3 to 4 s, once, and never all four at the same time (1 server for 9 s, 2 for 3 s, 3 for 1 s). After an ordinary rolling restart the logins are about 57 s apart and stay so: with 5 s, in 8 minutes never more than one server refused at the same time. One rolling restart after a fresh install or a complete stop therefore avoids a moment without any server. During a pause PutObject, GetObject, UploadPart and CreateMultipartUpload of encrypted objects answer HTTP 503 `ServiceUnavailable` and nothing else, which clients repeat; ListObjectsV2 keeps working. Cause, from the RustFS 1.1.0 source: a login is renewed at half its remaining lifetime and refused locally once less than the key-service timeout is left, while the key service cuts every renewal at the maximum. The chart therefore sets `RUSTFS_KMS_TIMEOUT_SECS` to 5. The maximum itself should stay, so that access that was taken away really ends. Clients should retry as usual. Fixed in RustFS after 1.1.0 ([rustfs#10806](https://github.com/rustfs/rustfs/pull/10806)), not in a release yet. Earlier numbers for this row (0 of 310, 6 of 300) are withdrawn: OpenBao's reconcile job had restored the longer lifetimes during those runs. | Failure, new login and length of the pause: T (each server directly; group TTL repeats it); one hour: T (group HOUR); cause: S (source) |
| Full store | HTTP 503, no partial object or unfinished upload left, older objects readable, small objects still accepted, pods stay Ready. Adding space recovered it in 1 s without a restart. Object Lock prevented freeing space. | T (group CAP) |
| Memory and CPU per server (container cgroup) | At rest (60 objects of 4 MiB): 11-15m CPU, 239-250 MiB each, sum 51m / 978 MiB. Four writers (64 KB, 0.1 s pause): 98-111m, 254-262 MiB each, sum 417m / 1027 MiB. Heal of one wiped server (22 s): peak 409m on the healing server, 170-184m on the others, 266-274 MiB on the others. | T |
| Metrics | The store pushes OTLP only; there is no Prometheus scrape endpoint. Lost writes do not show in `rustfs_runtime_readiness_ready` or `/health/ready`: both follow reads, which still work with two of four servers. The signal is HTTP 503 from `/minio/health/cluster` and `rustfs_cluster_health_ready{probe="write"}` = 0. That metric is only updated when somebody calls the endpoint, so an alert needs a regular call. `rustfs_capacity_current_bytes` is measured every 600 s by default (`RUSTFS_CAPACITY_SCHEDULED_INTERVAL`). | Readiness staying 1: T; the rest D, checked by group RES |
| Licence | Apache 2.0. | D |

## Upstream pages read

- Drive replacement: https://docs.rustfs.com/en/troubleshooting/driver
- Node replacement: https://docs.rustfs.com/en/troubleshooting/node
- Healing: https://docs.rustfs.com/en/operations/high-availability/node-healing (troubleshooting section: check the logs for "disk identification, formatting, permission, or queue-admission failures")
- Observability: https://docs.rustfs.com/en/operations/observability (OTLP push, no scrape endpoint)

None of these mentions the drive identity file.

## Evidence

Continuous-integration runs of `.github/workflows/e2e.yaml` (groups core, D, CAP, KO, TTL):
- run 50906429459 (commit 929f67d): core, D, CAP, KO green.
- run 50909666212 (commit a79de5b): core, D (job 157150788353), CAP (157150787889), KO (157150787850) green.
- run 50914058597 (commit 33155fe): core, D, CAP green; KO failed in setup (download error); TTL controls were wrong (fixed since).

Runs on a disposable Linux machine, one machine each, groups run one after the other on their own kind cluster (logs `e2e-<GROUP>.log` and `stdout-<GROUP>.txt` are kept by the author):
- first run: TTL (setup failed), DR (rolling restart controls failed; two servers gone with volumes kept; two volumes lost), RES (collector rejected the configuration).
- final run: ROLL (commit 840f43b), TTL, LOST, RES (all from the same job tarball; group scripts under `hack/e2e/`).

Known gaps: the retries-off rolling restart; a single run per case on the VM (no repetition); one client type (aws CLI); objects up to 5 MiB and a 20 MiB multipart object only; no soak.
