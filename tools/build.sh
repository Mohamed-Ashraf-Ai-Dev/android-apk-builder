#!/usr/bin/env bash
# build.sh - turn a project.zip into a signed Android APK, without Gradle.
#
# Input:  an unpacked Android project (src/, AndroidManifest.xml, res/,
#         dependencies.txt or libs.json, build_config.json, optional local_libs/)
# Output: a signed .apk in $OUT plus a machine-readable summary in $OUT/build-info.json
#
# Everything this needs already exists on a GitHub-hosted ubuntu runner:
# aapt2, d8, apksigner, zipalign, android.jar, javac, keytool.
# The only extra toolchain is the Kotlin compiler, and it is fetched from this
# repository's own release assets (never from a cache, never "latest").
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="${WORK:-/tmp/apkbuild}"
OUT="${OUT:-$ROOT/out}"
PROJECT_ZIP="${PROJECT_ZIP:-}"

log()  { printf '\n=== %s\n' "$*"; }
note() { printf '    %s\n' "$*"; }
die()  { printf '\nBUILD FAILED: %s\n' "$*" >&2; exit 1; }
now()  { date +%s; }
T0="$(now)"
STEP_T0="$(now)"
step_done() { printf 'TIMING %-22s %ss\n' "$1" "$(( $(now) - STEP_T0 ))"; STEP_T0="$(now)"; }

rm -rf "$WORK"
mkdir -p "$WORK" "$OUT"

# ---------------------------------------------------------------- unpack ----
log "unpack"
if [ -z "$PROJECT_ZIP" ] && [ -z "${PROJECT_DIR:-}" ]; then
  die "nothing to build: set PROJECT_ZIP=/path/to/project.zip or PROJECT_DIR=/path/to/unpacked/project"
fi
if [ -n "$PROJECT_ZIP" ]; then
  [ -f "$PROJECT_ZIP" ] || die "PROJECT_ZIP=$PROJECT_ZIP does not exist"
  unzip -q -o "$PROJECT_ZIP" -d "$WORK/project" || die "cannot unzip $PROJECT_ZIP"
else
  PROJECT_ZIP=""
  cp -a "${PROJECT_DIR:?set PROJECT_ZIP or PROJECT_DIR}" "$WORK/project"
fi
PROJ="$WORK/project"
# tolerate a zip that wraps everything in a single top folder
if [ ! -f "$PROJ/AndroidManifest.xml" ]; then
  inner="$(find "$PROJ" -mindepth 1 -maxdepth 1 -type d | head -1)"
  if [ -n "$inner" ] && [ -f "$inner/AndroidManifest.xml" ]; then
    note "project files are inside $(basename "$inner")/, using that as the project root"
    PROJ="$inner"
  fi
fi
[ -f "$PROJ/AndroidManifest.xml" ] || die "project has no AndroidManifest.xml at its root (see README for the expected layout)"
[ -d "$PROJ/src" ] || die "project has no src/ directory"
step_done "unpack"

# ---------------------------------------------------------------- config ----
log "config"
CFG_OUT="$WORK/config.env"
python3 "$ROOT/tools/config.py" --project "$PROJ" --work "$WORK" > "$CFG_OUT"
declare -A CFG=()
while IFS='=' read -r k v; do [ -n "${k:-}" ] && CFG["$k"]="$v"; done < "$CFG_OUT"
note "build_type=${CFG[BUILD_TYPE]}  output=${CFG[OUTPUT]}  minSdk=${CFG[MIN_SDK]}  targetSdk=${CFG[TARGET_SDK]}  versionCode=${CFG[VERSION_CODE]}  versionName=${CFG[VERSION_NAME]}"
AAB=0
if [ "${CFG[OUTPUT]}" = "aab" ]; then
  # AN AAB IS A BUNDLE, NOT A RENAMED APK: a module zip with a protobuf manifest and resources.pb,
  # assembled by bundletool. The same compile and dex steps feed it, and the pipeline then proves it
  # round-trips to an installable universal APK - a bundle that builds but cannot do that is broken in
  # the way nobody notices until Play rejects the upload.
  AAB=1
  if [ -z "${BUNDLETOOL_JAR:-}" ] || [ ! -f "${BUNDLETOOL_JAR:-/nonexistent}" ]; then
    die "output=aab needs bundletool, and BUNDLETOOL_JAR is not set to a file. The workflow fetches it pinned and checks its sha256; running build.sh by hand means setting BUNDLETOOL_JAR yourself."
  fi
  note "output=aab: bundletool at ${BUNDLETOOL_JAR}"
