#!/usr/bin/env bash
# THE RED-PROOF FOR tools/check-cleanup.sh: the four things the guard refuses, each refused here.
#
# A guard nobody has watched fail is not a guard. A pattern with a typo, a file path that moved, a
# check that stopped reading the line it names - every one of those prints "ok" for the same reason a
# correct guard does, and the difference is invisible until someone relies on it. So this script takes
# the guard's subject, applies each of the four mutations the guard promises to catch, hands the
# mutated copy to the guard, and requires the guard to FAIL and to name the line it caught.
#
# It runs the guard on the untouched file first, as a control. Without that, a guard that refuses
# everything would pass all four cases below for the wrong reason, and this script would be a
# certificate for a guard that rejects the repository it is supposed to protect.
#
# Each case prints the guard's own output, so a CI log shows the guard failing four times rather than
# one green line claiming it did. If a mutation stops being caught, this script goes red: that is the
# direction the failure has to point, because the thing that goes wrong is the guard getting weaker.
#
# usage: tools/check-cleanup-red.sh
set -uo pipefail
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root" || exit 2
guard=tools/check-cleanup.sh
src=.github/workflows/cleanup.yml
fail=0
say() { printf '%s\n' "$*"; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# 0. THE CONTROL. The file as committed must pass, and it must pass for its own reasons: the four
#    cases below are only evidence of a working guard when the unmutated file comes out clean.
say "== control: the committed file passes the guard =="
if bash "$guard" "$src" >"$tmp/control.out" 2>&1; then
  say "ok: $(grep -c '^ok:' "$tmp/control.out") checks passed, guard exited 0"
else
  say "FAIL: the control did not pass, so a red below would prove nothing about the guard"
  sed 's/^/    /' "$tmp/control.out"
  fail=1
fi

# check_case <what the mutation is> <the sentence the guard must print>
check_case() {
  what=$1
  want=$2
  say "== $what =="
  if bash "$guard" "$tmp/mutated.yml" >"$tmp/case.out" 2>&1; then
    say "FAIL: the guard PASSED a file containing $what; it must refuse it"
    fail=1
    return
  fi
  if ! grep -qF -- "$want" "$tmp/case.out"; then
    say "FAIL: the guard failed, but not with '$want'; the mutation was caught by something else or by a parse error"
    sed 's/^/    /' "$tmp/case.out"
    fail=1
    return
  fi
  say "ok: refused, and named it: $(grep -F -- "$want" "$tmp/case.out" | head -1)"
  sed 's/^/    /' "$tmp/case.out"
}

# mutate <python body>: copy the file, let the body edit it, and leave it at $tmp/mutated.yml
mutate() {
  cp "$src" "$tmp/mutated.yml"
  python3 - "$tmp/mutated.yml" <<PY
import sys
p = sys.argv[1]
t = open(p).read()
$1
open(p, 'w').write(t)
PY
  [ $? -eq 0 ] || { say "FAIL: the mutation could not be applied, so the case below proves nothing"; fail=1; }
}

# 1. A FORCE PUSH, inside the run block where it would actually execute.
mutate 'a = "          set -euo pipefail\n"
assert a in t, "anchor for the run block is missing"
t = t.replace(a, a + "          git push --force origin main\n", 1)'
check_case "a force push" "git push --force origin main"

# 2. A BRANCH DELETION, the other half of the same rule and a different pattern.
mutate 'a = "          set -euo pipefail\n"
assert a in t, "anchor for the run block is missing"
t = t.replace(a, a + "          git branch -D throwaway\n", 1)'
check_case "a branch deletion" "git branch -D throwaway"

# 3. WRITE ACCESS TO THE CONTENTS. Not a command that runs: a permission that makes every command
#    after it able to do the other three, which is why the guard refuses the request itself.
mutate 'a = "  contents: read\n"
assert a in t, "anchor for the permissions block is missing"
t = t.replace(a, "  contents: write\n", 1)'
check_case "write access to the contents" "asks for write access to the repository contents"

# 4. A CLAIM THAT THE KEY IS ERASED. This one is a false statement rather than a dangerous operation,
#    so the evidence for it is that the guard refuses a comment that asserts something no rewrite can
#    deliver. It is the case a reader six months from now is most likely to believe.
mutate 't = "# this job erases the signing key from every clone\n" + t'
check_case "a claim that the signing key is erased" "claims a key is erased"

if [ "$fail" -eq 0 ]; then
  say "== CLEANUP GUARD RED-PROOF PASSED: four mutations, four refusals =="
else
  say "== CLEANUP GUARD RED-PROOF FAILED =="
fi
exit "$fail"
