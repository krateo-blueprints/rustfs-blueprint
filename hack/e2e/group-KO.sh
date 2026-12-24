# KO: the key service is down while the store runs. Sourced by hack/e2e.sh when E2E_ONLY=KO (own cluster and install).
# All three OpenBao servers are sealed. Shows: encrypted writes are refused and nothing is stored in plaintext, what reads
# do (an error or the identical bytes, never different bytes), and that the store recovers after the unseal WITHOUT a restart.
sec "KO: the key service (OpenBao) is sealed while the store runs"
KOMARK="KO-PLAINTEXT-MARKER-$RANDOM$RANDOM$RANDOM"
K -n $NS_A exec c-recorder -- sh -c "i=0; while [ \$i -lt 40 ]; do echo $KOMARK-line-\$i; i=\$((i+1)); done > /tmp/ko; sha256sum /tmp/ko | cut -d' ' -f1 > /tmp/ko.sha; cp /tmp/ko /tmp/ko2"
KOSHA=$(K -n $NS_A exec c-recorder -- cat /tmp/ko.sha | tr -d '\r\n')
scan_marker() { local t=0 n i; for i in 0 1 2 3; do n=$(K -n $NS exec -c rustfs rustfs-$i -- sh -c "grep -rl '$KOMARK' /data 2>/dev/null | wc -l" 2>/dev/null | tr -d ' \r\n'); t=$((t + ${n:-0})); done; echo $t; }
store_state() { K -n $NS get pods -l app.kubernetes.io/name=rustfs -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}/{.status.containerStatuses[0].restartCount} {end}'; }
get_sha() { # key -> sets RC and GOT (sha256 of the bytes read) and OUT (the error text on failure)
  OUT=$(K -n $NS_A exec c-recorder -- sh -c "aws s3api get-object --bucket pam-recordings --key $1 /tmp/kog >/tmp/kog.out 2>&1; rc=\$?; if [ \$rc = 0 ]; then sha256sum /tmp/kog | cut -d' ' -f1; else cat /tmp/kog.out; fi; rm -f /tmp/kog /tmp/kog.out; exit \$rc" 2>&1); RC=$?
  GOT=$(printf '%s\n' "$OUT" | tail -1)
  [ $RC = 0 ] || GOT=""
}
get_sha_poll() { # key: the first read result is kept (FIRST_RC, FIRST_ERR), then polls up to 300 s for a successful read; sets READ_SECS (-1 = never)
  local t0=$SECONDS; get_sha "$1"; FIRST_RC=$RC; FIRST_ERR=$(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-200)
  READ_SECS=-1
  while :; do [ $RC = 0 ] && [ "$GOT" = "$KOSHA" ] && { READ_SECS=$((SECONDS - t0)); return 0; }; [ $((SECONDS - t0)) -ge 300 ] && return 1; sleep 5; get_sha "$1"; done
}

