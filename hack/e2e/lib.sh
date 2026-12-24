# Shared helpers for hack/e2e.sh. bash 3.2 compatible (macOS).
# Verdicts: PASS, FAIL (the system under test did something other than expected), INSTR (the instrument failed:
# a result that could not be obtained is never read as a pass), INFO (measured, no expectation).
umask 077
RESULTS=${RESULTS:?}
LOG=${LOG:?}
scrub() { sed -E 's/(hvs|hvb|hvr)\.[A-Za-z0-9_-]{20,}/<token>/g; s/(^|[^A-Za-z0-9])s\.[A-Za-z0-9]{24}([^A-Za-z0-9]|$)/\1<token>\2/g'; }
log() { echo "[e2e $(date -u +%T)] $*" | scrub | tee -a "$LOG"; }
sec() { log; log "=== $*"; }
record() { # CHECK NAME VERDICT detail
  local d; d=$(printf '%s' "$4" | tr '\n\t' '  ')
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$d" >> "$RESULTS"
  log "  [$3] $1 / $2 :: $(printf '%s' "$d" | cut -c1-240)"
}
# expect CHECK NAME ok(0/1) detail
expect() { if [ "$3" = 1 ]; then record "$1" "$2" PASS "$4"; else record "$1" "$2" FAIL "$4"; fi; }
retry() { local t=$1; shift; local end=$((SECONDS + t)); until "$@" >/dev/null 2>&1; do [ $SECONDS -ge $end ] && return 1; sleep 3; done; }
summary() {
  local rc=${1:-0} ov=PASS c p f i v
  sec "SUMMARY"
  if [ "$rc" != 0 ] && [ "${DONE:-0}" != 1 ]; then printf '%s\t%s\t%s\t%s\n' run "script completed" INSTR "script aborted with exit $rc before completion" >> "$RESULTS"; fi
  for c in $(cut -f1 "$RESULTS" | sort -u); do
    p=$(awk -F'\t' -v c="$c" '$1==c&&$3=="PASS"' "$RESULTS" | wc -l | tr -d ' ')
    f=$(awk -F'\t' -v c="$c" '$1==c&&$3=="FAIL"' "$RESULTS" | wc -l | tr -d ' ')
    i=$(awk -F'\t' -v c="$c" '$1==c&&$3=="INSTR"' "$RESULTS" | wc -l | tr -d ' ')
    if [ "$i" -gt 0 ]; then v="INSTRUMENT FAILURE"; elif [ "$f" -gt 0 ]; then v=FAIL; else v=PASS; fi
    log "$c: $v (pass=$p fail=$f instrument=$i)"
    case $v in "INSTRUMENT FAILURE") ov="INSTRUMENT FAILURE";; FAIL) [ "$ov" = PASS ] && ov=FAIL;; esac
  done
  [ -s "$RESULTS" ] || ov="INSTRUMENT FAILURE"
  log "OVERALL: $ov"
  log "records with FAIL or INSTR:"; awk -F'\t' '$3=="INSTR"||$3=="FAIL"{printf "  [%s] %s / %s :: %s\n",$3,$1,$2,substr($4,1,300)}' "$RESULTS" | scrub | tee -a "$LOG"
  log "INFO records:"; awk -F'\t' '$3=="INFO"{printf "  %s / %s :: %s\n",$1,$2,substr($4,1,300)}' "$RESULTS" | scrub | tee -a "$LOG"
  OVERALL=$ov
}
