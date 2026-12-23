# Releasing the native core

The libraries that `core: true` bundles (`hook/build.dart`) come from CI,
never from somebody's machine. The package holds only their SHA-256 sums,
in `lib/src/hook/core_pins.dart`. The build hook stops the build when a file
has another sum.

**Owner of the Rust part: not decided yet.** Whoever it is needs write
access to the repository, `gh` signed in, and a second person who can do the
same when the owner is away. Without both, the 48 hours below are a wish.

## What is released

| Target | Built | Loaded from Dart, one request served | Released |
|---|---|---|---|
| Linux x64, arm64 (glibc 2.28 or later) | yes | yes, also on glibc 2.28 itself and in an image `FROM scratch` with Dart's `/runtime` | yes |
| macOS arm64, x64 | yes | yes | yes |
| Linux x64, arm64 (musl) | yes | **no: there is no Dart SDK for musl** | no |
| Windows x64 | yes | yes | **no: the idle helper is a stand-in** |

In a run of "Native core" the job "Load … (NOT LOADED, no Dart SDK for
musl)" fails for each musl target. That is meant so, and does not fail the
run. The summary of the run lists what became of every target. Where nothing is released, `core: true`
bundles nothing and the server says at its start that it uses `dart:io`.

## A release

1. **A pull request** with the change and a new `version` in
   `native/Cargo.toml`. Run `cargo check` in `native/` and in `native/fuzz/`:
   both `Cargo.lock` files name the version. "Native core" (with Daravel's
   HTTP and WebSocket suites on the core) and "Native crates" have to pass. A
   crate that is new or moved needs its section in `THIRD_PARTY_NOTICES.md`;
   the check says which. To run it yourself, in the root of the repository:
   `dart run tool/native_notices.dart`, after `cargo fetch --locked` in
   `native/`.
2. **Tag the merged commit** and push the tag:
   `git tag -a native-core-v0.2.0 -m "Native core 0.2.0" <commit>`, then
   `git push origin native-core-v0.2.0`. CI builds, loads, signs, and makes
   a **draft** release.
3. **Press "Publish release"** on that draft, after a look at the run's
   summary: four targets "yes", and the commit is the one you tagged. From
   now on the files must never change: packages are pinned to them. A mistake
   gets a new version.
4. **Pin it.** In `packages/daravel_native`: `dart run tool/pin_core.dart
   0.2.0`. It fetches the files, compares the sums and lets `gh attestation
   verify` say that CI built each from that tag, at the commit the tag names
   now. Open a pull request with the changed `core_pins.dart`. With the first
   release, it also takes out "No library has been released yet" in the guide
   (`docs/guide/deployment.md`) and the package's README, both also in
   Indonesian. "Native pins" repeats the check and serves a request with the
   library the hook fetched.
5. **Release Daravel** as CONTRIBUTING.md says. Before its tag, start "Native
   pins" by hand on that branch: it fails when the Dart code has moved on and
   the pinned library no longer fits. Applications get the new core with the
   new version of the package, not before.

A Linux library needs nothing but glibc: `libgcc` is linked in, because the
`/runtime` of Dart's image has no `libgcc_s.so.1`. `build.sh` fails when a
library needs more, or a glibc after 2.28.

To compare a Linux library with one of your own, run
`native/release/build.sh linux-x64 <directory>` at the tag: it needs only
Docker, and two builds have had the same sum.

## A security fix within 48 hours

The clock starts when we know: a report (SECURITY.md), a red "Native fuzzing"
or a red "Native crates". The hours are limits, not estimates.

| By hour | Who | What |
|---|---|---|
| 4 | owner | Confirm it. Open a draft security advisory on GitHub (Security, Advisories). If it is being used already, publish the way out now: `HTTP_NATIVE_BACKEND=relic` or `DARAVEL_ENGINE=io` and a restart, without a new build. |
| 24 | owner | The fix and a test that failed before it, in the advisory's private fork. **GitHub runs no Actions there**, so run them yourself: `cargo test --locked` in `native/`, `native/fuzz/run.sh 600`, and `build.sh` and `load.sh` in `native/release/` for `linux-x64`. |
| 30 | second person | Read the fix, merge the advisory's pull request. It is public from here: go on at once. |
| 36 | owner | Steps 2 to 4 above, on `main` and on the release branch that gets the patch. |
| 48 | whoever releases Daravel | Step 5 as a patch release, then publish the advisory with the fixed version. |

- An advisory in a crate that does not concern us: ignore it in
  `native/deny.toml` with the reason and the date, in a pull request.
- Leave the old release where it is: without its files, builds that are
  pinned to it stop. The advisory is what moves people on.
- A red job that has nothing to do with the fix does not get an exception in
  the workflow. If a runner is down, say so in the advisory and wait.

## Who hears of a red night

GitHub writes about a failed nightly run only to the person who last changed
the `cron` line of the workflow. So the owner makes that change, in
`native-fuzz.yml` and `native-crates.yml`, when taking over. GitHub also
turns the schedule off after 60 days without a commit in the repository.

Logs and artifacts of this repository are public. A finding of the fuzzers is
therefore announced by its kind only, and the input and the log are
encrypted for the owner. The corpus is kept for the next night only after a
run that found nothing. For the encryption, once:

```bash
openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -subj /CN=daravel-fuzz \
  -keyout ~/daravel-fuzz.key -out native/fuzz/report-to.crt
```

Commit `report-to.crt`; the key never comes near the repository. Until the
certificate is there, a finding is announced and its input is **not kept**:
`native/fuzz/run.sh` on a machine of your own has to find it again.
To read one, take the artifact of the run and:

```bash
openssl cms -decrypt -binary -inform DER -in http.cms -inkey ~/daravel-fuzz.key | tar xz
```

## To set up once on GitHub

- A ruleset for tags `native-core-v*`: only the owner and the second person
  create them, and nobody moves or deletes one.
- Immutable releases (Settings, General), so that the files of a published
  release cannot be replaced.

None of the workflows has run on GitHub yet. Before the first tag, start each
once by hand and read what it did.
