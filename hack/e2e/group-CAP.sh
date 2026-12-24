# CAP: the store is full. Sourced by hack/e2e.sh when E2E_ONLY=CAP (own cluster and install, size-limited volumes:
# E2E_NODE_TMPFS_MB must be set, see the top of hack/e2e.sh). Shows: the exact client error, no partial object (and no
# incomplete multipart upload), older objects readable and identical, recovery when space is ADDED, and which signal shows it.
# Space cannot be freed here: every object is under a COMPLIANCE default retention, so a delete is refused by the lock.
# That is reported, one plain delete is tried, and no way around the lock is looked for.
sec "CAP: a full store"
[ -n "${E2E_NODE_TMPFS_MB:-}" ] || fatal CAP "size-limited volumes" "E2E_NODE_TMPFS_MB is not set: the volumes are not size-limited and the group would fill the host disk"
DFSZ=$(K -n $NS exec -c rustfs rustfs-0 -- sh -c "df -Pk /data | awk 'NR==2{print int(\$2/1024)}'" 2>&1 | tr -d ' \r\n')
{ [ -n "$DFSZ" ] && [ "$DFSZ" -le "$E2E_NODE_TMPFS_MB" ] && [ "$DFSZ" -gt 0 ]; } 2>/dev/null && record CAP "control: the store volume is size-limited (/data is ${DFSZ} MiB, limit ${E2E_NODE_TMPFS_MB})" PASS "$(K -n $NS exec -c rustfs rustfs-0 -- sh -c 'df -P /data | tail -1' 2>&1 | tr -s ' ')" || fatal CAP "size-limited volumes" "/data is '$DFSZ' MiB, expected at most ${E2E_NODE_TMPFS_MB}: the StorageClass parameter did not take effect"
FILL=4194304; MAXN=400
sha_of() { # id bucket key -> sha256 of the bytes read back, or GETFAIL <text>
  K -n "$(ns_of $1)" exec c-$1 -- sh -c "if aws s3api get-object --bucket $2 --key $3 /tmp/cg >/dev/null 2>/tmp/cge; then sha256sum /tmp/cg | cut -d' ' -f1; rm -f /tmp/cg; else echo GETFAIL \$(tr -d '\n' </tmp/cge | cut -c1-160); fi" 2>&1
}
# older objects, written while there is space
OLD=""
for i in 1 2 3; do
  OUT=$(K -n $NS_A exec c-recorder -- sh -c "head -c $((i * 700000)) /dev/urandom > /tmp/o$i && sha256sum /tmp/o$i | cut -d' ' -f1 && aws s3api put-object --bucket pam-recordings --key cap/old$i --body /tmp/o$i >/dev/null" 2>&1); RC=$?
  [ $RC = 0 ] && OLD="$OLD cap/old$i:$(printf '%s\n' "$OUT" | head -1)" || record CAP "control: a write succeeds while there is space (old$i)" INSTR "$OUT"
done
[ "$(printf '%s\n' $OLD | grep -c .)" = 3 ] && record CAP "control: writes succeed while there is space (3 older objects)" PASS ok
# incomplete multipart uploads are counted where the server stages them: one directory per upload under .rustfs.sys/multipart on each drive
mpu_count() { local t=0 n p; for p in 0 1 2 3; do n=$(K -n $NS exec -c rustfs rustfs-$p -- sh -c 'find /data/.rustfs.sys/multipart -mindepth 2 -maxdepth 2 -type d 2>/dev/null | wc -l' 2>/dev/null | tr -d ' \r\n'); t=$((t + ${n:-0})); done; echo $t; }
tmp_count() { local t=0 n p; for p in 0 1 2 3; do n=$(K -n $NS exec -c rustfs rustfs-$p -- sh -c 'find /data/.rustfs.sys/tmp -type f 2>/dev/null | wc -l' 2>/dev/null | tr -d ' \r\n'); t=$((t + ${n:-0})); done; echo $t; }
MPU0=$(mpu_count); TMP0=$(tmp_count)
# control for the incomplete-upload check: an upload that is started and never finished MUST show in the listing
as recorder s3api create-multipart-upload --bucket pam-recordings --key cap/ctl-mpu
CTL_UPLOAD=$(printf '%s' "$OUT" | sed -n 's/.*"UploadId": *"\([^"]*\)".*/\1/p' | head -1)
MPU1=$(mpu_count)
{ [ -n "$CTL_UPLOAD" ] && [ "$MPU1" -gt "$MPU0" ]; } 2>/dev/null && record CAP "control: an unfinished multipart upload shows in the staging area (directories on all drives: $MPU0 -> $MPU1)" PASS "upload id $(printf '%s' "$CTL_UPLOAD" | cut -c1-12)..." || record CAP "control: an unfinished multipart upload shows in the staging area" INSTR "upload id '${CTL_UPLOAD}' staging directories $MPU0 -> $MPU1"
record CAP "rc ls --incomplete shows the control upload" INFO "$(rc_root ls s/pam-recordings/ --incomplete 2>&1 | tr '\n' ' ' | cut -c1-200)"

