#!/usr/bin/env python3
"""Validate build_config.json and print a KEY=VALUE stream for build.sh.

Secrets never reach stdout: a release keystore and its passwords are written to
0600 files under --work and only their paths are printed.

Accepted shape (every key optional except where noted):

{
  "build_type": "debug" | "release",        default "debug"
  "output": "apk" | "aab",                  default "apk"   (aab is refused by build.sh)
  "min_sdk": 24, "target_sdk": 35,          defaults 24 / 35
  "version_code": 1, "version_name": "1.0", defaults 1 / "1.0"
  "java_source": "17", "java_target": "17", defaults 17 / 17
  "build_tools": "35.0.0",                  optional, exact build-tools version
  "signing": {                              required when build_type is release
     "keystore_base64": "...",              OR "keystore_path": "release.jks"
     "store_password": "...", "key_alias": "...", "key_password": "..."
  }
}
"""
import argparse
import base64
import json
import os
import re
import sys

SAFE = re.compile(r"^[A-Za-z0-9._@/+-]{1,120}$")


def die(msg):
    sys.stderr.write("BUILD FAILED: %s\n" % msg)
    sys.exit(1)


def pick(cfg, key, default, kind, label):
    value = cfg.get(key, default)
    if kind is int:
        try:
            value = int(value)
        except (TypeError, ValueError):
            die('%s must be a whole number, got %r' % (label, value))
        if value <= 0:
            die("%s must be positive, got %d" % (label, value))
        return value
    if kind is str:
        value = str(value)
        if not SAFE.match(value):
            die("%s may only contain letters, digits and . _ @ / + -, got %r" % (label, value))
        return value
    raise AssertionError(kind)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--project", required=True)
    ap.add_argument("--work", required=True)
    args = ap.parse_args()

    path = os.path.join(args.project, "build_config.json")
    if os.path.isfile(path):
        try:
            with open(path) as fh:
                cfg = json.load(fh)
        except ValueError as exc:
            die("build_config.json is not valid JSON: %s" % exc)
        if not isinstance(cfg, dict):
            die("build_config.json must be a JSON object")
    else:
        cfg = {}
        sys.stderr.write("    no build_config.json, using defaults (debug apk, minSdk 24, targetSdk 35)\n")

    # THE WORKFLOW SUPPLIES RELEASE SIGNING MATERIAL THROUGH THE ENVIRONMENT, so a project zip never
    # has to carry a keystore or a password and the secrets stay in repository secrets. Both overrides
    # are optional: with neither set, the project's own build_config.json decides, exactly as before.
    # RUU_BUILD_TYPE=release with no RUU_SIGNING_JSON still fails below, because a release build with
    # no signing block is refused rather than quietly signed with the debug key.
    env_build_type = os.environ.get("RUU_BUILD_TYPE", "").strip()
    if env_build_type:
        cfg["build_type"] = env_build_type
    env_output = os.environ.get("RUU_OUTPUT", "").strip()
    if env_output:
        cfg["output"] = env_output
    env_signing = os.environ.get("RUU_SIGNING_JSON", "").strip()
    if env_signing:
        try:
            parsed_signing = json.loads(env_signing)
        except ValueError as exc:
            die("RUU_SIGNING_JSON is not valid JSON: %s" % exc)
        if not isinstance(parsed_signing, dict):
            die("RUU_SIGNING_JSON must be a JSON object")
        cfg["signing"] = parsed_signing

    build_type = pick(cfg, "build_type", "debug", str, "build_type").lower()
    if build_type not in ("debug", "release"):
        die('build_type must be "debug" or "release", got %r' % build_type)
    output = pick(cfg, "output", "apk", str, "output").lower()
    if output not in ("apk", "aab"):
        die('output must be "apk" or "aab", got %r' % output)
    min_sdk = pick(cfg, "min_sdk", 24, int, "min_sdk")
    target_sdk = pick(cfg, "target_sdk", 35, int, "target_sdk")
    if min_sdk > target_sdk:
        die("min_sdk (%d) is greater than target_sdk (%d)" % (min_sdk, target_sdk))
    version_code = pick(cfg, "version_code", 1, int, "version_code")
    version_name = pick(cfg, "version_name", "1.0", str, "version_name")
    java_source = pick(cfg, "java_source", "17", str, "java_source")
    java_target = pick(cfg, "java_target", java_source, str, "java_target")
    build_tools = pick(cfg, "build_tools", "-", str, "build_tools")
    if build_tools == "-":
        build_tools = ""

    sign_mode = "debug"
    sign = {"SIGN_KEYSTORE": "", "SIGN_ALIAS": "", "SIGN_STORE_PASS": "", "SIGN_KEY_PASS": ""}
    signing = cfg.get("signing") or {}
    if not isinstance(signing, dict):
        die("signing must be a JSON object")

    if build_type == "release":
        if not signing:
            die('build_type is "release" but build_config.json has no "signing" block. '
                "A release APK must be signed with your own key: add "
                '{"signing": {"keystore_base64": "...", "store_password": "...", '
                '"key_alias": "...", "key_password": "..."}}.')
        sign_dir = os.path.join(args.work, "sign")
        os.makedirs(sign_dir, mode=0o700, exist_ok=True)

        keystore = os.path.join(sign_dir, "keystore.jks")
        if signing.get("keystore_base64"):
            try:
                blob = base64.b64decode(signing["keystore_base64"], validate=False)
            except Exception as exc:  # noqa: BLE001 - any decode error is the same error
                die("signing.keystore_base64 is not valid base64: %s" % exc)
            if len(blob) < 100:
                die("signing.keystore_base64 decodes to only %d bytes, which is not a keystore" % len(blob))
            with open(keystore, "wb") as fh:
                fh.write(blob)
        elif signing.get("keystore_path"):
            src = os.path.join(args.project, signing["keystore_path"])
            if not os.path.isfile(src):
                die("signing.keystore_path points at %s, which is not in the project zip" % signing["keystore_path"])
            with open(src, "rb") as fh:
                blob = fh.read()
            with open(keystore, "wb") as fh:
                fh.write(blob)
        else:
            die('the release "signing" block needs "keystore_base64" or "keystore_path"')
        os.chmod(keystore, 0o600)

        for key, out_key in (("store_password", "SIGN_STORE_PASS"), ("key_password", "SIGN_KEY_PASS")):
            value = signing.get(key)
            if not value:
                die('the release "signing" block needs "%s"' % key)
            p = os.path.join(sign_dir, key + ".txt")
            with open(p, "w") as fh:
                fh.write(str(value))
            os.chmod(p, 0o600)
            sign[out_key] = p

        alias = signing.get("key_alias") or "release"
        if not SAFE.match(str(alias)):
            die("signing.key_alias may only contain letters, digits and . _ - + @ /, got %r" % alias)
        sign["SIGN_ALIAS"] = str(alias)
        sign["SIGN_KEYSTORE"] = keystore
        sign_mode = "keystore"

    out = {
        "BUILD_TYPE": build_type,
        "OUTPUT": output,
        "MIN_SDK": min_sdk,
        "TARGET_SDK": target_sdk,
        "VERSION_CODE": version_code,
        "VERSION_NAME": version_name,
        "JAVA_SOURCE": java_source,
        "JAVA_TARGET": java_target,
        "BUILD_TOOLS": build_tools,
        "SIGN_MODE": sign_mode,
    }
    out.update(sign)
    for key, value in out.items():
        print("%s=%s" % (key, value))


if __name__ == "__main__":
    main()