# ---- before: everything works, and the detectors work
as recorder s3api put-object --bucket pam-recordings --key ko/pre --body /tmp/ko --server-side-encryption aws:kms --ssekms-key-id store-key
[ $RC = 0 ] && record KO "control: before the seal an SSE-KMS write succeeds" PASS ok || fatal KO "baseline write" "$OUT"
get_sha ko/pre; [ $RC = 0 ] && [ "$GOT" = "$KOSHA" ] && record KO "control: before the seal the object reads back identical" PASS ok || fatal KO "baseline read" "rc=$RC $OUT"
K -n $NS exec -c rustfs rustfs-0 -- sh -c "echo $KOMARK-planted > /data/.planted-ko" >/dev/null 2>&1
c0=$(K -n $NS exec -c rustfs rustfs-0 -- sh -c "grep -rl '$KOMARK' /data 2>/dev/null | wc -l" | tr -d ' \r\n')
K -n $NS exec -c rustfs rustfs-0 -- rm -f /data/.planted-ko >/dev/null 2>&1
[ "${c0:-0}" -ge 1 ] 2>/dev/null && record KO "control: the plaintext scan finds a planted marker" PASS "files: $c0" || record KO "control: the plaintext scan finds a planted marker" INSTR "files: ${c0:-none}"
# key rotation, then a second object (written under the new key version), and a "cold" object that is written and never read
bao_a write -f transit/keys/store-key/rotate >/dev/null 2>&1 && record KO "control: the transit key was rotated" PASS "$(bao_a read -format=json transit/keys/store-key 2>/dev/null | jq -r '.data.latest_version // "?"' 2>/dev/null)" || record KO "control: the transit key was rotated" INSTR "rotate failed"
as recorder s3api put-object --bucket pam-recordings --key ko/enc2 --body /tmp/ko --server-side-encryption aws:kms --ssekms-key-id store-key
[ $RC = 0 ] && record KO "control: a write after the key rotation succeeds" PASS ok || record KO "control: a write after the key rotation succeeds" INSTR "$OUT"
get_sha ko/enc2; [ $RC = 0 ] && [ "$GOT" = "$KOSHA" ] && record KO "control: the object written after the rotation reads back identical (a warm read)" PASS ok || record KO "control: the rotated-key object reads back" INSTR "$OUT"
as recorder s3api put-object --bucket pam-recordings --key ko/encc --body /tmp/ko --server-side-encryption aws:kms --ssekms-key-id store-key
[ $RC = 0 ] && record KO "control: the cold object (written, never read) is stored" PASS ok || record KO "control: the cold object is stored" INSTR "$OUT"
S0=$(store_state)

# ---- seal all three
log "KO: sealing openbao-0..2"
for pass in 1 2 3; do for i in 0 1 2; do bao_in openbao-$i env "BAO_TOKEN=$ROOT" bao operator seal >/dev/null 2>&1; done
  sealed=0; for i in 0 1 2; do bao_in openbao-$i bao status -format=json 2>/dev/null | jq -e '.sealed == true' >/dev/null 2>&1 && sealed=$((sealed+1)); done
  [ $sealed = 3 ] && break; done
[ $sealed = 3 ] && record KO "control: all 3 OpenBao servers report sealed" PASS ok || fatal KO "seal" "only $sealed of 3 sealed"
T_SEAL=$SECONDS

# ---- writes while sealed
as recorder s3api put-object --bucket pam-recordings --key ko/w1 --body /tmp/ko --server-side-encryption aws:kms --ssekms-key-id store-key
W1RC=$RC; W1ERR=$(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-300)
[ $W1RC != 0 ] && record KO "sealed: an explicit SSE-KMS write is refused" PASS "$W1ERR" || record KO "sealed: an explicit SSE-KMS write is refused" FAIL "it succeeded: $W1ERR"
printf '%s' "$W1ERR" | grep -qiE 'AccessDenied|InvalidAccessKeyId|SignatureDoesNotMatch' && record KO "the refusal is about the key service, not about access" FAIL "$W1ERR" || record KO "the refusal is about the key service, not about access (no access error)" PASS "$W1ERR"
as recorder s3api put-object --bucket pam-recordings --key ko/w2 --body /tmp/ko2
W2RC=$RC; W2ERR=$(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-300)
[ $W2RC != 0 ] && record KO "sealed: a header-less write into the default-encrypted bucket is refused" PASS "$W2ERR" || record KO "sealed: a header-less write into the default-encrypted bucket is refused" FAIL "it succeeded: $W2ERR"
for k in ko/w1 ko/w2; do
  v=$(obj_versions pam-recordings "$k"); vrc=$?
  { [ $vrc = 0 ] && [ -z "$v" ]; } && record KO "sealed: nothing was stored for the refused key $k" PASS "listing complete and empty" || record KO "sealed: nothing was stored for the refused key $k" FAIL "rc=$vrc versions=$v"
