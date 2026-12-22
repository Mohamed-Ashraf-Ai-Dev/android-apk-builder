#!/usr/bin/env bash
# THE CHECKS THAT CAN RUN BEFORE A MERGE, with no Android SDK and no build.
#
# This repository builds a phone app from an uploaded zip, and it is public. The failure that matters
# most here is not a broken build: it is a file that should never have been committed - a keystore, a
# password file, a build artifact, an uploaded project. None of those make the build fail, so nothing
# in the build pipeline would notice them.
#
# Four checks, each of which can fail:
#   1. every workflow file parses as YAML
#   2. every `run:` block in every workflow parses as shell
#   3. a release build with no signing block is REFUSED by tools/config.py (not signed with the
#      debug key, not silently downgraded)
#   4. no changed file outside the allowlist, and nothing that looks like a secret or an artifact
#
# usage: tools/check-repo-shape.sh [base-ref]      default: origin/main
set -uo pipefail
base=${1:-origin/main}
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root" || exit 2
fail=0
say() { printf '%s\n' "$*"; }
bad() { printf 'FAIL: %s\n' "$*"; fail=1; }

say "== 1. workflow YAML =="
python3 - <<'PY' || fail=1
import glob, sys
try:
    import yaml
except ImportError:
    print("PyYAML is not installed; this check cannot run and therefore fails"); sys.exit(1)
bad = 0
for path in sorted(glob.glob('.github/workflows/*.yml') + glob.glob('.github/workflows/*.yaml')):
    try:
        doc = yaml.safe_load(open(path))
    except Exception as exc:
        print("FAIL: %s does not parse: %s" % (path, exc)); bad = 1; continue
    if not isinstance(doc, dict) or 'jobs' not in doc:
        print("FAIL: %s has no jobs: mapping" % path); bad = 1; continue
    print("ok: %s" % path)
sys.exit(bad)
PY

say "== 2. every run: block is valid shell =="
python3 - <<'PY' || fail=1
import glob, subprocess, sys, tempfile, yaml
bad = 0
for path in sorted(glob.glob('.github/workflows/*.yml')):
    doc = yaml.safe_load(open(path)) or {}
    for job_name, job in (doc.get('jobs') or {}).items():
        for i, step in enumerate(job.get('steps') or []):
            run = step.get('run')
            if not run:
                continue
            with tempfile.NamedTemporaryFile('w', suffix='.sh', delete=False) as fh:
                fh.write(run); tmp = fh.name
            r = subprocess.run(['bash', '-n', tmp], capture_output=True, text=True)
            if r.returncode != 0:
                print("FAIL: %s job=%s step=%s: %s" % (path, job_name, step.get('name') or i, r.stderr.strip()))
                bad = 1
        print("ok: %s job=%s" % (path, job_name))
sys.exit(bad)
PY

say "== 3. a release build with no signing block is refused =="
tmp=$(mktemp -d)
mkdir -p "$tmp/proj"
printf '{"build_type": "release"}\n' > "$tmp/proj/build_config.json"
out=$(python3 tools/config.py --project "$tmp/proj" --work "$tmp/work" 2>&1)
rc=$?
if [ "$rc" -eq 0 ]; then
  bad "config.py accepted a release build with no signing block (exit 0): $out"
elif ! printf '%s' "$out" | grep -q 'no "signing" block'; then
  bad "config.py failed, but not for the signing reason: $out"
else
  say "ok: refused, and said why"
fi
rm -rf "$tmp"

say "== 4. no file outside the allowlist =="
if git rev-parse --verify -q "$base" >/dev/null 2>&1; then
  changed=$(git diff --name-only "$base"...HEAD 2>/dev/null || true)
else
  changed=$(git diff --name-only HEAD~1 2>/dev/null || true)
  say "(no $base to diff against; checking the last commit instead)"
fi
[ -z "$changed" ] && say "(no changed files)"
allow='^(\.github/workflows/[^/]+\.ya?ml|README\.md|docs/.*|tools/[^/]+\.(sh|py)|sample/.*|sample-kotlin/.*|signing/debug\.keystore|\.gitignore)$'
while IFS= read -r f; do
  [ -z "$f" ] && continue
  case "$f" in
    *.jks|*.keystore|*.p12|*.pfx)
      [ "$f" = "signing/debug.keystore" ] || bad "$f looks like a signing key; the only keystore allowed in this repository is the public debug one at signing/debug.keystore" ;;
    *.pyc|__pycache__/*|*.apk|*.aab|*.apks|*.zip|*.log|*.env|*.pem|*.key)
      bad "$f is a build artifact or a secret-shaped file and does not belong in a commit" ;;
    *)
      printf '%s' "$f" | grep -Eq "$allow" || bad "$f is outside the allowlist (workflows, README, docs/, tools/*.sh|*.py, sample/, sample-kotlin/, signing/debug.keystore, .gitignore)" ;;
  esac
done <<EOF
$changed
EOF
[ "$fail" -eq 0 ] && say "== ALL CHECKS PASSED ==" || say "== CHECKS FAILED =="
exit "$fail"
