# TTL: the key-service login token is short-lived. Sourced by hack/e2e.sh when E2E_ONLY=TTL (own cluster and install).
# The store logs in to OpenBao with Kubernetes auth. The consumer role is changed to a 60 s token TTL and a 90 s maximum TTL (so
# a renewal alone cannot keep a token alive past 90 s), the store pods are restarted once to take fresh short-lived tokens, and
# then, WITHOUT another restart, an encrypted object is written well after the first tokens have expired: the store has to log
# in again by itself. Controls: OpenBao shows the first tokens as expired, and a new token exists afterwards.
sec "TTL: a store whose key-service token has expired logs in again"
ROLE=auth/kubernetes/role/consumer-rustfs
r=$(bao_a read -format=json $ROLE 2>/dev/null) || fatal TTL "role" "cannot read $ROLE"
record TTL "the consumer role before the change" INFO "ttl=$(echo "$r" | jq -r '.data.token_ttl') max_ttl=$(echo "$r" | jq -r '.data.token_max_ttl') period=$(echo "$r" | jq -r '.data.token_period // 0') policies=$(echo "$r" | jq -r '(.data.token_policies // .data.policies) | join(",")')"
args=("bound_service_account_names=$(echo "$r" | jq -r '.data.bound_service_account_names | join(",")')"
      "bound_service_account_namespaces=$(echo "$r" | jq -r '.data.bound_service_account_namespaces | join(",")')"
      "token_policies=$(echo "$r" | jq -r '(.data.token_policies // .data.policies) | join(",")')"
      token_ttl=60s token_max_ttl=90s)
[ "$(echo "$r" | jq -r '.data.token_period // 0')" != 0 ] && args+=(token_period=0)
aud=$(echo "$r" | jq -r '.data.audience // empty'); [ -n "$aud" ] && args+=("audience=$aud")
bao_a write $ROLE "${args[@]}" >/dev/null 2>&1 || fatal TTL "role write" "cannot update the role"
r2=$(bao_a read -format=json $ROLE)
{ [ "$(echo "$r2" | jq -r '.data.token_ttl')" = 60 ] && [ "$(echo "$r2" | jq -r '.data.token_max_ttl')" = 90 ] && [ "$(echo "$r2" | jq -r '.data.token_period // 0')" = 0 ]; } && record TTL "control: the role now has a 60 s TTL and a 90 s max TTL (no period)" PASS "bound names/namespaces/policies kept: $(echo "$r2" | jq -r '[.data.bound_service_account_names[], .data.bound_service_account_namespaces[]] | join(",")')" || fatal TTL "role" "the role does not carry the short TTL: $(echo "$r2" | jq -c '.data | {token_ttl, token_max_ttl, token_period}')"

# fresh logins with the short TTL: one restart of the set
T_RESTART=$(date +%s)
K -n $NS rollout restart sts/rustfs >/dev/null 2>&1
sleep 5; wait_ready 600s && record TTL "the store restarted once and is Ready (fresh short-lived logins)" PASS ok || fatal TTL "restart" "not Ready: $(K -n $NS get pods | tail -5)"
store_state() { K -n $NS get pods -l app.kubernetes.io/name=rustfs -o jsonpath='{range .items[*]}{.metadata.name}={.metadata.uid}/{.status.containerStatuses[0].restartCount} {end}'; }
consumer_tokens() { # "accessor creation_epoch ttl" per line: tokens with the consumer policy created at or after epoch $1 (older, long-lived tokens are not counted)
  local acc
  for acc in $(bao_a list -format=json auth/token/accessors 2>/dev/null | jq -r '.[]' 2>/dev/null); do
    bao_a token lookup -accessor -format=json "$acc" 2>/dev/null | jq -r --arg a "$acc" --argjson since "$1" 'select((.data.policies|index("consumer-rustfs")) != null and .data.creation_time >= $since) | "\($a) \(.data.creation_time) \(.data.ttl)"' 2>/dev/null
  done
}
count_alive() { # file from consumer_tokens; sets alive and checked. </dev/null: kubectl exec -i would read the rest of the list
  local acc rest; alive=0; checked=0
  while read -r acc rest; do checked=$((checked+1)); bao_a token lookup -accessor -format=json "$acc" </dev/null >/dev/null 2>&1 && alive=$((alive+1)); done < "$1"; }