done
v=$(obj_versions pam-recordings ko/pre); [ "$(printf '%s\n' "$v" | grep -c .)" = 1 ] && record KO "control: the same lookup finds the object written before the seal" PASS ok || record KO "control: the same lookup finds the earlier object" INSTR "got: $v"
sc=$(scan_marker)
[ "$sc" = 0 ] && record KO "sealed: no plaintext marker on any of the 4 volumes (planted control found one earlier)" PASS "files with the marker: $sc" || record KO "sealed: no plaintext marker on any volume" FAIL "files with the marker: $sc"

# ---- reads while sealed
get_sha ko/pre
if [ $RC = 0 ] && [ "$GOT" = "$KOSHA" ]; then record KO "sealed: reading an encrypted object returns the identical bytes" PASS "served without the key service"; record KO "what a read does while sealed" INFO "succeeds, identical bytes"
elif [ $RC != 0 ]; then record KO "sealed: reading an encrypted object returns an error, not wrong bytes" PASS "$(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-240)"; record KO "what a read does while sealed" INFO "error: $(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-240)"
else record KO "sealed: a read returned DIFFERENT bytes" FAIL "got ${GOT:0:16} want ${KOSHA:0:16}"; fi
as recorder s3api head-object --bucket pam-recordings --key ko/pre
record KO "what a HEAD does while sealed" INFO "rc=$RC $(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-200)"
record KO "store pods while sealed" INFO "ready $(K -n $NS get sts rustfs -o jsonpath='{.status.readyReplicas}') of 4; $(store_state)"
record KO "store log lines about the key service (last 4 of server 0, cut)" INFO "$(K -n $NS logs rustfs-0 -c rustfs --tail=300 2>&1 | grep -iE 'vault|kms|sealed|openbao|key' | tail -4 | cut -c1-220 | tr '\n' '|')"

# ---- the same probes again after 330 s sealed (a cache or a token that outlives the first seconds would show here)
log "KO: sleeping 330 s sealed"
sleep 330
as recorder s3api put-object --bucket pam-recordings --key ko/w3 --body /tmp/ko --server-side-encryption aws:kms --ssekms-key-id store-key
[ $RC != 0 ] && record KO "sealed for 330 s: an explicit SSE-KMS write is refused" PASS "$(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-200)" || record KO "sealed for 330 s: an explicit SSE-KMS write is refused" FAIL "it succeeded: $OUT"
as recorder s3api put-object --bucket pam-recordings --key ko/w4 --body /tmp/ko2
[ $RC != 0 ] && record KO "sealed for 330 s: a header-less write into the default-encrypted bucket is refused" PASS "$(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-200)" || record KO "sealed for 330 s: a header-less write is refused" FAIL "it succeeded: $OUT"
for k in ko/w3 ko/w4; do v=$(obj_versions pam-recordings "$k"); vrc=$?; { [ $vrc = 0 ] && [ -z "$v" ]; } && record KO "sealed for 330 s: nothing stored for $k" PASS ok || record KO "sealed for 330 s: nothing stored for $k" FAIL "rc=$vrc $v"; done
for k in ko/encc ko/pre ko/enc2; do
  get_sha $k
  if [ $RC = 0 ] && [ "$GOT" = "$KOSHA" ]; then record KO "sealed for 330 s: read of $k" INFO "served, identical bytes"
  elif [ $RC != 0 ]; then record KO "sealed for 330 s: read of $k" INFO "error: $(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-160)"
  else record KO "sealed for 330 s: a read of $k returned DIFFERENT bytes" FAIL "got ${GOT:0:16}"; fi
done
sc=$(scan_marker); [ "$sc" = 0 ] && record KO "sealed for 330 s: no plaintext marker on any volume" PASS "files: $sc" || record KO "sealed for 330 s: no plaintext marker on any volume" FAIL "files: $sc"

