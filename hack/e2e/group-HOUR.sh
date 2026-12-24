# HOUR: the login to the key service with its real lifetime (15 min, at most 1 h), across the maximum. Sourced by hack/e2e.sh when E2E_ONLY=HOUR.
# Encrypted writes, one after the other, from the start until 5 minutes after the last server's first login has reached its maximum. Nothing
# is shortened and nothing is restarted, so this shows what an installation really does once an hour.
sec "HOUR: encrypted writes across the one-hour maximum of the key-service login"
. "$here/hack/e2e/lib-login.sh"
r=$(bao_a read -format=json auth/kubernetes/role/consumer-rustfs 2>/dev/null) || fatal HOUR "role" "cannot read the consumer role"
got=$(echo "$r" | jq -r '"\(.data.token_ttl) \(.data.token_max_ttl) \(.data.token_period // 0)"')
[ "$got" = "900 3600 0" ] && record HOUR "control: the role has a TTL of 15 min and a maximum of 1 h, no period" PASS "$got" || fatal HOUR "role" "expected 900 3600 0, got $got"
[ "$(K -n $NS get sts rustfs -o json | jq -r '.spec.template.spec.containers[]|select(.name=="rustfs").env[]|select(.name=="RUSTFS_KMS_TIMEOUT_SECS").value')" = 5 ] && record HOUR "control: the store runs with a key-service timeout of 5 s" PASS ok || fatal HOUR "timeout" "not 5"
consumer_tokens 0 > "$WORK/h1.txt"; n1=$(wc -l < "$WORK/h1.txt" | tr -d ' ')
[ "$n1" -ge 4 ] && record HOUR "control: the first logins of the servers" PASS "$n1 logins" || fatal HOUR "logins" "only $n1 found"
last=$(awk '{print $2}' "$WORK/h1.txt" | sort -n | tail -1); S0=$(store_state)
end=$((last + 3600 + 300)); log "HOUR: writing to every server for $(( (end - $(date +%s)) / 60 )) minutes"
server_loops hour "$end"
count_alive "$WORK/h1.txt"
{ [ $alive = 0 ] && [ $checked = $n1 ]; } && record HOUR "control: all $n1 first logins have reached their end" PASS "lookup by accessor fails" || record HOUR "control: all first logins have reached their end" INSTR "$alive of $checked still valid, $n1 expected"
for i in 0 1 2 3; do
  ok=$(count ok "$WORK/s$i.txt"); bad=$(count bad "$WORK/s$i.txt"); lb=$(longest_bad "$WORK/s$i.txt"); t=$(awk -v e="$end" '$1>e-120 && $2=="ok"{n++} END{print n+0}' "$WORK/s$i.txt"); w=$(awk -v e="$end" '{l=$1} END{print (l>=e-30)?1:0}' "$WORK/s$i.txt")
  [ "$w" = 1 ] || { record HOUR "control: the writes to rustfs-$i ran until the end" INSTR "they stopped early"; continue; }
  { [ $ok -ge 1000 ] && [ $lb -le 10 ] && [ $t -ge 20 ]; } && record HOUR "rustfs-$i: across the one-hour maximum the pause stays within 10 s and it accepts writes afterwards" PASS "$bad of $((ok+bad)) writes refused, longest pause $lb s" || record HOUR "rustfs-$i: across the one-hour maximum the pause stays within 10 s" FAIL "ok=$ok bad=$bad, longest $lb s, ok in the last 2 minutes: $t"
done
record HOUR "first logins after a fresh install" INFO "$(login_spread "$WORK/h1.txt")"
record HOUR "do the pauses of the servers fall together" INFO "$(overlap)"
[ "$S0" = "$(store_state)" ] && record HOUR "the store pods were not restarted" PASS "$S0" || record HOUR "the store pods were not restarted" FAIL "$S0"