fi
if find "$PROJ/src" -name '*.cpp' -o -name '*.cc' -o -name '*.c' | grep -q .; then
  die "C/C++ sources found under src/. This pipeline does not run the NDK or CMake, so it cannot compile them. Prebuild your .so and put it under lib/<abi>/ in the project (it is copied into the APK as-is), or remove the C sources."
fi
step_done "config"

# ------------------------------------------------------------- toolchain ----
log "toolchain"
SDK="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}"
[ -n "$SDK" ] && [ -d "$SDK" ] || die "ANDROID_SDK_ROOT/ANDROID_HOME is not set or does not point at an Android SDK"
[ -d "$SDK/platforms" ] || die "$SDK has no platforms/ directory"
note "SDK: $SDK"
note "platforms: $(ls "$SDK/platforms" 2>/dev/null | tr '\n' ' ')"
note "build-tools: $(ls "$SDK/build-tools" 2>/dev/null | tr '\n' ' ')"

want_bt="${CFG[BUILD_TOOLS]:-}"
if [ -n "$want_bt" ] && [ -d "$SDK/build-tools/$want_bt" ]; then
  BT="$SDK/build-tools/$want_bt"
elif [ -d "$SDK/build-tools/${CFG[TARGET_SDK]}.0.0" ]; then
  # prefer the build-tools that match the platform, so the two never disagree
  BT="$SDK/build-tools/${CFG[TARGET_SDK]}.0.0"
elif compgen -G "$SDK/build-tools/${CFG[TARGET_SDK]}.*" > /dev/null; then
  BT="$(ls -d "$SDK"/build-tools/"${CFG[TARGET_SDK]}".* 2>/dev/null | sort -V | tail -1)"
else
  BT="$(ls -d "$SDK"/build-tools/* 2>/dev/null | sort -V | tail -1 || true)"
fi
[ -n "$BT" ] && [ -d "$BT" ] || die "no build-tools installed in $SDK/build-tools"
note "using build-tools $(basename "$BT")"

want_platform="android-${CFG[TARGET_SDK]}"
if [ -d "$SDK/platforms/$want_platform" ]; then
  PLATFORM="$SDK/platforms/$want_platform"
else
  note "$want_platform not installed; asking sdkmanager for it (this is the only download in the Java path)"
  SM="$(find "$SDK" -name sdkmanager -type f 2>/dev/null | head -1 || true)"
  [ -n "$SM" ] || die "$want_platform is not installed and sdkmanager was not found under $SDK, so it cannot be installed"
  yes | "$SM" --sdk_root="$SDK" --licenses >/dev/null 2>&1 || true
  "$SM" --sdk_root="$SDK" "platforms;${want_platform}" >/dev/null || die "sdkmanager could not install platforms;${want_platform}"
  [ -d "$SDK/platforms/$want_platform" ] || die "sdkmanager reported success but $want_platform is still missing"
  PLATFORM="$SDK/platforms/$want_platform"
fi
ANDROID_JAR="$PLATFORM/android.jar"
[ -f "$ANDROID_JAR" ] || die "$PLATFORM has no android.jar"
note "android.jar: $ANDROID_JAR"

for t in aapt2 d8 apksigner zipalign; do
  [ -x "$BT/$t" ] || die "build-tools $(basename "$BT") has no $t"