# ---- unseal without restarting the store
log "KO: unsealing"
for i in 0 1 2; do retry 180 unseal_pod openbao-$i "${SHARES[@]}" || fatal KO "unseal openbao-$i" "did not unseal"; done
for i in 0 1 2; do retry 120 unsealed openbao-$i || fatal KO "unsealed openbao-$i" "not unsealed"; done
retry 120 bao_a auth list || fatal KO "key service" "root token rejected after the unseal"
record KO "control: the key service is unsealed again" PASS "$((SECONDS - T_SEAL)) s sealed"
T_UN=$SECONDS; okw=0
while [ $((SECONDS - T_UN)) -lt 300 ]; do
  as recorder s3api put-object --bucket pam-recordings --key ko/post --body /tmp/ko --server-side-encryption aws:kms --ssekms-key-id store-key
  [ $RC = 0 ] && { okw=1; break; }; LASTERR=$(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-200); sleep 5
done
[ $okw = 1 ] && record KO "after the unseal an SSE-KMS write succeeds without restarting the store" PASS "after $((SECONDS - T_UN)) s" || record KO "after the unseal an SSE-KMS write succeeds without restarting the store" FAIL "still refused after 300 s: $LASTERR"
S1=$(store_state); [ "$S0" = "$S1" ] && record KO "the store pods were not restarted (same uids, same restart counts)" PASS "$S1" || record KO "the store pods were not restarted" FAIL "before: $S0 after: $S1"
get_sha_poll ko/post && record KO "after the unseal the new object reads back identical" PASS "first read rc=$FIRST_RC, readable after ${READ_SECS}s" || record KO "after the unseal the new object reads back identical" FAIL "first read rc=$FIRST_RC '$FIRST_ERR'; still failing after 300 s: $(printf '%s' "$OUT" | cut -c1-160)"
[ "$FIRST_RC" != 0 ] && record KO "reads right after the unseal and the first successful write" INFO "the first read failed ($FIRST_ERR) and succeeded ${READ_SECS}s later" || record KO "reads right after the unseal and the first successful write" INFO "the first read succeeded"
get_sha_poll ko/pre && record KO "after the unseal the object written before the seal reads back identical" PASS "first read rc=$FIRST_RC, readable after ${READ_SECS}s" || record KO "after the unseal the object written before the seal reads back identical" FAIL "first read rc=$FIRST_RC '$FIRST_ERR'; still failing after 300 s"
for k in ko/w1 ko/w2; do v=$(obj_versions pam-recordings "$k"); [ -z "$v" ] && record KO "the refused key $k still does not exist after the unseal" PASS ok || record KO "the refused key $k still does not exist after the unseal" FAIL "$v"; done
for k in ko/w1 ko/w3; do as recorder s3api put-object --bucket pam-recordings --key $k --body /tmp/ko --server-side-encryption aws:kms --ssekms-key-id store-key; [ $RC = 0 ] && record KO "after the unseal the refused key $k can be written" PASS ok || record KO "after the unseal the refused key $k can be written" FAIL "$OUT"; done
for k in ko/encc ko/enc2; do get_sha_poll $k && record KO "after the unseal $k (cold object / written after the key rotation) reads back identical" PASS "readable after ${READ_SECS}s" || record KO "after the unseal $k reads back identical" FAIL "first rc=$FIRST_RC '$FIRST_ERR'"; done
as recorder s3api put-object --bucket pam-recordings --key ko/w2 --body /tmp/ko2
[ $RC = 0 ] && record KO "after the unseal a header-less write into the default-encrypted bucket succeeds" PASS ok || record KO "after the unseal a header-less write into the default-encrypted bucket succeeds" FAIL "$OUT"
as recorder s3api head-object --bucket pam-recordings --key ko/w2; echo "$OUT" | grep -q '"aws:kms"' && record KO "and it is stored encrypted (aws:kms)" PASS ok || record KO "and it is stored encrypted (aws:kms)" FAIL "$OUT"
