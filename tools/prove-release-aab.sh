#!/usr/bin/env bash
# THE RELEASE BRANCH OF tools/build.sh, WALKED FOR REAL, WITHOUT A KEY IN THIS REPOSITORY.
#
# tools/config.py refuses a release build that carries no signing block, and this repository
# deliberately carries no release key: it is public, and a keystore in it would be a keystore for
# everyone. Both of those are right, and together they left the release branch of build.sh as a path
# nobody could exercise - the same shape as the aab path before its first run: built, code-read, and
# unproven.
#
# The way out is not to put a key in the tree and not to weaken the refusal. It is to generate the key
# WHERE THE BUILD HAPPENS: a throwaway keystore in a temp directory, packed inside the temp project
# zip, used for one release build, and deleted with the temp directory when this script exits. Nothing
# is committed, nothing is printed, and the property "this repository contains no release key" stays
# exactly as it is.
#
# WHAT THIS PROVES: that a release build with a real keystore walks the keystore branch of build.sh -
# config.py reads the signing block, build.sh signs with it, the bundle is signed by jarsigner and
# verified, and bundletool accepts the result. WHAT IT DOES NOT PROVE: that any particular key works,
# or that an upload to Play would be accepted. It is a proof of the path, not of a release.
#
# usage: tools/prove-release-aab.sh
#   needs BUNDLETOOL_JAR and an Android SDK, the same two things build-apk.yml provides.
set -euo pipefail
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
: "${BUNDLETOOL_JAR:?set BUNDLETOOL_JAR to the bundletool jar, as build-apk.yml does}"
[ -f "$BUNDLETOOL_JAR" ] || { echo "prove-release-aab: BUNDLETOOL_JAR=$BUNDLETOOL_JAR is not a file" >&2; exit 2; }

tmp=$(mktemp -d)
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT

# 1. THE KEY, generated here. ONE random password for store and key, because a modern keytool
#    writes PKCS12 and PKCS12 keeps a single password for both - given two, keytool warns
#    "Different store and key passwords not supported" and silently uses the store one, which would
#    leave the config carrying a key password the keystore does not have.
pass="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
keytool -genkeypair -keystore "$tmp/throwaway.jks" -storepass "$pass" -keypass "$pass" \
  -alias release -keyalg RSA -keysize 2048 -validity 1 \
  -dname "CN=Throwaway Release Key,O=Prove The Path,C=US" >/dev/null 2>&1 \
  || { echo "prove-release-aab: keytool could not generate the throwaway key" >&2; exit 1; }
store_pass="$pass"
key_pass="$pass"
echo "generated a throwaway release key in the temp directory (validity 1 day, deleted on exit)"

# 2. A PROJECT that asks for a release bundle and carries that key inside its own zip. This is the
#    documented route for a release: the signing material travels with the project, and config.py
#    copies it into the work directory rather than reading it from this repository.
cp -a "$root/sample" "$tmp/project"
cp "$tmp/throwaway.jks" "$tmp/project/throwaway.jks"
python3 - "$tmp/project/build_config.json" "$store_pass" "$key_pass" <<'PY'
import json, sys
path, store_pass, key_pass = sys.argv[1], sys.argv[2], sys.argv[3]
cfg = json.load(open(path))
cfg["build_type"] = "release"
cfg["output"] = "aab"
cfg["signing"] = {
    "keystore_path": "throwaway.jks",
    "store_password": store_pass,
    "key_alias": "release",
    "key_password": key_pass,
}
json.dump(cfg, open(path, "w"), indent=2)
print("the temp project asks for a release aab and carries its own keystore")
PY
bash "$root/tools/pack.sh" "$tmp/project" "$tmp/project.zip"

# 3. THE BUILD, through the same script the pipeline runs, with the same two variables it sets.
PROJECT_ZIP="$tmp/project.zip" OUT="$tmp/out" RUU_OUTPUT=aab bash "$root/tools/build.sh"

# 4. THE CLAIMS, checked rather than assumed. A release build that exits 0 while signing with the
#    debug key would pass an exit-code check and fail every one of these.
aab="$tmp/out/app-release.aab"
[ -f "$aab" ] || { echo "FAIL: no release .aab at $aab; the build produced:" >&2; ls -l "$tmp/out" >&2; exit 1; }
jarsigner -verify "$aab" > "$tmp/verify-aab.txt" 2>&1 || true
grep -q 'jar verified' "$tmp/verify-aab.txt" \
  || { echo "FAIL: the release .aab carries no signature:" >&2; tail -5 "$tmp/verify-aab.txt" >&2; exit 1; }
java -jar "$BUNDLETOOL_JAR" validate --bundle="$aab" >/dev/null 2>&1 \
  || { echo "FAIL: bundletool validate refused the release .aab" >&2; exit 1; }

# THE SIGNER IS THE THROWAWAY KEY AND NOT THE DEBUG ONE. A release build that quietly fell back to
# the debug keystore would pass every check above, so the certificate inside the .aab is compared
# with the certificate in the keystore this script generated, by fingerprint.
keytool -printcert -jarfile "$aab" > "$tmp/cert-aab.txt" 2>&1 \
  || { echo "FAIL: could not read the signing certificate out of the .aab:" >&2; tail -5 "$tmp/cert-aab.txt" >&2; exit 1; }
keytool -list -v -keystore "$tmp/throwaway.jks" -storepass "$store_pass" > "$tmp/cert-ks.txt" 2>&1 \
  || { echo "FAIL: could not read the certificate out of the throwaway keystore" >&2; exit 1; }
fp_aab="$(grep -m1 -i 'SHA256:' "$tmp/cert-aab.txt" | sed -E 's/.*SHA256: *//' | tr -d ' ' || true)"
fp_ks="$(grep -m1 -i 'SHA256:' "$tmp/cert-ks.txt" | sed -E 's/.*SHA256: *//' | tr -d ' ' || true)"
[ -n "$fp_aab" ] && [ "$fp_aab" = "$fp_ks" ] \
  || { echo "FAIL: the .aab is signed, but not by the throwaway key generated here (aab=$fp_aab keystore=$fp_ks)" >&2; grep -i -m2 'Owner\|SHA256' "$tmp/cert-aab.txt" >&2; exit 1; }
echo "signed by the throwaway key: SHA-256 $fp_aab"
echo "release .aab: $(stat -c%s "$aab") bytes, sha256 $(sha256sum "$aab" | cut -d' ' -f1)"
grep -m1 -i 'Owner' "$tmp/cert-aab.txt" || true
cat "$tmp/out/build-info.json"
echo "== RELEASE AAB PATH PROVEN: release build, signed by the keystore branch, validated as a bundle =="
