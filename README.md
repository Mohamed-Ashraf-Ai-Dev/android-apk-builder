# android-apk-builder

A sample, not a service. This repository is a working proof that a `project.zip` can become a debug Android APK on GitHub Actions with no Gradle and no Android SDK download. Its inputs are two synthetic sample projects that live in this repository, and its output is a throwaway debug APK signed with the public Android debug key. Nothing here is meant for a real project yet, and nothing here is ready to accept a real signing key.

The pipeline is the one the build tools themselves use, called directly:

```
project.zip -> aapt2 compile -> aapt2 link -> javac / kotlinc -> d8 -> zipalign -> apksigner -> app-debug.apk
```

## Where the tools live

Everything that makes a build work is in this repository, and nothing depends on an Actions cache. A cache is evicted after about a week of not being read, and a build that quietly gets slower, or a signing key that quietly disappears, is worse than one that always costs the same.

- `tools/build.sh` drives the pipeline. `tools/resolve_deps.py` turns Maven coordinates into jars. `tools/config.py` validates `build_config.json`. All committed here.
- The Android SDK, the build tools (`aapt2`, `d8`, `apksigner`, `zipalign`), `android.jar` and a JDK (25 on the current image) are already installed on GitHub's `ubuntu-latest` runner before the job starts. A Java build downloads nothing at all. If a project asks for a platform that is not on the image, the workflow asks `sdkmanager` for that one platform and nothing else.
- The Kotlin compiler is the only tool the runner does not have. It is attached to this repository's release `toolchain-kotlin-2.5.0`, pinned by version and checked against a sha256 that is written into the workflow, so a corrupted or swapped download fails the build instead of being used.

Why a release asset and not a committed directory: `kotlin-compiler-2.5.0.zip` is 91,490,731 bytes (87.3 MiB). Committed to git it would be in every clone forever, including a clone from a phone, and every future change to it would add another copy to history. Release assets are never evicted and are fetched only by a build that actually contains `.kt` files. If the asset is missing the build stops and says so; it never falls back to "latest".

## What goes in project.zip

Five things, at the root of the zip:

| # | Path | What it is |
|---|------|-----------|
| 1 | `src/` | `.java` and/or `.kt` files in package structure, for example `src/com/myapp/MainActivity.java` |
| 2 | `AndroidManifest.xml` | package name, version, permissions, activities, services, receivers |
| 3 | `res/` | `layout/`, `values/` (`strings.xml`, `colors.xml`), `drawable/`, `mipmap/` |
| 4 | `dependencies.txt` or `libs.json` | Maven coordinates, one `group:artifact:version` per line; private jars go in `local_libs/` |
| 5 | `build_config.json` | debug or release, apk or aab, minSdk/targetSdk |

Optional extras: `lib/<abi>/*.so` is copied into the APK as-is, and `local_libs/*.jar` is compiled against and dexed.

A zip that wraps everything in one top-level folder also works.

`build_config.json`:

```json
{
  "build_type": "debug",
  "output": "apk",
  "min_sdk": 24,
  "target_sdk": 35,
  "version_code": 1,
  "version_name": "1.0",
  "java_source": "17",
  "java_target": "17"
}
```

### Release builds: the key travels inside the project zip

`build_type` accepts `release`. A release build signs with a keystore that comes in **inside the project zip**, in the `signing` block of `build_config.json`:

```json
{
  "build_type": "release",
  "signing": { "keystore_path": "release.jks", "store_password": "...", "key_alias": "...", "key_password": "..." }
}
```

`tools/config.py` reads it, writes the keystore and both passwords to 0600 files under the work directory, and prints only their paths - no secret value reaches the log. It refuses a release build with no `signing` block rather than quietly signing with the debug key.

**The cost of this design, stated plainly:** the zip is uploaded to this repository, so the keystore is in this repository for as long as the build runs, and this repository is public by its owner's decision.

- **The public route is fixture-only, and there is no condition on that.** A `project_url`, a committed `input/project.zip`, and delivery as a public release asset are for the synthetic samples and a throwaway key. `cleanup.yml` existing does not change it, and nothing else here lifts it.
- **Cleanup is not confidentiality.** `cleanup.yml` deletes old workflow runs and their artifacts. That is housekeeping, and it removes the copies you can see. Deleting a run, rewriting a branch or expiring an artifact does not make a key that was published safe: a fork, a cache, a log, a download or an index may already hold it, and none of them is reachable from this repository.
- **A real key goes through a private route, and this is not one.** A real keystore needs a private repository or a private input route so the archive is never public, the platform's own secret store rather than a key carried inside the archive, and private delivery to the person who asked. None of those exist here yet.

### AAB