as recorder s3api put-object --bucket pam-recordings --key ttl/first --body /etc/hostname --server-side-encryption aws:kms --ssekms-key-id store-key
[ $RC = 0 ] && record TTL "an encrypted write right after the restart succeeds" PASS ok || fatal TTL "first write" "$OUT"
consumer_tokens "$T_RESTART" > "$WORK/ttl-t1.txt"
n1=$(wc -l < "$WORK/ttl-t1.txt" | tr -d ' ')
[ "$n1" -ge 1 ] && [ "$(awk '$3 > 60' "$WORK/ttl-t1.txt" | wc -l | tr -d ' ')" = 0 ] && record TTL "control: OpenBao holds $n1 consumer token(s) issued since the restart, each with at most 60 s left" PASS "largest remaining TTL: $(awk '{print $3}' "$WORK/ttl-t1.txt" | sort -n | tail -1)s" || fatal TTL "tokens" "no consumer token found in OpenBao"
S0=$(store_state)

# well past the 90 s maximum
log "TTL: sleeping 160 s so that the first tokens are past their maximum TTL"
sleep 160
count_alive "$WORK/ttl-t1.txt"
{ [ $alive = 0 ] && [ $checked = $n1 ]; } && record TTL "control: all $n1 first tokens are expired in OpenBao (lookup by accessor fails)" PASS "after 160 s, max TTL 90 s" || record TTL "control: the first tokens are expired in OpenBao" INSTR "$alive of $checked checked still valid, expected 0 of $n1"

# One encrypted write after the other for $2 s, client retries off. Per line: epoch, ok or bad. Which server answers is up to the Service.
write_loop() { # key prefix, seconds
  K -n "$(ns_of recorder)" exec c-recorder -- env AWS_MAX_ATTEMPTS=1 sh -c 'end=$(($(date +%s)+$2)); n=0; while [ $(date +%s) -lt $end ]; do n=$((n+1)); if aws s3api put-object --bucket pam-recordings --key "$1/$n" --body /etc/hostname --server-side-encryption aws:kms --ssekms-key-id store-key >/dev/null 2>&1; then r=ok; else r=bad; fi; echo "$(date +%s) $r"; done' sh "$1" "$2"
}
count() { awk -v r="$1" '$2==r{n++} END{print n+0}' "$2"; }
longest_bad() { awk '$2=="bad"{if(!b)b=$1; d=$1-b; if(d>m)m=d} $2=="ok"{b=0} END{print m+0}' "$1"; } # seconds from the first to the last refused write in a row

# A login that reaches its maximum lifetime. RustFS renews at half the remaining lifetime and refuses a login with less than its
# timeout (30 s) left. The key service cuts each renewal at the maximum, so before the end of every cycle the store refuses
# encrypted requests for a moment, until the renewal fails and it logs in again. Measured here, not hidden; it has to end by itself.
write_loop ttl/max 240 > "$WORK/ttl-max.txt" 2>/dev/null
ok=$(count ok "$WORK/ttl-max.txt"); bad=$(count bad "$WORK/ttl-max.txt")
record TTL "KNOWN LIMIT, logins with a maximum lifetime of 90 s: encrypted writes refused" INFO "$bad of $((ok+bad)) writes in 240 s, longest time in a row $(longest_bad "$WORK/ttl-max.txt") s"
{ [ $ok -ge 20 ] && [ "$(longest_bad "$WORK/ttl-max.txt")" -le 60 ]; } && record TTL "after each expiry encrypted writes work again by themselves within 60 s" PASS "$ok writes ok" || record TTL "after each expiry encrypted writes work again by themselves within 60 s" FAIL "ok=$ok bad=$bad, $(longest_bad "$WORK/ttl-max.txt") s"
consumer_tokens "$((T_RESTART + 91))" > "$WORK/ttl-t2.txt"
new=$(wc -l < "$WORK/ttl-t2.txt" | tr -d ' ')
[ $new -ge 1 ] && record TTL "the store logged in again by itself: $new token(s) in OpenBao issued after the first ones had expired" PASS "no restart" || record TTL "the store logged in again by itself" FAIL "no new consumer token"
S1=$(store_state); [ "$S0" = "$S1" ] && record TTL "the store pods were not restarted during the test (same uids and restart counts)" PASS "$S1" || record TTL "the store pods were not restarted during the test" FAIL "before: $S0 after: $S1"
record TTL "store log lines about the login (last 3, cut)" INFO "$(K -n $NS logs rustfs-0 -c rustfs --tail=500 2>&1 | grep -iE 'login|token|vault' | tail -3 | cut -c1-200 | tr '\n' '|')"

