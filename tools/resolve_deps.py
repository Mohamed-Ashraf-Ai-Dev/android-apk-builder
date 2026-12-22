#!/usr/bin/env python3
"""Resolve Maven coordinates into jars on disk, without Gradle.

Reads dependencies.txt (one `group:artifact:version` per line) and/or libs.json
({"dependencies": ["group:artifact:version", ...], "repositories": [...]}).

What it does
  * downloads each POM, follows parent POMs for properties and
    dependencyManagement, and walks the transitive compile/runtime graph
  * packaging `jar`  -> the jar goes on the compile classpath and into d8
  * packaging `aar`  -> classes.jar (and libs/*.jar inside it) is used, but ONLY
    if the AAR carries no resources, assets, JNI libs, proguard rules or
    manifest components. If it does, the build STOPS and names the library.
    Merging AAR resources and manifests is Gradle's job; a resolver that
    quietly dropped them would produce an APK that compiles and then crashes
    on a missing resource, which is worse than refusing.

Exit code 0 means every coordinate resolved to something usable.
"""
import argparse
import json
import os
import re
import shutil
import sys
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET
import zipfile

DEFAULT_REPOS = [
    "https://dl.google.com/dl/android/maven2",
    "https://repo1.maven.org/maven2",
]
SKIP_SCOPES = {"test", "provided", "system", "import"}
COORD = re.compile(r"^[A-Za-z0-9_.\-]+:[A-Za-z0-9_.\-]+:[A-Za-z0-9_.\-+]+$")


def log(msg):
    sys.stderr.write("    %s\n" % msg)


def die(msg):
    sys.stderr.write("\nBUILD FAILED: %s\n" % msg)
    sys.exit(1)