`output` accepts `aab`. The pipeline builds the bundle with bundletool, the second tool it fetches and pins exactly like the Kotlin compiler: version `1.17.2`, sha256 `2d4ad908faea64047c1cc9cb747e6aa667c6ab192e09607bd16b67246a8cd6ae`, from the official release, nothing cached, fetched only when the output is an aab. Resources are linked with `--proto-format` (a bundle carries a protobuf manifest and `resources.pb`), and the module zip carries those entries at its **root** - `manifest/AndroidManifest.xml`, `resources.pb`, `dex/`, plus `res/`, `assets/` and `lib/` when the project has them - because bundletool reads the module from the zip root and rejects a module wrapped in a directory of its own name.

`bundletool build-bundle` writes the bundle **unsigned**: it has no signing inputs and refuses the flags that look as if it has them. `jarsigner` signs the `.aab` afterwards with the same signing inputs, which is the tool Play documents for a bundle, and `jarsigner -verify` must then print `jar verified` before the pipeline goes on. `bundletool validate` proves it is a bundle and not a zip with the right name.

Then it proves the bundle round-trips: `bundletool build-apks --mode=universal` must produce a universal APK, and that APK must pass `apksigner verify`. Both the `.aab` and the universal APK are published, because **an AAB cannot be installed on a device** - it is for upload only, and the universal APK is the installable one.

The samples build as debug. Debug builds are signed with `signing/debug.keystore`, which is committed on purpose. It is the standard public Android debug key (alias `androiddebugkey`, password `android`), it is not a secret, and having one fixed key is what lets build N+1 install over build N on the same phone. Never ship anything signed with it.

## Dependencies: what is supported, and what is refused

`dependencies.txt` (one coordinate per line, `#` comments) or `libs.json`:

```json
{
  "dependencies": ["com.google.code.gson:gson:2.11.0"],
  "repositories": ["https://jitpack.io"]
}
```

`tools/resolve_deps.py` downloads each POM, follows parent POMs for properties and `dependencyManagement`, and walks the transitive compile/runtime graph. Default repositories are Google's Maven (`dl.google.com/dl/android/maven2`) and Maven Central; anything in `repositories` is tried first.