# The same maximum lifetime, but a key-service timeout of 5 s instead of 30 s: the store then refuses a login only for its last 5 s.
# This needs no change to the key service. Measured, with a bound; the periodic login below is the setting without any pause.
K -n $NS set env sts/rustfs -c rustfs RUSTFS_KMS_TIMEOUT_SECS=5 >/dev/null 2>&1 || fatal TTL "short timeout" "cannot set the variable"
sleep 5; wait_ready 600s || fatal TTL "restart" "not Ready with the short timeout"
sleep 100; write_loop ttl/short 240 > "$WORK/ttl-short.txt" 2>/dev/null
ok=$(count ok "$WORK/ttl-short.txt"); bad=$(count bad "$WORK/ttl-short.txt"); lb=$(longest_bad "$WORK/ttl-short.txt")
{ [ $ok -ge 20 ] && [ $lb -le 10 ]; } && record TTL "with a key-service timeout of 5 s the pause stays within 10 s" PASS "$bad of $((ok+bad)) writes refused in 240 s, longest time in a row $lb s" || record TTL "with a key-service timeout of 5 s the pause stays within 10 s" FAIL "ok=$ok bad=$bad, $lb s"
K -n $NS set env sts/rustfs -c rustfs RUSTFS_KMS_TIMEOUT_SECS- >/dev/null 2>&1

# The setting for a store that must not pause: a periodic login has no maximum lifetime, so every renewal gives the full period.
pargs=(); for a in "${args[@]}"; do case "$a" in token_ttl=*|token_max_ttl=*|token_period=*) ;; *) pargs+=("$a");; esac; done
bao_a write $ROLE "${pargs[@]}" token_ttl=0 token_max_ttl=0 token_period=120s >/dev/null 2>&1 || fatal TTL "periodic role" "cannot update the role"
[ "$(bao_a read -format=json $ROLE | jq -r '"\(.data.token_period) \(.data.token_max_ttl)"')" = "120 0" ] && record TTL "control: the role now has a period of 120 s and no maximum" PASS ok || fatal TTL "periodic role" "not as written"
T_PER=$(date +%s); K -n $NS rollout restart sts/rustfs >/dev/null 2>&1; sleep 5; wait_ready 600s || fatal TTL "restart" "not Ready with the periodic role"
S2=$(store_state); consumer_tokens "$T_PER" > "$WORK/ttl-p.txt"; np=$(wc -l < "$WORK/ttl-p.txt" | tr -d ' ')
write_loop ttl/period 360 > "$WORK/ttl-period.txt" 2>/dev/null
ok=$(count ok "$WORK/ttl-period.txt"); bad=$(count bad "$WORK/ttl-period.txt")
count_alive "$WORK/ttl-p.txt"
{ [ $np -ge 4 ] && [ $checked = $np ] && [ $alive = $np ]; } && record TTL "control: the $np periodic logins are still the same after 360 s, three times their period" PASS "renewed, not replaced" || record TTL "control: the periodic logins live on" INSTR "$alive of $checked checked, expected $np"
{ [ $ok -ge 60 ] && [ $bad = 0 ]; } && record TTL "with periodic logins no encrypted write is refused in 360 s" PASS "$ok writes, 0 refused" || record TTL "with periodic logins no encrypted write is refused in 360 s" FAIL "ok=$ok bad=$bad, longest $(longest_bad "$WORK/ttl-period.txt") s"
[ "$S2" = "$(store_state)" ] && record TTL "the store pods were not restarted with the periodic logins" PASS "$S2" || record TTL "the store pods were not restarted with the periodic logins" FAIL "$S2"
