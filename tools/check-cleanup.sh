#!/usr/bin/env bash
# THE GUARD ON THE CLEANUP JOB: it may tidy up, and it may do nothing else.
#
# .github/workflows/cleanup.yml deletes workflow runs and artifacts. That is tidying up. What it must
# never become, by accident or by a later edit, is a job that rewrites history, deletes a branch,
# force-pushes, or asks for write access to the repository contents - and it must never be described
# as removing a signing key from anywhere, because a rewrite cannot reach a clone someone already
# made. A person reading cleanup.yml in six months is the person most likely to believe it erases
# more than it does, so the file's own promises are checked here.
#
# This checks the FILE, not a run. The thing being refused is cleanup.yml containing a force push or
# a branch deletion or contents: write, whoever wrote it and whether or not it ever runs.
#
# Each check can fail, and each has been seen failing:
#   1. cleanup.yml exists and parses as YAML
#   2. no history rewrite, no force push, no branch deletion in an executable line
#   3. no write access to the repository contents
#   4. it still deletes old artifacts and old runs, and skips a run that has not completed
#   5. no claim, in the file or in this repository's cleanup description, that a key is erased
#
# usage: tools/check-cleanup.sh [workflow-file]      default: .github/workflows/cleanup.yml
set -uo pipefail
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root" || exit 2
fail=0
say() { printf '%s\n' "$*"; }
bad() { printf 'FAIL: %s\n' "$*"; fail=1; }

# THE FILE IS AN ARGUMENT SO THE RED-PROOF CAN HAND THIS GUARD A MUTATED COPY. Defaulting to the
# committed path keeps every caller that existed before this line working, and the red-proof is
# the only caller that passes anything: a guard that can only read one hardcoded path can only be
# proved against that path, which is the same as not being proved at all.
wf=${1:-.github/workflows/cleanup.yml}

say "== 1. $wf parses =="
python3 - "$wf" <<'PY' || fail=1
import sys, yaml
path = sys.argv[1]
try:
    doc = yaml.safe_load(open(path))
except FileNotFoundError:
    print("FAIL: %s is missing; this guard has nothing to check and therefore fails" % path); sys.exit(1)
except Exception as exc:
    print("FAIL: %s does not parse: %s" % (path, exc)); sys.exit(1)
if not isinstance(doc, dict) or 'jobs' not in doc:
    print("FAIL: %s has no jobs: mapping" % path); sys.exit(1)
print("ok: %s has jobs: %s" % (path, ", ".join(doc['jobs'])))
PY

say "== 2. no history rewrite, force push or branch deletion =="
python3 - "$wf" <<'PY' || fail=1
import re, sys
path = sys.argv[1]
code = [l.strip() for l in open(path).read().splitlines() if l.strip() and not l.strip().startswith('#')]
rules = [
    (r'filter-repo|filter-branch', 'a history rewrite'),
    (r'commit\s+--amend', 'a history rewrite'),
    (r'git\s+push[^\n]*(--force\b|--force-with-lease|-f\b|--delete)', 'a force push or a branch deletion'),
    (r'DELETE[^\n]*refs/heads/', 'a branch deletion'),
    (r'branches/[^\n]*-X\s*DELETE', 'a branch deletion'),
    (r'git\s+branch\s+(-D|-d\b|--delete)', 'a branch deletion'),
]
bad = 0
for pattern, what in rules:
    for line in code:
        if re.search(pattern, line):
            print("FAIL: %s contains %s: %s" % (path, what, line)); bad = 1
if not bad:
    print("ok: no history rewrite, no force push, no branch deletion")
sys.exit(bad)
PY

say "== 3. no write access to the repository contents =="
python3 - "$wf" <<'PY' || fail=1
import re, sys
path = sys.argv[1]
code = [l.strip() for l in open(path).read().splitlines() if l.strip() and not l.strip().startswith('#')]
bad = 0
for line in code:
    if re.search(r'contents:\s*write', line):
        print("FAIL: %s asks for write access to the repository contents: %s" % (path, line)); bad = 1
if not bad:
    print("ok: contents stays read-only")
sys.exit(bad)
PY

say "== 4. it still deletes old artifacts and old runs, and skips an unfinished run =="
python3 - "$wf" <<'PY' || fail=1
import json, re, subprocess, sys, tempfile, os
import yaml
path = sys.argv[1]
doc = yaml.safe_load(open(path))
script = "\n".join(step.get('run') or '' for job in doc['jobs'].values() for step in (job.get('steps') or []))
bad = 0
for pattern, what in ((r'actions/artifacts', 'artifact'), (r'actions/runs', 'run')):
    if not any(re.search(r'-X\s*DELETE', l) and re.search(pattern, l) for l in script.splitlines()):
        print("FAIL: %s never deletes an old %s; a cleanup job that deletes nothing is not a cleanup job" % (path, what)); bad = 1

# The filter is the part that can do damage: it must keep a fresh run and an unfinished one.
selector = [l for l in script.splitlines() if 'select(' in l and 'workflow_runs' in l]
if not selector:
    print("FAIL: %s has no run selector to exercise" % path); bad = 1
else:
    raw = selector[0].split('--jq', 1)[1].strip().rstrip(')').strip()
    if raw.startswith('"') and raw.endswith('"'):
        raw = raw[1:-1]
    expr = raw.replace('\\"', '"').replace("$cutoff", "2026-11-22T00:00:00Z")
    rows = [
        {"id": 1, "created_at": "2026-01-01T00:00:00Z", "status": "completed"},
        {"id": 2, "created_at": "2026-12-22T00:00:00Z", "status": "completed"},
        {"id": 3, "created_at": "2026-01-02T00:00:00Z", "status": "in_progress"},
    ]
    with tempfile.NamedTemporaryFile('w', suffix='.json', delete=False) as fh:
        json.dump({"workflow_runs": rows}, fh); payload = fh.name
    r = subprocess.run(['jq', '-r', expr, payload], capture_output=True, text=True)
    os.unlink(payload)
    picked = [l.split()[0] for l in r.stdout.splitlines() if l.strip()]
    if r.returncode != 0:
        print("FAIL: the selector does not run: %s" % r.stderr.strip()); bad = 1
    elif picked != ['1']:
        print("FAIL: the selector picked %s from an old completed run, a fresh run and an unfinished run; it must pick only the old completed one" % (picked or 'nothing')); bad = 1
    else:
        print("ok: selector picks the old completed run, skips the fresh one and the unfinished one")
sys.exit(bad)
PY

say "== 5. no claim that a key is erased =="
python3 - "$wf" <<'PY' || fail=1
import re, sys
path = sys.argv[1]
text = open(path).read()
bad = 0
claims = [
    r'erase[sd]?\s+(the\s+|a\s+)?(signing\s+)?key',
    r'remove[sd]?\s+(the\s+|a\s+)?(signing\s+)?key\s+from',
    r'wipe[sd]?\s+(the\s+)?key',
    r'key\s+is\s+(gone|erased|removed)',
]
for pattern in claims:
    for line in text.splitlines():
        if re.search(pattern, line, re.I) and not re.search(r'\bnot\b|cannot|never|no job', line, re.I):
            print("FAIL: %s claims a key is erased, which no rewrite can deliver: %s" % (path, line.strip())); bad = 1
if not bad:
    print("ok: nothing claims a key is erased")
sys.exit(bad)
PY

[ "$fail" -eq 0 ] && say "== CLEANUP GUARD PASSED ==" || say "== CLEANUP GUARD FAILED =="
exit "$fail"