# ---- fill
log "CAP: filling with ${FILL}-byte objects, at most $MAXN"
OUT=$(K -n $NS_A exec c-recorder -- sh -c "head -c $FILL /dev/urandom > /tmp/fill; sha256sum /tmp/fill | cut -d' ' -f1 > /tmp/fill.sha; i=0; while [ \$i -lt $MAXN ]; do if ! aws s3api put-object --bucket pam-recordings --key cap/f\$i --body /tmp/fill >/dev/null 2>/tmp/err; then echo FIRSTFAIL \$i; cat /tmp/err; break; fi; i=\$((i+1)); done; echo COUNT \$i; cat /tmp/fill.sha" 2>&1)
FIRSTFAIL=$(printf '%s\n' "$OUT" | sed -n 's/^FIRSTFAIL //p' | head -1)
FERR=$(printf '%s\n' "$OUT" | sed -n '/^FIRSTFAIL/,/^COUNT/p' | sed '1d;$d' | tr '\n' ' ')
FSHA=$(printf '%s\n' "$OUT" | tail -1)
if [ -z "$FIRSTFAIL" ]; then record CAP "the store filled up (a write was refused before $MAXN objects)" INSTR "no write failed in $MAXN objects of $FILL bytes: $(printf '%s' "$OUT" | tail -2 | tr '\n' ' ')"; exit 2; fi
record CAP "the store filled up after $FIRSTFAIL objects of $FILL bytes (~$((FIRSTFAIL * FILL / 1048576)) MiB)" PASS "volume ${DFSZ} MiB x 4 servers"
record CAP "the exact client error of the first refused write" INFO "$FERR"
printf '%s' "$FERR" | grep -qiE 'AccessDenied|403|InvalidAccessKey|SignatureDoesNotMatch|NoSuchBucket' && record CAP "the refusal is about capacity, not about access" FAIL "$FERR" || record CAP "the refusal is about capacity, not about access (no 403 or access error)" PASS "$(printf '%s' "$FERR" | cut -c1-160)"
# control: the volumes really are (nearly) full, so the refusal is the capacity and not something else
used=""; for p in 0 1 2 3; do used="$used $(K -n $NS exec -c rustfs rustfs-$p -- sh -c "df -Pk /data | awk 'NR==2{print int(\$3*100/\$2)}'" 2>&1 | tr -d ' \r\n')%"; done
record CAP "volume usage on the 4 servers after the refusal" INFO "$used"
full=0; for u in $used; do [ "${u%\%}" -ge 80 ] 2>/dev/null && full=$((full+1)); done
[ $full -ge 3 ] && record CAP "control: at least 3 of 4 volumes are at 80% or more when the write is refused" PASS "$used" || record CAP "control: the volumes are nearly full when the write is refused" INSTR "$used"
as recorder s3api put-object --bucket pam-recordings --key cap/small --body /etc/hostname
record CAP "a 13-byte write while full" INFO "rc=$RC $(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-200)"