done
note "aapt2:    $("$BT/aapt2" version 2>&1 | head -1)"
note "d8:       $("$BT/d8" --version 2>&1 | head -1)"
note "apksigner:$("$BT/apksigner" --version 2>&1 | head -1)"
note "javac:    $(javac -version 2>&1 | head -1)"
step_done "toolchain"

# ------------------------------------------------------------------ deps ----
log "dependencies"
DEPS="$WORK/deps"
mkdir -p "$DEPS"
python3 "$ROOT/tools/resolve_deps.py" --project "$PROJ" --out "$DEPS" --cache "${MAVEN_CACHE:-$HOME/.m2-build-cache}"
CP="$ANDROID_JAR"
if compgen -G "$DEPS/jars/*.jar" > /dev/null; then
  for j in "$DEPS"/jars/*.jar; do CP="$CP:$j"; done
fi
if [ -d "$PROJ/local_libs" ]; then
  for j in "$PROJ"/local_libs/*; do
    case "$j" in
      *.jar|*.JAR) CP="$CP:$j" ;;
      *.aar|*.AAR)
        die "local_libs/$(basename "$j") is an AAR. This build cannot merge an AAR's resources, assets, JNI libraries or manifest entries, and it will not quietly ship without them. Put the library's classes.jar in local_libs/ and merge its resources into res/ yourself, or use a jar-only build of the library."
        ;;
    esac
  done
fi
step_done "dependencies"

# -------------------------------------------------------------- resources ----
log "resources (aapt2)"
GEN="$WORK/gen"; mkdir -p "$GEN"
COMPILED="$WORK/compiled-res.zip"
LINK_ARGS=(-o "$WORK/base.apk" -I "$ANDROID_JAR" --manifest "$PROJ/AndroidManifest.xml" --java "$GEN"
           --min-sdk-version "${CFG[MIN_SDK]}" --target-sdk-version "${CFG[TARGET_SDK]}"
           --version-code "${CFG[VERSION_CODE]}" --version-name "${CFG[VERSION_NAME]}")
# A bundle carries a PROTOBUF manifest and a resources.pb, and aapt2 only emits those with
# --proto-format. The APK path keeps the binary format it has always used.
if [ "$AAB" = "1" ]; then LINK_ARGS+=(--proto-format); fi
if [ -d "$PROJ/res" ]; then
  "$BT/aapt2" compile --dir "$PROJ/res" -o "$COMPILED" || die "aapt2 compile failed on res/"
  LINK_ARGS+=("$COMPILED")
else
  note "no res/ directory; linking with no resources"
fi
"$BT/aapt2" link "${LINK_ARGS[@]}" || die "aapt2 link failed"
step_done "resources"

# ------------------------------------------------------------------ java ----
log "compile (javac ${CFG[JAVA_SOURCE]})"
CLASSES="$WORK/classes"; mkdir -p "$CLASSES"
mapfile -t JAVA_SRC < <(find "$PROJ/src" "$GEN" -name '*.java' 2>/dev/null)
if [ "${#JAVA_SRC[@]}" -gt 0 ]; then
  javac -nowarn -source "${CFG[JAVA_SOURCE]}" -target "${CFG[JAVA_TARGET]}" \
        -classpath "$CP" -d "$CLASSES" "${JAVA_SRC[@]}" || die "javac failed"
  note "compiled ${#JAVA_SRC[@]} java file(s)"
else
  note "no .java files"
fi
step_done "javac"

# ---------------------------------------------------------------- kotlin ----
KOTLIN_STDLIB=""
mapfile -t KT_SRC < <(find "$PROJ/src" -name '*.kt' 2>/dev/null)
if [ "${#KT_SRC[@]}" -gt 0 ]; then
  log "compile (kotlinc)"
  [ -n "${KOTLIN_HOME:-}" ] && [ -x "${KOTLIN_HOME}/bin/kotlinc" ] \
    || die "${#KT_SRC[@]} .kt file(s) found but KOTLIN_HOME is not set to an unpacked Kotlin compiler. In CI the workflow fetches it from this repository's toolchain release; locally, set KOTLIN_HOME."
  KC="$WORK/kotlin-classes"; mkdir -p "$KC"
  "${KOTLIN_HOME}/bin/kotlinc" -classpath "$CP:$CLASSES" -jvm-target "${CFG[JAVA_TARGET]}" -nowarn -d "$KC" "${KT_SRC[@]}" \
    || die "kotlinc failed"
  CLASSES="$CLASSES:$KC"
  KOTLIN_STDLIB="${KOTLIN_HOME}/lib/kotlin-stdlib.jar"
  [ -f "$KOTLIN_STDLIB" ] || die "kotlin-stdlib.jar missing from $KOTLIN_HOME/lib"
  note "compiled ${#KT_SRC[@]} kotlin file(s)"
  step_done "kotlinc"
fi

# -------------------------------------------------------------------- d8 ----
log "dex (d8)"
JAR_IN="$WORK/classes.jar"
jar cf "$JAR_IN" -C "$WORK/classes" .
DEX_OUT="$WORK/dex"; mkdir -p "$DEX_OUT"
D8_INPUT=("$JAR_IN")
if compgen -G "$DEPS/jars/*.jar" > /dev/null; then D8_INPUT+=("$DEPS"/jars/*.jar); fi
if [ -d "$PROJ/local_libs" ]; then
  for j in "$PROJ"/local_libs/*.jar; do [ -e "$j" ] && D8_INPUT+=("$j"); done
fi
[ -n "$KOTLIN_STDLIB" ] && D8_INPUT+=("$KOTLIN_STDLIB")
"$BT/d8" --release --lib "$ANDROID_JAR" --min-api "${CFG[MIN_SDK]}" --output "$DEX_OUT" "${D8_INPUT[@]}" \
  || die "d8 failed"
note "dex files: $(ls "$DEX_OUT" | tr '\n' ' ')"
step_done "d8"

# -------------------------------------------------------------- assemble ----
log "assemble"
UNALIGNED="$WORK/unaligned.apk"
cp "$WORK/base.apk" "$UNALIGNED"
( cd "$DEX_OUT" && zip -q -X "$UNALIGNED" ./*.dex ) || die "could not add dex to the apk"
if [ -d "$PROJ/lib" ]; then
  ( cd "$PROJ" && zip -q -X -r "$UNALIGNED" lib ) || die "could not add lib/ to the apk"
  note "added lib/ (prebuilt .so)"
fi
ALIGNED="$WORK/aligned.apk"
"$BT/zipalign" -f -p 4 "$UNALIGNED" "$ALIGNED" || die "zipalign failed"
step_done "assemble"

# ----------------------------------------------------------------- bundle ----
if [ "$AAB" = "1" ]; then
  log "bundle (bundletool)"
  MOD_ROOT="$WORK/module"; rm -rf "$MOD_ROOT"; MOD="$MOD_ROOT/base"
  mkdir -p "$MOD/manifest" "$MOD/dex"
  PROTO="$WORK/proto"; rm -rf "$PROTO"; mkdir -p "$PROTO"
  ( cd "$PROTO" && unzip -q "$WORK/base.apk" ) || die "could not unpack the proto apk aapt2 linked"
  [ -f "$PROTO/AndroidManifest.xml" ] || die "aapt2 did not emit a protobuf AndroidManifest.xml; the bundle needs one"
  [ -f "$PROTO/resources.pb" ] || die "aapt2 did not emit resources.pb; the bundle needs one"
  cp "$PROTO/AndroidManifest.xml" "$MOD/manifest/AndroidManifest.xml"
  cp "$PROTO/resources.pb" "$MOD/resources.pb"
  [ -d "$PROTO/res" ] && cp -r "$PROTO/res" "$MOD/res"
  [ -d "$PROTO/assets" ] && cp -r "$PROTO/assets" "$MOD/assets"
  cp "$DEX_OUT"/*.dex "$MOD/dex/" || die "no dex for the bundle"
  if [ -d "$PROJ/lib" ]; then cp -r "$PROJ/lib" "$MOD/lib"; note "added lib/ (prebuilt .so) to the bundle"; fi
  # THE MODULE ZIP'S ENTRIES ARE THE MODULE, NOT A DIRECTORY HOLDING IT. Zipping "$MOD_ROOT" put
  # every file one level down, under base/, and bundletool rejected it on the second run of this
  # path: "Module 'base' is missing mandatory file 'manifest/AndroidManifest.xml'". The entries are
  # zipped from inside the module directory, so manifest/, resources.pb and dex/ sit at the root
  # where the bundle format expects them.
  MOD_ENTRIES=(manifest resources.pb dex)
  [ -d "$MOD/res" ] && MOD_ENTRIES+=(res)
  [ -d "$MOD/assets" ] && MOD_ENTRIES+=(assets)
  [ -d "$MOD/lib" ] && MOD_ENTRIES+=(lib)
  ( cd "$MOD" && zip -q -X -r "$WORK/base.zip" "${MOD_ENTRIES[@]}" ) || die "could not zip the module"
  note "module zip entries: $(unzip -Z1 "$WORK/base.zip" | head -5 | tr '\n' ' ')"
  step_done "module zip"

  AAB_FILE="$OUT/app-${CFG[BUILD_TYPE]}.aab"
  BUNDLE_ARGS=(--modules="$WORK/base.zip" --output="$AAB_FILE")
  APKS_ARGS=(--bundle="$AAB_FILE" --output="$WORK/universal.apks" --mode=universal)
  # BUNDLETOOL'S build-bundle DOES NOT SIGN, and it refuses the flags that look as if it does:
  # "Unrecognized flags: --ks, --ks-key-alias, --ks-pass, --key-pass". The first run of this path,
  # on 24 Dec, died exactly there. The .aab is signed AFTER it is built, with jarsigner, which is
  # the tool Play documents for a bundle; build-apks does sign the APKs it generates, so the --ks
  # family stays on APKS_ARGS and only comes off BUNDLE_ARGS.
  if [ "${CFG[SIGN_MODE]}" = "keystore" ]; then
    APKS_ARGS+=(--ks "${CFG[SIGN_KEYSTORE]}" --ks-key-alias "${CFG[SIGN_ALIAS]}"
                --ks-pass "file:${CFG[SIGN_STORE_PASS]}" --key-pass "file:${CFG[SIGN_KEY_PASS]}")
    # THE ALIAS GOES AFTER THE FILE, NOT IN THIS ARRAY. jarsigner's grammar is
    # `jarsigner [options] jar-file alias`; with the alias inside the options the file became the
    # alias and the run died with "Certificate chain not found for: out/app-debug.aab", which reads
    # like a keystore problem and is an argument-order problem.
    JARSIGN_ARGS=(-keystore "${CFG[SIGN_KEYSTORE]}"
                  -storepass "$(cat "${CFG[SIGN_STORE_PASS]}")"
                  -keypass "$(cat "${CFG[SIGN_KEY_PASS]}")")
    JARSIGN_ALIAS="${CFG[SIGN_ALIAS]}"
    note "the .aab will be signed with the release keystore, alias ${CFG[SIGN_ALIAS]}"
  else
    KS="${HOME}/.android/debug.keystore"
    REPO_DEBUG_KEY="$ROOT/signing/debug.keystore"
    [ -f "$REPO_DEBUG_KEY" ] && KS="$REPO_DEBUG_KEY"
    mkdir -p "$(dirname "$KS")"
    if [ ! -f "$KS" ]; then
      keytool -genkeypair -keystore "$KS" -storepass android -keypass android \
        -alias androiddebugkey -keyalg RSA -keysize 2048 -validity 10000 \
        -dname "CN=Android Debug,O=Android,C=US" >/dev/null 2>&1 || die "keytool could not create a debug keystore"
    fi
    APKS_ARGS+=(--ks "$KS" --ks-key-alias androiddebugkey --ks-pass pass:android --key-pass pass:android)
    JARSIGN_ARGS=(-keystore "$KS" -storepass android -keypass android)
    JARSIGN_ALIAS=androiddebugkey
    note "the .aab will be signed with the debug keystore (not for Play Store uploads)"
  fi

  java -jar "$BUNDLETOOL_JAR" build-bundle "${BUNDLE_ARGS[@]}" || die "bundletool build-bundle failed"
  jarsigner "${JARSIGN_ARGS[@]}" "$AAB_FILE" "$JARSIGN_ALIAS" || die "jarsigner could not sign the .aab"
  # A BUNDLE NOBODY CHECKED IS A BUNDLE NOBODY SIGNED. jarsigner -verify exits 0 on a file it cannot
  # find a signature in only when asked about something else, and prints "jar verified" when there is
  # one, so the sentence is what is checked rather than the exit code alone.
  jarsigner -verify "$AAB_FILE" > "$WORK/verify-aab.txt" 2>&1 || true
  grep -q 'jar verified' "$WORK/verify-aab.txt" \
    || die "the .aab this pipeline produced carries no signature: $(tail -3 "$WORK/verify-aab.txt" 2>/dev/null)"
  note "the .aab is signed: $(grep -m1 'jar verified' "$WORK/verify-aab.txt")"
  java -jar "$BUNDLETOOL_JAR" validate --bundle="$AAB_FILE" \
    || die "bundletool validate failed - the .aab this pipeline produced is not a valid bundle"
  step_done "bundle"

  # THE ROUND TRIP IS THE TEST. A bundle that builds but cannot produce an installable APK is broken
  # in the way nobody notices until Play rejects the upload, so the pipeline proves it here: build the
  # universal APK out of the bundle, check it is signed, and publish it so the smoke-test can install
  # it on an emulator.
  log "universal apk from the bundle"
  java -jar "$BUNDLETOOL_JAR" build-apks "${APKS_ARGS[@]}" || die "bundletool build-apks --mode=universal failed: the bundle cannot produce an installable APK"
  rm -rf "$WORK/universal"; mkdir -p "$WORK/universal"
  ( cd "$WORK/universal" && unzip -q "$WORK/universal.apks" universal.apk ) || die "the universal .apks has no universal.apk inside it"
  UNIVERSAL="$OUT/app-${CFG[BUILD_TYPE]}-universal.apk"
  cp "$WORK/universal/universal.apk" "$UNIVERSAL"
  "$BT/apksigner" verify --print-certs "$UNIVERSAL" > "$WORK/verify-universal.txt" 2>&1 \
    || die "the universal APK built from this bundle is not correctly signed"
  note "$(grep -m1 -i 'Signer #1 certificate DN' "$WORK/verify-universal.txt" || true)"
  step_done "universal"

  TOTAL="$(( $(now) - T0 ))"
  log "done"
  note "app-${CFG[BUILD_TYPE]}.aab built in ${TOTAL}s, and it round-trips to an installable universal APK"
  cat > "$OUT/build-info.json" <<JSON
{
  "aab": "app-${CFG[BUILD_TYPE]}.aab",
  "aab_bytes": $(stat -c%s "$OUT/app-${CFG[BUILD_TYPE]}.aab"),
  "aab_sha256": "$(sha256sum "$OUT/app-${CFG[BUILD_TYPE]}.aab" | cut -d' ' -f1)",
  "universal_apk": "$(basename "$UNIVERSAL")",
  "universal_bytes": $(stat -c%s "$UNIVERSAL"),
  "universal_sha256": "$(sha256sum "$UNIVERSAL" | cut -d' ' -f1)",
  "build_type": "${CFG[BUILD_TYPE]}",
  "min_sdk": ${CFG[MIN_SDK]},
  "target_sdk": ${CFG[TARGET_SDK]},
  "version_code": ${CFG[VERSION_CODE]},
  "version_name": "${CFG[VERSION_NAME]}",
  "build_tools": "$(basename "$BT")",
  "platform": "$(basename "$PLATFORM")",
  "bundletool": "$(java -jar "$BUNDLETOOL_JAR" version 2>/dev/null | head -1)",
  "seconds": $TOTAL
}
JSON
  cat "$OUT/build-info.json"
  exit 0
fi

# ------------------------------------------------------------------- sign ----
log "sign (apksigner)"
APK_NAME="app-${CFG[BUILD_TYPE]}.apk"
APK_PATH="$OUT/$APK_NAME"
SIGN_ARGS=(sign --out "$APK_PATH")
if [ "${CFG[SIGN_MODE]}" = "keystore" ]; then
  SIGN_ARGS+=(--ks "${CFG[SIGN_KEYSTORE]}" --ks-key-alias "${CFG[SIGN_ALIAS]}"
              --ks-pass "file:${CFG[SIGN_STORE_PASS]}" --key-pass "file:${CFG[SIGN_KEY_PASS]}")
  note "signing with the project's release keystore, alias ${CFG[SIGN_ALIAS]}"
else
  KS="${HOME}/.android/debug.keystore"
  REPO_DEBUG_KEY="$ROOT/signing/debug.keystore"
  if [ -f "$REPO_DEBUG_KEY" ]; then
    KS="$REPO_DEBUG_KEY"
    note "using the repository's shared debug key, so successive debug builds install over each other"
  fi
  mkdir -p "$(dirname "$KS")"
  if [ ! -f "$KS" ]; then
    keytool -genkeypair -keystore "$KS" -storepass android -keypass android \
      -alias androiddebugkey -keyalg RSA -keysize 2048 -validity 10000 \
      -dname "CN=Android Debug,O=Android,C=US" >/dev/null 2>&1 || die "keytool could not create a debug keystore"
    note "created a debug keystore at $KS"
  fi
  SIGN_ARGS+=(--ks "$KS" --ks-key-alias androiddebugkey --ks-pass pass:android --key-pass pass:android)
  note "signing with the debug keystore (not for Play Store uploads)"
fi
"$BT/apksigner" "${SIGN_ARGS[@]}" "$ALIGNED" || die "apksigner sign failed"
"$BT/apksigner" verify --print-certs "$APK_PATH" > "$WORK/verify.txt" 2>&1 || die "apksigner verify failed - the apk is not correctly signed"
note "$(grep -m1 -i 'Signer #1 certificate DN' "$WORK/verify.txt" || true)"
note "size: $(du -h "$APK_PATH" | cut -f1)  sha256: $(sha256sum "$APK_PATH" | cut -d' ' -f1)"
step_done "sign"

# ------------------------------------------------------------------ report ----
TOTAL="$(( $(now) - T0 ))"
log "done"
note "$APK_NAME built in ${TOTAL}s"
cat > "$OUT/build-info.json" <<JSON
{
  "apk": "$APK_NAME",
  "bytes": $(stat -c%s "$APK_PATH"),
  "sha256": "$(sha256sum "$APK_PATH" | cut -d' ' -f1)",
  "build_type": "${CFG[BUILD_TYPE]}",
  "min_sdk": ${CFG[MIN_SDK]},
  "target_sdk": ${CFG[TARGET_SDK]},
  "version_code": ${CFG[VERSION_CODE]},
  "version_name": "${CFG[VERSION_NAME]}",
  "build_tools": "$(basename "$BT")",
  "platform": "$(basename "$PLATFORM")",
  "seconds": $TOTAL
}
JSON
cat "$OUT/build-info.json"