- **`jar` packaging: fully supported.** Downloaded, put on the compile classpath, dexed.
- **`aar` packaging: supported only for its code.** `classes.jar` and `libs/*.jar` are used. If the AAR also carries `res/`, `assets/`, `jni/`, `proguard.txt`, a non-empty `R.txt`, or a manifest that declares components, permissions or features, **the build stops and names the library**. Merging those is Gradle's job. A resolver that dropped them would hand you an APK that compiles, installs and then crashes on a missing resource, and that is worse than a refusal.
- **`.aar` in `local_libs/`: refused**, for the same reason.
- **`output: "aab"`: supported, and exercised end to end.** A dispatched run on 24 Dec 2026 (run `51548361326`, head `791c69bb`) produced `app-debug.aab`, 306,448 bytes, sha256 `014d6f33da2e1034794fba1a248d5a9b22e50e75ca7990beb67e97cdd8492ec9`, signed by `jarsigner` and verified, with a universal APK of 311,713 bytes built from it and checked by `apksigner verify` (see [AAB](#aab)). It was a **debug** bundle: the sample carries no signing block, and `tools/config.py` refuses a release build without one. The **release** branch is proven separately, without putting a key in this repository: the `prove-release-aab` workflow generates a throwaway key in the run, packs it inside a temp project, builds `app-release.aab` with it (306,453 bytes, sha256 `37701b4e76647c140d6e245fc30feeaad337bc83a4e1760f24240499c00b235b`, signed by that key and verified, validated by bundletool) and deletes it on exit - see `tools/prove-release-aab.sh`. What that proves is the path, not a release: no particular key is proven and no Play upload is proven. Getting to the first successful debug run took three failed ones, all three on defects in `tools/build.sh` rather than on the runner: build-bundle refused the signing flags, the module was zipped one directory too deep, and the jarsigner alias sat in the wrong argument position.
- **`.cpp` / `.c` sources: refused.** There is no NDK or CMake in this pipeline. Prebuild the `.so` and drop it in `lib/<abi>/`.

## Running a build

Three ways, all in the Actions tab:

1. **Run it with no input at all.** It packs `sample/` and builds that. This is the supported way to use this repository today, and it is how the pipeline proves itself on every change.
2. **Build the Kotlin sample** with `project_path` set to `sample-kotlin`.
3. **Point it at an archive.** The workflow also accepts a `project_url`, or an `input/project.zip` committed to the repository. Both of those take whatever is in the archive and publish the result as a release asset, so they are only safe for content that is already public. They exist for the samples.

`project_path` builds any other directory in the repo (`sample-kotlin` for example).

`.github/workflows/smoke-test.yml` is a separate, hand-started workflow that installs a built APK on an Android emulator, launches the activity, checks its log line and saves a screenshot. The build workflow does not depend on it.

Each run produces:

- `app-debug.apk` as a workflow artifact,
- a GitHub Release `build-<run number>` with the APK attached, and a permanent download link of the form
  `https://github.com/<owner>/<repo>/releases/download/build-<n>/app-debug.apk`,
- `out/build-info.json` with size, sha256, versions and the wall-clock build time.

## For real projects

None of this is built yet, and this repository is not the place to do it against a real key. A real project needs a private repository or a private input route so the archive is never public, secrets supplied by the platform's own secret store and never carried inside the archive, and artifacts delivered privately to the person who asked for them. Until those three exist, treat this as the sample it is: synthetic inputs, a throwaway debug key, and outputs that anyone can download.

## Measured times

Real numbers from real runs on 22 December 2026, read from the job's own step timestamps, not estimated. The runner was `ubuntu-26.04` with `ANDROID_SDK_ROOT=/usr/local/lib/android/sdk`, build-tools `34.0.0 35.0.0 35.0.1 36.0.0 36.1.0 37.0.0`, platforms `android-34` through `android-38.0-beta1`, and Temurin JDK 25.0.5.1.

| project | run | compiler fetch | `tools/build.sh` | whole job |
|---------|-----|----------------|------------------|-----------|
| `sample/` (Java) | first | none | 15 s | 28 s |
| `sample/` (Java) | repeat | none | 15 s | 29 s |
| `sample-kotlin/` (Kotlin) | first | 5 s | 21 s | 38 s |
| `sample-kotlin/` (Kotlin) | repeat | 4 s | 26 s | 44 s |

There is no cold and warm run, by design: nothing is cached, so a build costs the same on the thousandth run as on the first, and nothing can expire. The repeat runs above are the proof of that: the second Java run landed within a second of the first, and the second Kotlin run within six, which is runner noise and not a cache warming up.

Inside `tools/build.sh` for the Java project: toolchain check 2 s, `aapt2` resources 3 s, `javac` 1 s, `d8` 7 s, signing 1 s. `d8` is the slowest step, and it is slow because it is dexing the dependency jars too, not only your code.

Two builds that came out of this pipeline, for reference:

- Java sample: <https://github.com/Mohamed-Ashraf-Ai-Dev/android-apk-builder/releases/download/build-3/app-debug.apk> (312 KB, sha256 `eb773f9d954c5c457e767291eb91017afaea7f20675599a5313b4b8791ce0ad0`)
- Kotlin sample: <https://github.com/Mohamed-Ashraf-Ai-Dev/android-apk-builder/releases/download/build-4/app-debug.apk> (760 KB)

### It actually runs

`smoke-test.yml` installed the Java build on an Android 11 (API 30, x86_64) emulator, started `MainActivity`, and read back its log line:

```
I BUILDERTEST: BUILDERTEST OK {"built":"without Gradle","package":"com.mohamed.buildertest","android":"11","sdk":"30","abi":"x86_64","version":"1.0 (1)","gson":"123 bytes of json"}
```

![the sample app running](docs/emulator.png)

That line is printed only after Gson, a jar that had to be resolved from Maven, compiled against, dexed and loaded at runtime, has produced the JSON. A missing jar or a broken dex step fails before the text appears.

## Running it locally

```bash
export ANDROID_SDK_ROOT=/path/to/android-sdk     # needs platforms/android-35 and build-tools/35.0.0
export KOTLIN_HOME=/path/to/kotlinc              # only for projects with .kt files
bash tools/pack.sh sample work/project.zip
PROJECT_ZIP=work/project.zip bash tools/build.sh
```

`tools/scan-secrets.sh` scans the tree for credentials, keys and personal contact details and fails if it finds any. Run it before pushing. No workflow runs it: it is a check you run, not one CI enforces.

## Limits worth knowing

- APK and AAB, and the AAB path has produced a bundle in a dispatched run: 306,448 bytes, signed, with a universal APK round trip. No NDK, no AAR resource or manifest merging, no build variants, no product flavours, no resource shrinking, no R8 shrinking beyond what `d8` does, no instrumentation tests, no signing config rotation.
- One module per project. There is no multi-module graph.
- `aapt2` compiles resources; anything that expects `gradle`'s `androidTest`, `test`, `flavor` or `buildConfig` fields is not generated.
- Kotlin builds pay the compiler download and about ten extra seconds of `d8` on the Kotlin standard library.

## Note on Ruu

[Ruu](https://github.com/Mohamed-Ashraf-Ai-Dev/ruu-lang) already builds Android APKs itself, with no SDK and no Gradle, in 6 to 16 seconds: it writes the manifest, the resource table, the zip and the signature itself, and uses `zig cc` as the linker. This repository is for Java and Kotlin projects that are not built with Ruu. It is not a replacement for Ruu's own build.