# ---- no partial object, no incomplete upload
v=$(obj_versions pam-recordings "cap/f$FIRSTFAIL"); vrc=$?
{ [ $vrc = 0 ] && [ -z "$v" ]; } && record CAP "no object (and no version) was left for the refused key cap/f$FIRSTFAIL" PASS "listing complete and empty" || record CAP "no object was left for the refused key" FAIL "listing rc=$vrc versions: $v"
v0=$(obj_versions pam-recordings cap/f0)
[ "$(printf '%s\n' "$v0" | grep -c .)" = 1 ] && record CAP "control: the same lookup finds the first stored object (exactly one version)" PASS ok || record CAP "control: the version lookup finds a stored object" INSTR "got: $v0"
OUT=$(K -n $NS_A exec c-recorder -- sh -c "head -c 31457280 /dev/urandom > /tmp/big; aws s3 cp /tmp/big s3://pam-recordings/cap/big --only-show-errors 2>&1; echo rc=\$?; rm -f /tmp/big")
printf '%s' "$OUT" | grep -q 'rc=0' && record CAP "a 30 MiB multipart upload while full" FAIL "it succeeded: $OUT" || record CAP "a 30 MiB multipart upload while full is refused" PASS "$(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-200)"
MPU2=$(mpu_count)
[ "$MPU2" = "$MPU1" ] && record CAP "no incomplete multipart upload is left by the refused 30 MiB upload (staging directories $MPU1 before, $MPU2 after; the control upload is the only one)" PASS "$MPU2" || record CAP "no incomplete multipart upload is left by the refused upload" FAIL "staging directories $MPU1 -> $MPU2"
record CAP "files under .rustfs.sys/tmp on the 4 servers (total) before the fill and after the refusals" INFO "$TMP0 -> $(tmp_count)"

