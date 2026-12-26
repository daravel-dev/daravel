# Contributing to Daravel

Thanks for helping. Design discussion is as welcome as code: open an issue
to propose a change of behaviour or API before sending a large pull request.

## Workspace

Daravel is a Dart pub workspace (SDK `^3.14`, pinned for maintainers in
`.fvmrc`; use `fvm dart …` when the `dart` on your `PATH` is older).

| Path | Package |
| :-- | :-- |
| `packages/daravel` | the framework (`lib/src/<module>`, one barrel `lib/daravel.dart`) |
| `packages/daravel_test` | testing toolkit and the Laravel conformance contracts |
| `packages/daravel_lints` | AST lint rules (`dartisan lint`) |
| `packages/dartisan_cli` | the CLI, generators and `dartisan new` templates |
| `apps/daravel_starter` | reference application; its tests are the end-to-end spec |
| `bench` | benchmark harness |
| `docs/guide` | user documentation (parts generated, see below) |

```bash
dart pub get                                         # once, at the repository root
```

## Before you push

Every pull request must keep these green (CI runs them on Linux and Windows
in the pull request's own run, and on Linux, Windows and macOS in the merge
queue, before anything reaches `main`):

```bash
dart format --output=none --set-exit-if-changed .
dart analyze --fatal-infos
dart run tool/docs/generate.dart --check
dart run tool/models.dart --check         # the models in TLA+, see below
(cd packages/daravel && dart test)        # includes conformance, security, parity, architecture
(cd packages/daravel_redis && dart test --tags storm)   # answers in an outage, with what it measured
(cd packages/daravel_lints && dart test)
(cd packages/daravel_test && dart test)
(cd packages/dartisan_cli && dart test)
(cd apps/daravel_starter && dart test && dart run bin/dartisan.dart lint)
```

Run tests from inside each package directory. `DARAVEL_E2E=1` enables the
`dartisan new` end-to-end test in `packages/dartisan_cli`.

A test that starts a script of the workspace as a process of its own uses
`dart <script>` or `runDartScript`, not `dart run`: `dart run` points the
workspace's `.dart_tool/native_assets.yaml` at a copy of the SQLite library
that it deletes when it ends, so every process started after it fails to
load SQLite. For the same reason, do not start a `dart run` or a second
`dart test` in the same checkout while a suite runs.

Recovery scenarios on real drivers (a cancelled wait for a connection, a
worker that is killed) carry the tag `resilience` beside `integration`:
`DARAVEL_TEST_PG=postgres://… dart test --tags resilience` in
`packages/daravel`, `DARAVEL_TEST_MYSQL=mysql://…` in
`packages/daravel_mysql`. A scenario that is not handled yet is skipped
with its issue; `--run-skipped` shows how it fails.

### CPU and memory per request

A pull request that touches `packages/daravel`, `packages/daravel_mysql`,
`packages/daravel_native`, `bench`, `pubspec.lock`, `tool/perf_gate*.dart` or
the workflow itself also runs the performance gate
(`.github/workflows/perf-gate.yml`). It measures what requests of a
Chirper-like application cost (a page of 50 chirps with their authors, one
chirp, a plain JSON response, a validated POST), on the pull request and on the
base it is merged into. The routes run on SQLite in process, through the
PostgreSQL and the MySQL client against servers that answer from a recording,
and on the native engine with its released core. Two of them also come through
`dart:io` on a socket, and one, on both engines, with a new connection for each
request, so that accepting a connection and framing HTTP are measured too. Two
more routes save a model (one row created, one row updated by its key), through
both clients, in process and behind the native engine. Nothing is stored between
runs, and the runner's speed and load do not matter:

| | What is counted | Repeats to within | Fails above | Label that accepts it |
| --- | --- | --- | --- | --- |
| CPU | instructions, with Valgrind's Callgrind | 0.3%, with a new connection for each request 0.6% | +2% | `perf-regression-accepted` |
| Allocation | bytes a request allocates in the heap | 0.01% | +2% | `memory-regression-accepted` |
| Held | bytes that stay after 10,000 requests and full collections, for each request | 0.02 bytes in the heap, 3 in malloc | 1 more in the heap, 8 more in malloc | `memory-regression-accepted` |