def fetch(url, dest, timeout=60):
    """Download url to dest. Returns True on success, False on 404."""
    req = urllib.request.Request(url, headers={"User-Agent": "android-apk-builder/1"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            data = resp.read()
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            return False
        raise
    with open(dest, "wb") as fh:
        fh.write(data)
    return True


def strip_ns(tag):
    return tag.split("}", 1)[-1]


def child_text(node, name, default=None):
    for c in node:
        if strip_ns(c.tag) == name:
            return (c.text or "").strip()
    return default


def find_child(node, name):
    for c in node:
        if strip_ns(c.tag) == name:
            return c
    return None


class Pom:
    def __init__(self, group, artifact, version, root, repo):
        self.group = group
        self.artifact = artifact
        self.version = version
        self.root = root
        self.repo = repo
        self.properties = {}
        self.parent = None
        self.packaging = "jar"
        self.deps = []          # (group, artifact, version-or-None, scope, optional, type)
        self.managed = {}       # (group, artifact) -> version

    def get(self, name, default=""):
        return self.properties.get(name, default)


def pom_url(repo, group, artifact, version):
    g = group.replace(".", "/")
    return "%s/%s/%s/%s/%s-%s.pom" % (repo, g, artifact, version, artifact, version)


def load_pom(repo, group, artifact, version, cache, depth=0):
    key = "%s_%s_%s" % (group, artifact, version)
    cached = os.path.join(cache, "poms", key + ".pom")
    if not os.path.isfile(cached):
        os.makedirs(os.path.dirname(cached), exist_ok=True)
        if not fetch(pom_url(repo, group, artifact, version), cached):
            return None
    try:
        root = ET.parse(cached).getroot()
    except ET.ParseError as exc:
        die("POM for %s:%s:%s is not valid XML: %s" % (group, artifact, version, exc))

    pom = Pom(group, artifact, version, root, repo)
    pom.packaging = child_text(root, "packaging", "jar") or "jar"

    props_node = find_child(root, "properties")
    if props_node is not None:
        for p in props_node:
            pom.properties[strip_ns(p.tag)] = (p.text or "").strip()
    pom.properties.setdefault("project.version", version)
    pom.properties.setdefault("pom.version", version)
    pom.properties.setdefault("version", version)
    pom.properties.setdefault("project.groupId", group)
    pom.properties.setdefault("pom.groupId", group)
    pom.properties.setdefault("project.artifactId", artifact)

    parent_node = find_child(root, "parent")
    if parent_node is not None and depth < 5:
        pg = child_text(parent_node, "groupId") or group
        pa = child_text(parent_node, "artifactId")
        pv = child_text(parent_node, "version")
        if pa and pv:
            parent = load_pom(repo, pg, pa, pv, cache, depth + 1)
            if parent is not None:
                pom.parent = parent
                for k, v in parent.properties.items():
                    pom.properties.setdefault(k, v)
                pom.properties.setdefault("project.parent.version", pv)

    # dependencyManagement, parent first so this POM can override
    if pom.parent is not None:
        pom.managed.update(pom.parent.managed)
    dm = find_child(root, "dependencyManagement")
    if dm is not None:
        deps = find_child(dm, "dependencies")
        if deps is not None:
            for d in deps:
                g = resolve_expr(child_text(d, "groupId") or "", pom)
                a = resolve_expr(child_text(d, "artifactId") or "", pom)
                v = resolve_expr(child_text(d, "version") or "", pom)
                if g and a and v:
                    pom.managed[(g, a)] = v

    deps_node = find_child(root, "dependencies")
    if deps_node is not None:
        for d in deps_node:
            g = resolve_expr(child_text(d, "groupId") or "", pom)
            a = resolve_expr(child_text(d, "artifactId") or "", pom)
            v = resolve_expr(child_text(d, "version") or "", pom) or None
            if not v:
                v = pom.managed.get((g, a))
            scope = (child_text(d, "scope") or "compile").strip()
            optional = (child_text(d, "optional") or "false").strip().lower() == "true"
            dtype = (child_text(d, "type") or "jar").strip()
            classifier = child_text(d, "classifier")
            if classifier:
                continue  # sources/javadoc style deps are never needed at build time
            if g and a:
                pom.deps.append((g, a, v, scope, optional, dtype))
    return pom


EXPR = re.compile(r"\$\{([^}]+)\}")


def resolve_expr(value, pom, depth=0):
    if not value or "${" not in value or depth > 5:
        return value
    def sub(m):
        key = m.group(1).strip()
        if key in pom.properties:
            return pom.properties[key]
        if pom.parent is not None and key in pom.parent.properties:
            return pom.parent.properties[key]
        return m.group(0)
    return resolve_expr(EXPR.sub(sub, value), pom, depth + 1)


def inspect_aar(path, coord):
    """Return list of jar paths usable from this AAR, or die explaining why not."""
    problems = []
    jars = []
    with zipfile.ZipFile(path) as zf:
        names = zf.namelist()
        res = [n for n in names if n.startswith("res/") and not n.endswith("/")]
        assets = [n for n in names if n.startswith("assets/") and not n.endswith("/")]
        jni = [n for n in names if n.startswith("jni/") and not n.endswith("/")]
        if res:
            problems.append("%d file(s) under res/ (for example %s)" % (len(res), res[0]))
        if assets:
            problems.append("%d file(s) under assets/" % len(assets))
        if jni:
            problems.append("%d prebuilt .so file(s) under jni/" % len(jni))
        if "proguard.txt" in names:
            problems.append("proguard.txt (consumer rules)")
        rtxt = [n for n in names if n == "R.txt"]
        if rtxt:
            body = zf.read("R.txt").decode("utf-8", "replace").strip()
            if body:
                problems.append("a non-empty R.txt (%d resource ids)" % len(body.splitlines()))
        manifest = [n for n in names if n == "AndroidManifest.xml"]
        if manifest:
            body = zf.read("AndroidManifest.xml").decode("utf-8", "replace")
            extra = re.sub(r"<manifest[^>]*>|</manifest>", "", body)
            extra = re.sub(r"<uses-sdk[^>]*/>", "", extra).strip()
            if extra:
                problems.append("an AndroidManifest.xml that declares components, permissions or features")
        if problems:
            die(
                "%s is an AAR whose non-code content this build cannot merge:\n"
                "      - %s\n"
                "    Merging AAR resources, assets, JNI libraries and manifest entries is Gradle's job, "
                "and this pipeline refuses rather than ship an APK that is missing them.\n"
                "    Options: pick a jar-only alternative, or drop the library's classes.jar into "
                "local_libs/ and merge its resources into res/ yourself." % (coord, "\n      - ".join(problems))
            )
        for n in names:
            if n == "classes.jar":
                out = os.path.join(os.path.dirname(path), os.path.basename(path) + ".classes.jar")
                with open(out, "wb") as fh:
                    fh.write(zf.read(n))
                jars.append(out)
            elif n.startswith("libs/") and n.endswith(".jar"):
                out = os.path.join(os.path.dirname(path), os.path.basename(path) + "." + os.path.basename(n))
                with open(out, "wb") as fh:
                    fh.write(zf.read(n))
                jars.append(out)
    if not jars:
        die("%s is an AAR with no classes.jar and no libs/*.jar, so it contributes nothing. "
            "Remove it from the dependency list." % coord)
    return jars


def artifact_url(repo, group, artifact, version, ext):
    g = group.replace(".", "/")
    return "%s/%s/%s/%s/%s-%s.%s" % (repo, g, artifact, version, artifact, version, ext)


def resolve_one(repo, group, artifact, version, cache):
    """Download the artifact for one coordinate. Returns (jars, packaging)."""
    base = os.path.join(cache, "artifacts")
    os.makedirs(base, exist_ok=True)
    stem = "%s_%s_%s" % (group, artifact, version)
    jar_path = os.path.join(base, stem + ".jar")
    aar_path = os.path.join(base, stem + ".aar")
    if os.path.isfile(jar_path):
        return [jar_path], "jar"
    if os.path.isfile(aar_path):
        return inspect_aar(aar_path, "%s:%s:%s" % (group, artifact, version)), "aar"
    if fetch(artifact_url(repo, group, artifact, version, "jar"), jar_path):
        return [jar_path], "jar"
    if fetch(artifact_url(repo, group, artifact, version, "aar"), aar_path):
        return inspect_aar(aar_path, "%s:%s:%s" % (group, artifact, version)), "aar"
    die("could not download %s:%s:%s as a jar or an aar from %s. Check the version exists "
        "and that the repository that hosts it is listed in libs.json repositories."
        % (group, artifact, version, repo))


def read_coordinates(project):
    coords = []
    repos = list(DEFAULT_REPOS)

    txt = os.path.join(project, "dependencies.txt")
    if os.path.isfile(txt):
        with open(txt) as fh:
            for line in fh:
                line = line.split("#", 1)[0].strip()
                if line:
                    coords.append(line)

    libs = os.path.join(project, "libs.json")
    if os.path.isfile(libs):
        try:
            with open(libs) as fh:
                body = json.load(fh)
        except ValueError as exc:
            die("libs.json is not valid JSON: %s" % exc)
        if isinstance(body, list):
            coords.extend(str(x) for x in body)
        elif isinstance(body, dict):
            coords.extend(str(x) for x in body.get("dependencies", []))
            for r in body.get("repositories", []):
                if r not in repos:
                    repos.insert(0, r)
        else:
            die("libs.json must be a list of coordinates or an object with a \"dependencies\" list")

    clean = []
    for c in coords:
        c = c.strip()
        if not c:
            continue
        if not COORD.match(c):
            die('"%s" in the dependency list is not a Maven coordinate. Expected '
                "group:artifact:version, for example androidx.core:core:1.12.0." % c)
        clean.append(c)
    return clean, repos


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--project", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--cache", required=True)
    ap.add_argument("--no-transitive", action="store_true")
    args = ap.parse_args()

    coords, repos = read_coordinates(args.project)
    jars_dir = os.path.join(args.out, "jars")
    os.makedirs(jars_dir, exist_ok=True)
    os.makedirs(args.cache, exist_ok=True)

    if not coords:
        log("no dependencies listed")
        with open(os.path.join(args.out, "report.txt"), "w") as fh:
            fh.write("no dependencies\n")
        return

    seen = {}
    queue = []
    for c in coords:
        g, a, v = c.split(":")
        queue.append((g, a, v, 0, c))

    jars = []
    lines = []
    while queue:
        g, a, v, depth, origin = queue.pop(0)
        key = (g, a)
        if key in seen:
            continue
        seen[key] = v

        pom = None
        repo_used = None
        for repo in repos:
            pom = load_pom(repo, g, a, v, args.cache)
            if pom is not None:
                repo_used = repo
                break
        if pom is None:
            die("no POM for %s:%s:%s in any configured repository (%s). Either the version "
                "does not exist or its repository is missing from libs.json."
                % (g, a, v, ", ".join(repos)))

        if pom.packaging == "pom":
            lines.append("%s:%s:%s  packaging=pom (no artifact, dependencies only)" % (g, a, v))
        else:
            got, kind = resolve_one(repo_used, g, a, v, args.cache)
            jars.extend(got)
            lines.append("%s:%s:%s  %s -> %s" % (g, a, v, kind, ", ".join(os.path.basename(x) for x in got)))

        if args.no_transitive and depth > 0:
            continue
        for (dg, da, dv, scope, optional, dtype) in pom.deps:
            if scope in SKIP_SCOPES or optional:
                continue
            if not dv:
                die("%s:%s:%s declares a dependency on %s:%s with no version and no "
                    "dependencyManagement entry for it. Pin the version in dependencies.txt "
                    "or use a library whose POM is self-contained." % (g, a, v, dg, da))
            if (dg, da) not in seen:
                queue.append((dg, da, dv, depth + 1, "%s:%s:%s" % (g, a, v)))

    # copy into out/jars with a flat, unique name
    written = []
    for j in jars:
        name = os.path.basename(j)
        dest = os.path.join(jars_dir, name)
        if os.path.abspath(j) != os.path.abspath(dest):
            shutil.copyfile(j, dest)
        written.append(name)

    with open(os.path.join(args.out, "report.txt"), "w") as fh:
        fh.write("\n".join(lines) + "\n")
    log("%d coordinate(s), %d jar(s): %s" % (len(seen), len(written), ", ".join(sorted(set(written)))))


if __name__ == "__main__":
    main()
