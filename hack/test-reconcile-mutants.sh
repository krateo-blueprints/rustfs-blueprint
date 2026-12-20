#!/bin/sh
# Mutation check for hack/test-reconcile.sh: each mutant removes one guard of reconcile.sh; the unit test must go red.
# A mutation that did not change the script is an instrument failure, not a pass.
set -u
here=$(cd "$(dirname "$0")/.." && pwd)
src=$here/helm/rustfs/files/reconcile.sh
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fail=0
mutant() { # NAME SED-EXPRESSION
  sed "$2" "$src" > "$T/$1.sh"
  if cmp -s "$src" "$T/$1.sh"; then echo "  INSTR mutant $1 did not change the script"; fail=1; return; fi
  if sh "$here/hack/test-reconcile.sh" "$T/$1.sh" >"$T/$1.out" 2>&1; then echo "  FAIL mutant $1 survived (the test stayed green)"; fail=1
  else echo "  ok   mutant $1 killed ($(grep -c 'FAIL' "$T/$1.out") failing checks)"; fi
}
mutant no-shorten-guard 's/\[ "\$have" -gt "\$want" \]/false/; s/\[ "\$have" -lt "\$want" \]/[ "$have" -ne "$want" ]/'
mutant no-mode-guard 's/\[ "\$cmode" != "\$mode" \]/false/'
mutant key-drift-overwrites 's/this job never overwrites it; nothing changed"; fail=1; continue/overwriting"; "$RC" bucket encryption set "s\/$name" --mode sse-kms --key-id "$key" >\/dev\/null 2>\&1/'
mutant key-drift-ignored 's/\[ "\$ekey" = "\$key" \]/true/'
exit $fail