A change of what is allocated can move garbage collection from one route to
another, which changes instructions by up to about 0.3%, so a result near that
threshold can flip. The job summary shows every route either way, and names the
classes of what is held when a route fails for it. The workload is
`bench/bin/perf_gate.dart`, and the gate builds the pull request's copy of
it (with `bench/perf_gate/` and `bench/pubspec.yaml`) on both revisions.

What is held is compared with the base, so a leak that is there already does
not fail a pull request; the table shows it. A map that grows does so by
doubling: one that grows with every route shows on some of them and not on each.

Run it locally on Linux x64 with `valgrind` and a C compiler installed
(`sudo apt-get install valgrind` on Ubuntu); it compares the working tree,
uncommitted changes included, with its merge-base with `origin/main`
(about a minute and a half on four recent x64 cores):

```bash
dart run tool/perf_gate.dart                    # or --base=<rev>, --runs=3
dart run tool/perf_gate.dart --measure=memory   # needs neither valgrind nor cc
dart run tool/perf_gate.dart --parts=native,pgsql
dart run tool/perf_gate.dart --base=HEAD --plant=listener  # does it find a leak?
```

When the extra cost is intended (a security check, a feature that has to
do more work), say why in the pull request and add the label: the gate runs
again, reports the numbers and passes. The label is read from the pull
request's event, so adding or removing it starts a new run. When the gate
cannot measure at all, it ends with exit code 2 and the summary shows the first
lines of the error: most often the base does not build the pull request's
`bench/bin/perf_gate.dart` because the workload uses an API the pull
request adds. Keep the workload buildable on the base (use the new API in
it in a later pull request), or add both labels. A pull request that changes the
text of a statement has to record the new one
([bench/README.md](bench/README.md#the-recorded-servers)). Callgrind's dumps are
in the job's artifact; `callgrind_annotate callgrind.out.1` lists the
functions a route's instructions went to (`.1` is the first route).

### A test that fails now and then

`tool/release/repeat.dart` runs the tests of a package again and again and
lists which failed, how often and in which rounds. What follows the package
goes to `dart test`:

```bash
dart run tool/release/repeat.dart --times=20 packages/daravel test/server/serve_swap_test.dart
dart run tool/release/repeat.dart --load=16 packages/daravel test/http   # beside 16 busy processes
```

`--limit=<minutes>` ends it early, `--shard=2/4` takes a part of the
package's test files, `--json` gives one document. On a machine shared with
others, start it with `taskset -c 0-3`: the number of suites at once
follows from the processors it may use, unless the package's
`dart_test.yaml` sets it.

### Models in TLA+

The coordinator, the broadcasting servers, the PostgreSQL client, the shared reads
of MySQL and the Redis queue have models in `packages/*/test_models`, drawn by hand from the code. The
`stamps.txt` of a model names the functions, SQL and scripts that its steps
stand for. When one of them changes, `dart run tool/models.dart --check` is red
in CI and names the steps: look whether each still does what the code does, change the model
where it does not, run its `check.sh` (Java 11), and `mutants.sh` too when you
changed the model, and then `dart run tool/models.dart --stamp=<model>`. A new
function that a listed one calls gets a line of its own.
`.github/workflows/models.yml` then runs that model with its mutants; it is
not a required check.

### Secrets and local files

The repository is public, and a commit that was pushed stays readable
after the file is deleted. Three things keep secrets and local files out:

- GitHub refuses a push that holds a secret it knows (push protection).
- CI runs `dart run tool/tracked_files_check.dart`: no environment file
  (`.env`, `.env.*` other than `.env.example`), key, credentials file,
  database, nor a file the maintainers keep local is tracked, also when it
  was added with `git add -f`. It goes by the name of the file, and
  `tool/tracked_files.dart` has the list. It reads the files of the tree:
  a file that one commit of a pull request adds and a later one removes
  is not seen there.
- A hook runs the same check on the files the commits about to be pushed
  add, before they leave the machine, also when a later commit of the
  push removes the file. It is opt-in, once in each clone:

  ```bash
  git config core.hooksPath tool/hooks
  ```

  With this setting git runs the hooks of `tool/hooks` of the tree that
  is checked out and no longer the ones in `.git/hooks`; on a branch
  without `tool/hooks` (`1.x`) no hook runs. The hook needs `dart` on
  `PATH` and refuses the push without it; `git push --no-verify` pushes
  without the hook.

A secret that was pushed all the same is to be revoked first; taking it
out of the history comes second.

## Rules of the codebase

- **Strict analysis** (`strict-casts`, `strict-inference`, `strict-raw-types`
  and the lints in `analysis_options.yaml`) with no ignores.
- **No reflection and no build-time code generation**: everything Laravel
  discovers automatically is an explicit registration (`bootstrap/*.dart`).
- **Module boundaries** in `packages/daravel/lib/src` are enforced by
  `test/architecture_test.dart`; a new cross-module import needs a deliberate
  entry there.
- **Laravel-facing formats are contracts.** Error bodies, pagination and
  resource JSON, tokens, hashes, `Crypt` payloads, dates and shared table
  schemas are locked by `packages/daravel/test/conformance`. Changing one
  requires updating `LaravelContract` (with the Laravel source it comes from)
  and a design decision (ADR).
- **Public API changes** update `parity.yaml` when a Laravel equivalent
  exists (`test/parity_test.dart` checks every symbol) and the guide in
  `docs/guide`. Code samples in the guide come from
  `packages/daravel/test/docs/guide_examples_test.dart` regions: edit the
  test, then run `dart run tool/docs/generate.dart`.
- **The API surface** of each package is listed in `api/<package>.txt`,
  generated by `tool/api/surface.dart`: one sorted line per fact, each
  starting with a key (a prefix and a qualified name) that no other line
  of the package has.
  - `lib <library> <name>`: a top-level library exports the name
    (`(from <package>)` when another package declares it).
  - `type <name> ...`: a type with its modifiers and supertypes
    (`on` and `implements` sorted by name, `with` in declaration order,
    which matters). A supertype the package does not export (private, or
    public but in no top-level library) is replaced by its own
    supertypes, and the members it gives are listed once, under the
    nearest exported type that inherits them, so no private name
    appears.
  - `ctor <type>.<name> [const] generative|factory`: a constructor
    (`<type>.new` for the unnamed one).
  - `member <type>.<name> ...`: a field, getter, setter (`<name>=`),
    method, operator or enum value, with its kind and return type, e.g.
    `member Request.queryInt method -> int`.
  - `top <name> ...`: a top-level function, variable, getter or setter.
  - One line per parameter right after its constructor, method or
    function, keyed by index for a positional parameter (its name is not
    part of the API) and by name for a named one:
    `member Request.queryInt(1) optional int = 0`,
    `top configure(verbose:) required bool`.

  Lines end in `[deprecated]` and `[experimental]` tags. Private names and
  declarations marked `@internal` or `@visibleForTesting` are left out.
  The generator fails when two lines share a key, a type does not
  resolve (run `dart pub get`), a private name would appear or two
  libraries of a package export two declarations of one name. A change to
  a package's public API changes that file: run
  `dart run tool/api/surface.dart --write` and commit it with the change,
  so reviewers see what the API gains or loses in the diff. CI runs
  `--check`, which prints the lines that differ, as an error annotation
  and in the step summary, and fails the build, as the generator's
  self-test (`tool/api/surface_selftest.dart`) does.

  Two known limits: a public type that no top-level library exports gets
  no lines of its own, even when an exported signature names it, so a
  change to its members shows in no diff (export such a type, or keep it
  out of public signatures). And a default value that names a private
  declaration (`{Clock clock = const _SystemClock()}`) counts as a private
  name, so the generator refuses it: give that declaration a public name,
  or default to `null` and resolve it in the body.
- **Code examples** (the guide, the READMEs, the landing page of
  daravel.dev) follow [docs/contributing/examples.md](docs/contributing/examples.md):
  Laravel's names, Daravel's typed APIs, code that compiles. That page also
  says which test each kind of example comes from.
- **Translations** (`docs/guide/id/`) name their English page on line 1
  (`<!-- source: routing.md -->`). Line 2 holds a stamp for the opening
  text, including the title. Each heading from `##` to `######` has a stamp
  directly below it (`<!-- sha256:3f2a9c1b7d4e -->`) covering that English
  heading and its body up to the next heading. Write headings as `## Title`
  (setext headings are not supported), with a blank line between a heading
  and a heading right under it: then edits to two different sections touch
  lines git merges independently. `--check` reports a page, English or
  Indonesian, left with a merge conflict, and `--stamp` refuses to stamp
  one.
  `dart run tool/docs/generate.dart --check` names the sections to update.
  Keep the heading levels and code blocks in sync. Once you have translated
  all changes, run `dart run tool/docs/generate.dart --stamp=id/routing.md`
  and regenerate the guide. If you cannot write the Indonesian text, say so
  in the pull request. Generated samples and the release number are ignored.
  Pages without a translation are only listed, and the site shows them in
  English with a notice. The repository, package and app READMEs follow the
  same process, for example `--stamp=packages/daravel/README.id.md`.
- **Domain time** reads `Clock.now()` so tests can freeze it.
- **Security fixes** get a regression test in
  `packages/daravel/test/security`; report vulnerabilities privately as
  described in [SECURITY.md](SECURITY.md).
- Every public API has a doc comment and a test.

## Commits

- Write commit messages in English, imperative mood, explaining why.
- Sign off every commit (Developer Certificate of Origin):
  `git commit -s` adds `Signed-off-by: Your Name <you@example.com>`.
- Add a line to the `Unreleased` section of [CHANGELOG.md](CHANGELOG.md) for
  user-visible changes, under `### Added`, `### Changed` or `### Fixed`
  (the section and its headers stay on `main`; do not add them again).
  A change that makes a name public also names it, in backticks, under
  "Upgrading can change what an application sees" (`### Upgrade notes` of
  a fragment), since it can clash with an application's own classes. CI
  checks this (`dart run tool/changelog_check.dart`): it compares the
  `lib` lines of `api/*.txt` with those at the tag of the last release, so
  the surface files have to be up to date, and the tag present
  (`git fetch --tags`). Names of a new package or a new library of one are
  exempt: no application imports it yet.

## Branches and releases

Daravel follows Laravel's branch model, one branch per major version:

- `main` is where development happens.
- `1.x` is the release line, and the only one: Daravel stays on 1.x and
  no 2.0 is planned. It is fast-forwarded to every `v1.*` release tag (the
  release workflow does this; not to a pre-release such as
  `v1.28.0-rc.1`), so `1.x` and `main` hold the same code.
- A breaking change ships only in a 1.x minor release, never in a patch.
  It comes with a `- Breaking:` note under `### Upgrade notes` of its
  changelog fragment, a `dart fix` (`fix_data.yaml` in the package's `lib/`)
  when the change is mechanical, and a deprecation for at least one minor
  release first when keeping the old API is cheap. Nothing in the release
  tooling stops a fragment with a `- Breaking:` note from going into a
  patch release: whoever cuts a patch checks the fragments for one.
- Releases are tags `vMAJOR.MINOR.PATCH[-pre]`. Pushing one publishes the
  packages to pub.dev (`publish.yml`) and creates the GitHub release with
  the notes of that version from CHANGELOG.md (`release.yml`; of notes
  over 100,000 bytes, a line with a link to CHANGELOG.md at the tag and
  then their beginning).
- A breaking change never ships in a patch release. Its upgrade note
  starts with `- Breaking: ` (under `### Upgrade notes` of its fragment),
  and `tool/release.dart` (and its preview) refuses a patch release while
  a fragment in `changelog.d/` or a note under `## Unreleased` of
  CHANGELOG.md holds one, naming the file and line.
- Before a minor release, `dart run tool/release/gates.dart` checks what a
  release has to hold (`--list` names each gate): `pass`, `fail` or
  `not-run`, with its number, and the exit code 0 only when every gate
  passes. What could not run (no `valgrind`, a skipped or missing test, the
  time limit) is never a pass. It takes hours, so it works in parts:
  `--only=perf,swap`, `--shard=2/4` for the suites, `--rounds=1`,
  `--limit=<minutes>`. The results of a commit are kept in `build/gates/`
  and not run again, so the same command goes on where it stopped; copy the
  files of a macOS and a Windows machine there, and `--report` shows the
  whole. A failure stays until `--fresh`, and the report mentions both that
  and the rounds that were stopped or interrupted. The suites skip what needs a server unless
  its variable is set (`DARAVEL_TEST_PG` and the others in ci.yml).
- Never publish a package by hand before the versions it depends on are on
  pub.dev: pub.dev analyses a package as soon as it is published, and one
  whose dependencies cannot be resolved keeps a 50/160 score until its next
  release. A new package is published by hand only after the workflow has
  published its dependencies, then gets automated publishing enabled.
  `dart run tool/publish_checks.dart --ready packages/<package>` asks
  pub.dev whether they are there.
- Every published package needs an `example/` and a step in the one
  publish job of `publish.yml`, after the steps of the workspace packages
  it depends on. CI and `tool/release.dart` check both
  (`dart run tool/publish_checks.dart`).
- The release workflows run what they pin: every `uses:` in `publish.yml`,
  `release.yml` and `ci.yml` names a commit SHA (with the tag as a
  comment), and `publish.yml` publishes from one job without artifacts.
  Both are checked by `tool/publish_checks.dart`. The 1.27.1 release is why:
  `dart-lang/setup-dart`'s floating `@v1` changed its reusable publish
  workflow to pass the archive between jobs under one artifact name, so
  the packages published in parallel uploaded each other's archives, and
  only 4 of 22 were published. A re-run did not repair it: the artifacts
  of the attempts piled up and the newest upload was not the one
  downloaded. To move a pinned action, update the SHA and the comment
  together, after reading what changed.
- The packages not yet released have their publish steps last, after
  every released package (as their dependencies allow); a new package's
  step goes there too, so a package whose automated publishing is not yet
  enabled cannot hold back the released ones. One released package is
  among them: `daravel_redis` depends on `daravel_horizon`, so those two
  come first of the group and only `daravel_horizon` can hold it back.
- If a release's `publish.yml` run fails partway:
  1. Read the failed step's log; do not delete or move the tag.
  2. Fix the cause outside the run: enable automated publishing for the
     package on pub.dev, publish by hand a new package that the failed one
     depends on (pub.dev refuses a package with a dependency it does not
     have), or wait out a pub.dev outage. A problem in the
     package itself is not fixed under the same tag: report it and release
     a patch.
  3. Re-run the whole workflow (`gh run rerun <id>`, not single jobs).
     `verify` marks every version already on pub.dev as published, its
     dry-runs check the rest again, and `publish` runs only their steps,
     with a fresh token each. There are no artifacts, so there is nothing
     to clean up first.
  4. Check every package's version on pub.dev
     (`https://pub.dev/api/packages/<package>/versions/<version>`).

  `release.yml` (the GitHub release and fast-forwarding `1.x`) does not
  depend on `publish.yml` and does not need re-running.

Projects that depend on Daravel through git can pin the release line with
`dartisan new --source=git --ref=1.x`.

By contributing you agree that your contributions are licensed under the
[MIT license](LICENSE).