# ---- older objects are readable and identical while full
bad=""
for e in $OLD; do k=${e%%:*}; want=${e#*:}; got=$(sha_of recorder pam-recordings "$k"); [ "$got" = "$want" ] || bad="$bad $k($got)"; done
[ -z "$bad" ] && record CAP "while full: the older objects read back identical" PASS "3 of 3" || record CAP "while full: the older objects read back identical" FAIL "$bad"
for k in cap/f0 cap/f$((FIRSTFAIL - 1)); do got=$(sha_of recorder pam-recordings "$k"); [ "$got" = "$FSHA" ] && record CAP "while full: $k reads back identical" PASS ok || record CAP "while full: $k reads back identical" FAIL "$got"; done
o=$(rc_root rm "s/pam-recordings/cap/f0" --version-id "$v0"); printf '%s' "$o" | grep -qiE 'retention|lock|denied' && record CAP "space cannot be freed: a plain delete of a stored object is refused by the COMPLIANCE lock (nothing further was tried)" PASS "$(printf '%s' "$o" | tr '\n' ' ' | cut -c1-120)" || record CAP "a plain delete while full" FAIL "$o"

# ---- the signals
for p in 0 1 2 3; do K -n $NS logs rustfs-$p -c rustfs --tail=800 2>&1 | jq -Rr 'fromjson? | select(.level=="WARN" or .level=="ERROR") | "\(.level) \(.message) op=\(.operation // "") err=\(.error // .reason // "")"' 2>/dev/null; done | cut -c1-230 | sort | uniq -c | sort -rn | head -6 > "$WORK/cap-signals.txt"
record CAP "server log: the most frequent WARN/ERROR lines while full (count, level, message, operation, error)" INFO "$(tr -s ' ' < "$WORK/cap-signals.txt" | tr '\n' '|' | cut -c1-900)"
n=0; for p in 0 1 2 3; do c=$(K -n $NS logs rustfs-$p -c rustfs --tail=2000 2>&1 | grep -ciE 'no space left|ENOSPC|disk full|StorageFull|insufficient'); n=$((n + c)); done
record CAP "log lines naming 'no space', ENOSPC, 'disk full', 'StorageFull' or 'insufficient' (4 servers, last 2000 lines each)" INFO "$n"
record CAP "rc admin info storage after the refusal" INFO "$(rc_root admin info storage s 2>&1 | tr -s ' \n' ' ' | cut -c1-700)"
record CAP "rc admin metrics snapshot after the refusal" INFO "$(rc_root admin metrics s 2>&1 | tr -s ' \n' ' ' | cut -c1-500)"
ready=$(K -n $NS get sts rustfs -o jsonpath='{.status.readyReplicas}'); record CAP "pods Ready while full" INFO "$ready of 4, restarts: $(K -n $NS get pods -l app.kubernetes.io/name=rustfs -o jsonpath='{range .items[*]}{.status.containerStatuses[0].restartCount} {end}')"

# ---- recovery: space is added (the limit of every volume is raised)
log "CAP: raising the limit of every volume"
NEWMB=$((E2E_NODE_TMPFS_MB * 2))
for n in $(kind get nodes --name "$CL" | grep worker); do docker exec "$n" mount -o remount,size=${NEWMB}m /var/rustfs-data >>"$LOG" 2>&1 || fatal CAP "add space" "remount failed on $n"; done
newsz=$(K -n $NS exec -c rustfs rustfs-0 -- sh -c "df -Pk /data | awk 'NR==2{print int(\$2/1024)}'" 2>&1 | tr -d ' \r\n')
[ "${newsz:-0}" -gt "$DFSZ" ] 2>/dev/null && record CAP "control: the volume grew ($DFSZ -> $newsz MiB)" PASS ok || record CAP "control: the volume grew" INSTR "$DFSZ -> $newsz"
t0=$SECONDS; okw=0
while [ $((SECONDS - t0)) -lt 300 ]; do
  K -n $NS_A exec c-recorder -- sh -c "aws s3api put-object --bucket pam-recordings --key cap/f$FIRSTFAIL --body /tmp/fill >/dev/null 2>&1" && { okw=1; break; }
  sleep 5
done
[ $okw = 1 ] && record CAP "after space is added the refused key can be written again (no restart)" PASS "after $((SECONDS - t0)) s" || record CAP "after space is added the refused key can be written again" FAIL "still refused after 300 s: $(K -n $NS_A exec c-recorder -- sh -c 'aws s3api put-object --bucket pam-recordings --key cap/f-retry --body /tmp/fill 2>&1 | tail -2' | tr '\n' ' ' | cut -c1-200)"
v=$(obj_versions pam-recordings "cap/f$FIRSTFAIL"); [ "$(printf '%s\n' "$v" | grep -c .)" = 1 ] && record CAP "the recovered key has exactly one version" PASS ok || record CAP "the recovered key has exactly one version" FAIL "$v"
got=$(sha_of recorder pam-recordings "cap/f$FIRSTFAIL"); [ "$got" = "$FSHA" ] && record CAP "the recovered key reads back identical" PASS ok || record CAP "the recovered key reads back identical" FAIL "$got"
bad=""; for e in $OLD; do k=${e%%:*}; want=${e#*:}; got=$(sha_of recorder pam-recordings "$k"); [ "$got" = "$want" ] || bad="$bad $k($got)"; done
[ -z "$bad" ] && record CAP "after recovery: the older objects read back identical" PASS "3 of 3" || record CAP "after recovery: the older objects read back identical" FAIL "$bad"
OUT=$(K -n $NS_A exec c-recorder -- sh -c "head -c 31457280 /dev/urandom > /tmp/big; sha256sum /tmp/big | cut -d' ' -f1; aws s3 cp /tmp/big s3://pam-recordings/cap/big --only-show-errors; rc=\$?; rm -f /tmp/big; exit \$rc" 2>&1); RC=$?
[ $RC = 0 ] && record CAP "after recovery: the 30 MiB multipart upload that was refused now succeeds" PASS ok || record CAP "after recovery: the multipart upload succeeds" FAIL "$OUT"
as recorder s3api abort-multipart-upload --bucket pam-recordings --key cap/ctl-mpu --upload-id "$CTL_UPLOAD"
[ $RC = 0 ] && record CAP "the control upload is aborted" PASS ok || record CAP "the control upload is aborted" INFO "$OUT"
[ "$(mpu_count)" = "$MPU0" ] && record CAP "after the abort the staging area is back to its start ($MPU0 directories)" PASS ok || record CAP "after the abort the staging area is back to its start" INFO "$MPU0 -> $(mpu_count)"
record CAP "files under .rustfs.sys/tmp (total) after recovery and abort" INFO "$(tmp_count)"
