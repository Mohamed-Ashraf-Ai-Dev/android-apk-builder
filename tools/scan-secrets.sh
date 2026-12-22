#!/usr/bin/env bash
# scan-secrets.sh - refuse to push a tree that contains a credential or
# personal data. Run before every push, and by CI on every push.
#
#   bash tools/scan-secrets.sh
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

patterns=(
  'ghp_[A-Za-z0-9]{36}'
  'github_pat_[A-Za-z0-9_]{20,}'
  'gho_[A-Za-z0-9]{36}'
  'ghs_[A-Za-z0-9]{36}'
  'AKIA[0-9A-Z]{16}'
  'ASIA[0-9A-Z]{16}'
  'xox[baprs]-[A-Za-z0-9-]{10,}'
  'AIza[0-9A-Za-z_-]{35}'
  'sk-[A-Za-z0-9]{20,}'
  '-----BEGIN [A-Z ]*PRIVATE KEY-----'
  '(password|passwd|secret|token|api[_-]?key)[[:space:]]*[=:][[:space:]]*["'"'"']?[A-Za-z0-9/+_.-]{12,}'
  'mohamedashrafaidev@gmail\.com'
  'moashraf\.busy@gmail\.com'
  '\+201043303798'
  '1043303798'
)

status=0
for p in "${patterns[@]}"; do
  hits="$(grep -rInE --exclude-dir=.git --exclude-dir=out --exclude-dir=work \
            --exclude='*.apk' --exclude='*.jar' --exclude='*.keystore' --exclude='*.jks' --exclude='scan-secrets.sh' \
            -- "$p" . 2>/dev/null || true)"
  if [ -n "$hits" ]; then
    echo "SECRET SCAN: pattern '$p' matched:" >&2
    echo "$hits" >&2
    status=1
  fi
done

# a base64 blob long enough to be a keystore or a key
hits="$(grep -rInE --exclude-dir=.git --exclude-dir=out --exclude-dir=work \
          --exclude='*.apk' --exclude='*.jar' -- '[A-Za-z0-9+/]{120,}={0,2}' . 2>/dev/null || true)"
if [ -n "$hits" ]; then
  echo "SECRET SCAN: a long base64 blob is present:" >&2
  echo "$hits" >&2
  status=1
fi

if [ "$status" -eq 0 ]; then
  echo "secret scan clean: no credentials, keys or personal contact details found"
else
  echo "SECRET SCAN FAILED - do not push this tree" >&2
fi
exit "$status"
