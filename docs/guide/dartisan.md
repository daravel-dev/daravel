# dartisan

`dartisan` is Daravel's `artisan`. Install it once, then use it in any
project:

```bash
dart pub global activate dartisan_cli
dartisan new blog                       # or --template=minimal
cd blog && dartisan migrate --seed && dartisan serve --watch
```

Inside a project the global `dartisan` runs the project's own CLI,
`bin/dartisan.dart`, which knows your application and your own commands
(`bootstrap/commands.dart`). `dartisan <command> --help` lists a command's
options.

## Project

| Command | What it does |
| :-- | :-- |
| `about` | Versions, environment, drivers and paths |
| `doctor [--production]` | Checks configuration, database, storage, the port, the HTTP engine ("Native") and whether a singleton [takes what belongs to one request](architecture.md#service-container), in a project or in a build bundle: run it in the bundle directory, where only the checks of the source tree (`package_config.json`) are skipped, see [Deployment](deployment.md#vps-with-systemd-and-caddy) |
| `doctor --live [--url] [--token] [--queues] [--json]` | Asks the server running on this machine to diagnose itself (`DOCTOR_LIVE_TOKEN`): memory, readiness, the database pool, queues, each isolate's event loop lag and recent errors, see [Operations](operations.md#asking-a-running-server-doctor---live) |
| `profile <METHOD> <path> [--times] [--header] [--as] [--json-body] [--json] [--force]` | Where the time of one route goes: queries, CPU by function, waiting, see [Performance](performance.md#where-the-time-of-one-route-goes) |
| `key:generate [--show] [--force]` | Writes a new `APP_KEY` |
| `env:encrypt`, `env:decrypt`, `env:obfuscate` | Encrypted `.env` files, see [Configuration](configuration.md) |
| `adopt <laravel-path> [--check]` | Shares the database and keys of a Laravel app, see [Migrating from Laravel](migrating-from-laravel.md) |
| `down [--secret] [--with-secret] [--retry] [--refresh] [--status] [--except]`, `up` | Maintenance mode, see [Deployment](deployment.md#maintenance-mode) |
| `stub:publish` | Copies the generator templates into `stubs/` |
| `check [--fix [--force]] [--json] [--no-tests]` | Everything a change must pass, see [below](#checking-a-change) |
| `lint [--json] [--enable=rule] [--disable=rule] [--fix [--dry-run] [--force]]` | `daravel_lints` rules and registry checks; opt-in rules from `diagnostics:` in `analysis_options.yaml`. `--fix` applies the fixes the rules offer (the editor quick fixes), formats the files it changed, and undoes a file the fix broke; `--dry-run` prints the changes; it refuses files with uncommitted changes, or a project outside git, without `--force` |
| `security:audit [--target] [--format=terminal\|json\|sarif] [--output] [--severity] [--only] [--json-path]` | Black-box audit of a running server for deployment mistakes, see [Security](security.md#auditing-a-running-server) |
| `mcp:serve [--allow-write]`, `mcp:install` | Project context for AI coding agents over MCP, see [below](#ai-coding-agents-mcp) |
| `upgrade [--check] [--to] [--no-global] [--no-get]`, `self-update` | Move the project and the global CLI to a release, see [below](#upgrading) |
| `pub:list [--json]`, `pub:search <term> [--online]`, `pub:add <package...> [--yes] [--no-get]` | Find and install first-party packages, see [below](#packages) |
| `--version` (`-V`) | The version of the CLI or, in a project, of its framework |

### Checking a change

`dartisan check` runs what a change must pass, in this order, and exits 0
only when every step does:

| Step | What it runs |
| :-- | :-- |
| `request:sync`, `model:sync` | The typed input of form requests and the typed members of models are up to date (`--check` of each command) |
| `lint` | The rules and registry checks of `dartisan lint` |
| `format`, `analyze` | `dart format` (nothing is written) and `dart analyze --fatal-infos` |
| `names:sync` | `lib/app/names.dart` is up to date |
| `test` | `dart test`; `--no-tests` leaves it out |

```text
request:sync  passed   0.3s
model:sync    passed   6.1s
lint          passed   0.2s
format        failed   0.1s
  lib/app/http/controllers/post_controller.dart: not formatted
  Fix: dart format .
analyze       passed   3.0s
names:sync    skipped  no lib/app/names.dart (dartisan names:sync writes it from the routes)
test          passed   9.4s

Check failed: format.
```

A step that does not apply is skipped, with the reason: a project without
form requests, a database without the tables of the models (run
`dartisan migrate` first), or code that does not compile, which
`analyze` reports and which would stop `names:sync` and the tests. A
skipped step does not fail the check. As soon as one model has its table, a
model without one fails `model:sync`, with its table named: run
`dartisan migrate`, or check the `table:` of the model. (A model without the
`<dartisan:accessors>` region, or on a `connection:` of its own, is named and
does not fail.) `names:sync` compares with the routes of this machine's environment, so run the check with the same
`APP_ENV` everywhere.

`--fix` runs the safe fixer of a step that failed and checks it again: the
three sync commands, `lint --fix` and `dart format`. It never changes a file
with uncommitted changes, or anything outside a git work tree, because
`git checkout` could not undo that: the step stays failed, nothing of it is
written, and its line names the files. Commit or stash them, or add
`--force` to change them all the same. What an earlier step of the same run
wrote does not count. `dart fix` edits code you wrote, so it is named in the
finding and not run.

`--json` prints one document for scripts and AI agents:

```json
{
  "passed": false,
  "durationMs": 19100,
  "steps": [
    {
      "step": "format",
      "status": "failed",
      "durationMs": 143,
      "findings": [
        {
          "file": "lib/app/http/controllers/post_controller.dart",
          "line": null,
          "message": "not formatted",
          "fix": "dart format ."
        }
      ]
    }
  ]
}
```

`status` is `passed`, `failed` or `skipped`. A step also has `note` when
there is more to say (why it was skipped, for one) and `"fixed": true` when
`--fix` repaired it. `fix` is null when no command repairs the finding.

The global `dartisan` runs the check without compiling the application, so
code that does not compile is a finding with its file and line. The CI file
of a new project runs `dart run bin/dartisan.dart check` after
`cp .env.example .env` and `migrate`.

### Packages

`dartisan pub:add` (alias `install`) installs a first-party package and
wires it up: the dependency in `pubspec.yaml`, its `.with*()` call in
`bootstrap/app.dart`, its migrations and commands in the registries, and
its settings in `.env.example` (never in `.env`). The database and Redis
packages run `db:install` and `redis:install`.

```bash
dartisan pub:list                  # the first-party packages and what is installed
dartisan pub:search permission     # by name, alias or description
dartisan pub:search excel --online # also pub.dev
dartisan pub:add rbac activitylog  # several at once; rbac is an alias of permission
```

A name must match a package or an alias exactly: a mistyped `daravel_…`
stops with "Did you mean …?". Any other name is taken for a package of
pub.dev, also a mistyped alias: it goes through `dart pub add` after you
confirm it, or at once with `--yes`.
Without a terminal, `pub:add` never asks: an ambiguous name exits with
code 64. A project on a local checkout (`dartisan new --path-deps` or
`--path`) gets the package from the same checkout, the database and Redis
packages (`db:install`, `redis:install`) too.

### Upgrading

`dartisan upgrade` moves a project to the latest release on pub.dev: it
moves every Daravel package in `pubspec.yaml` (`daravel`, `dartisan_cli`,
`daravel_test`, `daravel_lints` and the driver packages) to that version,
runs `dart pub upgrade`, and activates the same version of the global
`dartisan`. A caret or a range becomes `^<version>`; a package pinned to
an exact version (`daravel: 1.28.2`) stays pinned, to `<version>`, so a
project that keeps `pubspec.lock` out of git deploys the version it
tested. Packages from git or a path and constraints shared through a YAML
alias or written as a block scalar are left as they are and named; a
package without a constraint and `dependency_overrides` are left as they
are.

A release reaches pub.dev package by package. Before it writes anything,
`upgrade` asks pub.dev for each package it would move (and `dartisan_cli`
unless `--no-global`) at the target version; when one is not there yet, it
names it and changes nothing, so try again a little later. When
`dart pub upgrade` fails, `pubspec.yaml` and `pubspec.lock` are put back as
they were.

```bash
dartisan upgrade --check        # installed and latest version, nothing changes
dartisan upgrade                # the latest release
dartisan upgrade --to=1.8.1     # a given version
dartisan self-update            # only the global dartisan
```

It asks for versions where `dart pub` takes the packages from: the server in
`PUB_HOSTED_URL` when that is set (a mirror of your own; since 1.35.0), else
pub.dev.

The global `dartisan` runs both itself, so they also work in a project
whose own CLI is older than the commands. Read the
[changelog](https://github.com/daravel-dev/daravel/blob/main/CHANGELOG.md)
before moving to a new minor version.

When it is done, `upgrade` lists what to look at in the project before a
deploy, such as a file that names an API the new version removed, for 1.37 one that
calls `truncate()` and a migration whose key was not made, or for 1.38 a queued mailable
that names its queue and a deploy script with `dartisan down` (since 1.38.0 it reads shell
scripts, CI and container files, units and `.env` files too). It knows
the notes of its own version: run `dartisan self-update` first to get those
of the latest release. `dart fix --apply` then makes the changes that are
mechanical, and `dart analyze` finds the rest.

## Serve, test and build

| Command | What it does |
| :-- | :-- |
| `serve [--watch] [--isolates=N] [--embed-queue] [--embed-scheduler]` | HTTP server; `--watch` hot-reloads |
| `test [--conformance] [--security] [--coverage]` | Runs the tests |
| `build [--with-cli] [--include <path>] [--docker [--distroless]] [--no-sqlite] [--target-os] [--target-arch]` | Native bundle in `build/server/bundle`; `--include` copies run-time files (`public`, SQL, ...) into it, see [Deployment](deployment.md#2-native-bundle-compilation); optional `Dockerfile` (`--distroless`: no shell, non-root, see [Deployment](deployment.md#docker)); `--no-sqlite` leaves the SQLite library out (PostgreSQL/MySQL apps); `--target-os=linux` (and `--target-arch=x64` or `arm64`) builds for another machine, see [Deployment](deployment.md#build-on-one-os-run-on-another) |
| `route:list` | The route table |
| `route:explain <METHOD> <path> [--host] [--json]` | Why a request matches a route, misses (`404`, `405`) or runs the middleware it runs, without a server ([Routing](routing.md#explaining-a-request)) |
| `openapi:generate [--output]` | OpenAPI 3.1 from the routes and their declared metadata |
| `api:breaking --against=<ref\|file> [--allow] [--strict] [--json]` | The API changes that break clients built for an older version; exits 1 when there are any, 2 when it could not compare ([Flutter client](flutter-client.md#old-versions-of-the-app)) |
| `client:flutter [--output] [--package-name] [--prefix] [--state] [--watch]` | A typed Dart/Flutter client package from the routes, with the server's validation rules ([Flutter client](flutter-client.md)) |

## Database

| Command | What it does |
| :-- | :-- |
| `migrate [--seed [--force]]`, `migrate:status` | Migrations (seeding is refused in production without `--force`) |
| `migrate:rollback [--step=N] [--force]`, `migrate:reset [--force]` | Roll back the last batch, or with `--step` the last N migrations as in Laravel, or everything (refused in production without `--force`) |
| `migrate:fresh [--seed] [--force]` | Drops every table and migrates again (refused in production without `--force`) |
| `db:seed [--class] [--force]` | Runs seeders (refused in production without `--force`) |
| `db:show`, `db:table <table> [--limit]` | Tables, columns and rows |
| `db:install <driver> [--no-get]` | Adds a driver package (`sqlite`, `pgsql`, `mysql`, `mariadb`) and registers it ([Database](database.md#drivers-and-connections)) |
| `redis:install [--docker] [--server=valkey\|redis] [--no-get]` | Adds daravel_redis, registers `.withRedis()` and its commands, documents its `.env` keys and, with `--docker`, a Valkey service ([Redis](redis.md)) |
| `db:transfer --from --to [--dry-run] [--truncate] [--tables] [--no-migrate]` | Copies the data to another database, migrating it first ([Database](database.md#copying-data-between-databases)) |
| `schema:diff [--connection] [--scratch] [--tables] [--force]` | Compares the schema the migrations build with a database; exits 1 on a difference, 2 when it could not run ([Database](database.md#comparing-the-migrations-with-a-database)) |
| `db:backup [--output] [--keep=N]` | Hot backup of the SQLite database into `storage/backups` (see [Deployment](deployment.md#backups)) |
| `tinker "<expression>"` | Evaluates a Dart expression in the booted application |
| `model:sync [Model...] [--typed-ids] [--check] [--boot] [--reset-regions]` | Regenerates a model's typed accessors from its table, and fills an empty `<dartisan:statics>` region, without compiling the application (`--boot`: through it); `--typed-ids` opts the synced models in to a typed id, kept by later runs, and types foreign keys to them ([Database](database.md#typed-ids-opt-in)) |
| `request:sync [Request] [--check]` | Rewrites the typed input (`<dartisan:input>` region) of form requests from their `Field` constants; `--check` exits 1 when one is out of date, and both exit 1 while a `Field` has no getter ([Validation](validation.md#typed-input)) |
| `names:sync [--check] [--boot]` | Writes `lib/app/names.dart` (`Routes.*` URL builders, `RouteNames`, `Abilities`, `RateLimiters`, `Guards`, `Disks`, `Connections`) from an application booted for inspection, with no connection (`--boot`: a full boot) ([Routing](routing.md#route-features)) |
| `model:show <Model> [--json]` | A model's table, attributes (type, cast, fillable, hidden) and relations, from `bootstrap/models.dart` |

## Queues and scheduling

| Command | What it does |
| :-- | :-- |
| `queue:work [--queue] [--tries] [--max-time] [--memory] [--stop-when-empty] [--force]` | Processes jobs; stops after the current job on `SIGTERM`; `--memory=128` stops it (exit code 12) once it uses that many MB; waits while the application is [down](deployment.md#maintenance-mode), unless `--force` |
| `queue:failed`, `queue:retry`, `queue:forget`, `queue:flush`, `queue:prune-failed [--hours=24]` | Failed jobs; `queue:prune-failed` deletes those that failed more than `--hours` ago ([Queues](background.md#pruning-failed-jobs-and-batches)) |
| `queue:prune-batches [--hours=24] [--unfinished=N] [--cancelled=N]` | Deletes old rows of Laravel's `job_batches`: finished batches, and with the options unfinished and cancelled ones ([Queues](background.md#pruning-failed-jobs-and-batches)) |
| `queue:clear`, `queue:pause`, `queue:continue`, `queue:restart` | Queue control |
| `schedule:work`, `schedule:run`, `schedule:list`, `schedule:clear-cache`, `schedule:interrupt` | The scheduler; `schedule:clear-cache` releases `withoutOverlapping` locks left behind; `schedule:interrupt` ends the sub-minute repeats of the runs under way |
| `cache:clear [--locks]`, `cache:prune-expired [store]`, `storage:link`, `static:hash`, `coordinator:stats [--url] [--token] [--json]` | Cache (locks stay unless `--locks`; expired entries of the `database` and `file` stores, see [Cache](background.md#cache)), public storage link, static file versions ([Responses](responses.md#static-files)), the running server's coordinator with advice ([Operations](operations.md#what-to-watch)) |

## Generators

`make:model [-m -f -s -c -p -r --api --all --path]`, `make:migration`,
`make:seeder`, `make:factory`, `make:controller [--api --resource --model]`,
`make:request`, `make:middleware`, `make:job`, `make:policy`, `make:event`,
`make:listener`, `make:resource`, `make:rule`, `make:mail`,
`make:notification`, `make:observer --model=<Model>`, `make:query-filter`
(daravel_teorion), `make:provider`, `make:command`, `make:test` and
`make:e2e`. Each one writes the file from a template and adds it to its
registry in `bootstrap/`, when it has one: `make:policy` needs `--model` for
that, `make:listener` needs `--event`.

The global `dartisan` runs them, and `stub:publish`, in the project's own
`dartisan_cli` without compiling your application, so they take about a
second (the first run compiles the CLI) and also work while the application
does not compile. Without a global `dartisan`, `dart run
dartisan_cli:dartisan make:policy ...` does the same; `dart run
bin/dartisan.dart make:policy ...` compiles the application each time.

Models can live in folders. `make:model Billing/Invoice` writes
`lib/app/models/billing/invoice.dart`, as Laravel writes
`app/Models/Billing/Invoice.php`, and `make:model Payment
--path=lib/app/billing/models` writes into the models folder of a module. Every
`models` folder under `lib/app` counts: `model:sync` syncs the models of each
and imports a typed id from another folder relative to the file, the registry
check of `dartisan lint` wants each model in `bootstrap/models.dart` by its
path, and `string_column_name` reads their columns. The other generators find a
model wherever it is (`make:policy InvoicePolicy --model=Invoice`). A job in the
`jobs` folder of a module (`lib/app/billing/jobs`) is checked against
`bootstrap/jobs.dart` the same way. Folder names are matched as written, case
included (`lib/app/Models` is not a models folder), and `--path` must stay inside
the project: a `..` that leads out is refused. A class name is one model in the
whole project, since the registry and the barrel import every model: `make:model`
refuses a class another models folder declares, and `model:sync` and the
registry check report two files that declare one. A project's own stubs import
the model with `import '{{ modelImport }}';`; a stub with `{{ modelFile }}`
after `app/models/` also gets a clean path to a model of a module.

## AI coding agents (MCP)

`dartisan mcp:serve` is a [Model Context Protocol](https://modelcontextprotocol.io)
server on stdio, Daravel's counterpart to Laravel Boost. It boots the project's
application, so agents see the application as it is, not a guess:

| Tool | Answers with |
| :-- | :-- |
| `about` | Daravel and Dart versions, environment, drivers |
| `routes` | Methods, URI, name, action, middleware, validation rules and their JSON Schema, documented response |
| `schema` | Tables with column and row counts, or one table's columns |
| `models` | The registered models and their relations, or one model's attributes, keys and relations |
| `db_query` | One `SELECT`/`WITH`/`EXPLAIN` statement, at most 100 rows by default; always rolled back, read-only in the database (SQLite `query_only`, PostgreSQL `READ ONLY`, MySQL and MariaDB `START TRANSACTION READ ONLY`) and stopped after 10 seconds (not an `EXPLAIN` on MySQL, whose limit is for `SELECT` only); `GET_LOCK` is refused on MySQL and MariaDB. On a shared database, give the connection a user that can only read |
| `read_logs`, `last_error` | The newest records of the log files (`LOG_STACK` with `daily` or `single`), or the newest error |
| `conventions` | Registries and generators, models, queries, validation, time, locked Laravel formats, tests and checks; its code is compiled and tested with the framework |
| `docs_search` | The best sections of this guide, for the installed version. When no section has every word of the query, the closest sections, each with the words it lacks under `missing`. A long section is cut where the query matches |
| `run_command` | Runs a dartisan command (`--allow-write` only) |

It is read-only unless started with `--allow-write`. Even then,
`run_command` offers a fixed list, read the way dartisan itself reads the
command line (global flags, `--` and aliases included):

- always: `about`, `doctor`, `list`, `help`, `route:list`,
  `route:explain`, `route:diff`, `model:show`, `db:show`, `db:table`,
  `migrate:status`, `schedule:list`, `queue:failed`, `security:audit`,
  every `make:*`, `model:sync`, `request:sync`, `names:sync`,
  `openapi:generate`, `stub:publish`, `lint`, and `migrate` (without `--seed` when `APP_ENV=production`);
- outside production: `test` and `check` (the tests use the database their
  setup picks), `migrate:fresh`, `migrate:reset`, `migrate:rollback`, `db:seed`,
  `cache:clear`, `storage:link`, `queue:retry`, `queue:forget`.

Options that would take an offered command outside the project are
refused: `route:diff --laravel` (it runs `php`; pass `--laravel-json`) and
`security:audit --target` (it audits `APP_URL`). `doctor --token` is
refused too: a secret given in a tool call ends up in transcripts, and
`doctor --live` reads `DOCTOR_LIVE_TOKEN` from `.env`. The paths an offered
command reads or writes (`openapi:generate --output`,
`security:audit --output`, `route:diff --laravel-json`, the files given to
`test`) are resolved, links included, and must stay inside the project; a
path that is itself a link, a path written in a form Windows reads
elsewhere (`C:name`, `\\server\share`, a `:` in a name, a device name such
as `CON`, a name ending in a dot or a space) and, for `--output`, a file
that already exists (other than the command's own default) are refused.
The command then runs with the command line `run_command` read and
checked, the paths as resolved, never with the client's text. Two limits:
the files a command writes at its own fixed places (`make:*`,
`stub:publish`, `names:sync`) follow a link already in the project, and a
link made between the check and the write is not seen.

Any other command is refused, the project's own commands too. Open one with
`mcp:serve --allow-write --allow-command=<name>` (repeat it for more) in
`.mcp.json`; long-running commands (`serve`, `mcp:serve`, `tinker`,
`queue:work`, `schedule:work`) cannot be opened, nor, with
`APP_ENV=production`, the ones that change data or the deployment
(`db:restore`, `db:transfer`, `db:replicate`, `schema:diff`, `queue:flush`,
`queue:prune-batches`, `queue:prune-failed`, `queue:clear`,
`key:generate`, `env:decrypt`, `env:encrypt`, `down`, `up` and the
outside-production list). The tool's description names what is offered.
The dartisan process `run_command` starts checks again with the
configuration it boots, so a `.env` changed to production after the server
started still refuses those commands; restart the server anyway, so that
the offered list is right. Protocol messages use stdout; logs go to stderr.
Other requests are answered while a command runs. Commands run one after
another, and one that the client cancels before its turn does not run; one that
runs already is not stopped, and a command that hangs holds back those after
it until you end it.

Packages add tools through the commands they register: a command that is an
`McpToolSource` brings its `McpTool`s. With `redisCommands` in
`bootstrap/commands.dart`, agents get `redis_inspect` (what a key holds, or
the keys of a pattern; values hidden in production). A tool that writes is
offered with `--allow-write` only.

`dartisan mcp:install` sets a project up for agents, like Laravel's
`boost:install`:

```bash
dart run bin/dartisan.dart mcp:install                          # .mcp.json + AGENTS.md
dart run bin/dartisan.dart mcp:install --guidelines=CLAUDE.md   # guidelines elsewhere
dartisan new blog --mcp                                         # the same, for a new project
```

`dartisan new` writes `AGENTS.md` without `--mcp` too, with the same
conventions and the address of the guide's MCP server; `mcp:install` adds
the project's own server later and refreshes that section.

It adds a `daravel` server to `.mcp.json` (other servers are kept; `--force`
replaces an existing `daravel` entry) and writes the Daravel conventions
between `<!-- daravel:guidelines -->` markers in `AGENTS.md`. Running it
again after an upgrade refreshes that section and leaves the rest of the
file alone.

The server starts through `tool/dartisan_mcp.dart`, a launcher that
`mcp:install` writes. `dart run bin/dartisan.dart` compiles the whole CLI
and runs the build hooks on every start, which can take minutes on Windows,
past an MCP client's connect timeout. The launcher imports `dart:io` only,
so `dart tool/dartisan_mcp.dart` is the same command on Windows, Linux and
macOS, and the committed `.mcp.json` works on every machine. It starts
`mcp:serve` from a binary that `dart build cli` made of `bin/dartisan.dart`
in `.dart_tool/dartisan_mcp/`: about a second.

When `pubspec.yaml`, `pubspec.lock` or a Dart file under `bin`,
`bootstrap`, `config`, `database`, `lib` or `routes` changed since the last
build started, that build still serves at once, since a build (half a
minute or more) takes longer than a client waits for its server. A new
build starts in the background, with its output in
`.dart_tool/dartisan_mcp/build.log`, and the next start serves it. Until
then, the server reports the routes and models of the last build. Only the
first start, with no build at all, waits for one. One build runs at a
time, however many clients start: a client that starts during the first
build waits for it, and a build in the background gives way to one
already running. A path dependency outside the project is not watched:
after changing one, run `dart tool/dartisan_mcp.dart --build`, which builds
at once and waits for it. A folder the launcher cannot read is named on
stderr, and changes inside it do not trigger a build; the other folders
still do.

`mcp:install` compiles it once right away and exits with 1 when that build
fails (`--no-build` leaves the build to the first start). A build counts
only once it is complete; a failed one is removed, and the launcher serves
from the last complete build, or with `dart run` when there is none (what
`dart run` prints before the server answers then goes to stderr). An entry
still at the earlier `dart run` default is replaced, and `--force` also
rewrites an edited launcher and replaces any `daravel` entry.

Claude Code reads `.mcp.json` from the project; to register the server by
hand instead:

```bash
claude mcp add daravel -- dart tool/dartisan_mcp.dart
```

On Windows, where `dart run` can take minutes, the launcher matters most.
Each build goes into a new folder. The launcher and the server it starts
both hold a lock on that build: once the server is serving, the build
stays as long as it runs, even when the launcher is killed. A launcher
killed while its server is still starting can lose the build to the
cleanup of a build that finishes then. The next successful build removes
the older builds no running server holds, and keeps the others for a later
build. Ctrl+C stops the server (on Windows by ending it); a client
that ends the launcher another way ends the server when it closes the
server's input.

The `.mcp.json` entry, which other MCP clients read too:

```json
{
  "mcpServers": {
    "daravel": {
      "command": "dart",
      "args": ["tool/dartisan_mcp.dart"]
    }
  }
}
```

`doctor` warns when this entry starts with a shell of one operating system
(`powershell`, `pwsh`, `cmd`, `bash`, `sh`, `zsh`, `fish`), which another
machine may not have, with `dart run`, or with a Dart script the project
does not have. `dartisan mcp:install --force` writes the entry above.
`doctor --production` leaves it out: it is tooling of the machines that
work on the project, not of the server.

### DDEV

In a [DDEV](https://ddev.com) project (one with `.ddev/config.yaml`), the
packages are resolved inside the web container, so a `dart` on the host
cannot run the project's CLI. `mcp:install` sees this and registers the
server in the container instead:

```json
{
  "mcpServers": {
    "daravel": {
      "command": "ddev",
      "args": ["dartisan", "mcp:serve"]
    }
  }
}
```

It also adds the custom command `.ddev/commands/web/dartisan` when it is
missing, so `ddev dartisan migrate` and the other commands run in the
container too. An entry still at a host default (the launcher's
`dart tool/dartisan_mcp.dart`, or the earlier `dart run ...`) is replaced,
because it cannot work there. An entry you changed is kept.
After adding DDEV to an existing project, run
`ddev dartisan mcp:install` again. `dartisan new --mcp` runs before DDEV
is configured, so it writes the host entry.

## Appearance and sponsoring

On a terminal, `dartisan` with no command shows a short word-mark with the
Daravel, Dart and OS versions, then the commands grouped by the part of
their name before `:`, as `php artisan list` does, with your own commands
last under `project`:

```text
 _| _. ._|_ o _  _. ._
(_|(_|| |_ |_> (_|| |   Daravel <version> · Dart <sdk> · <os>
                        Made with the help of our sponsors ♥ github.com/sponsors/daravel-dev
```

Piped or in CI, the same command prints the plain usage text, so scripts see
what they always saw. `dartisan list` shows the groups; `list --raw` gives the
names one per line (for shell completion) and `list --format=json` gives
`[{name, description, group}]`.

Colour is used on a terminal that takes ANSI escapes. `--no-color`,
`NO_COLOR`, `DARTISAN_NO_COLOR=1` or `TERM=dumb` turn it off; `--ansi` forces
it, for a pager such as `less -R`. The flags may come anywhere before `--`.
No other command's output changes with this.

`dartisan about` ends with a **Daravel** section (version, Dart SDK, OS,
architecture, AOT or JIT, `APP_ENV`), worth pasting into a bug report, and a
**Community** section with the docs, the issue tracker and the sponsor page;
`about --json` prints all of it.

Daravel is kept going by its sponsors. `dartisan sponsor` says where to help
(`--open` opens the page). After a successful `build`, `upgrade`,
`self-update`, `test` or a project's first `migrate`, one dim line thanks
them, followed by how to hide it. It never appears after a failure, in CI,
off a terminal, or more than once a day, and the CLI makes no network call for
it. Turn it off for good with `dartisan sponsor --hide` (kept in
`~/.dartisan/config.json`; `--show` brings it back, `--status` says which) or
with `DARTISAN_NO_NUDGE=1`.

## Your own commands

```dart
final class SendReports extends DaravelCommand {
  SendReports(super.createApp);

  @override
  String get name => 'reports:send';

  @override
  String get description => 'Email the weekly reports.';

  @override
  Future<int> run() => withApp((app) async {
    // The application is booted; facades work here.
    return 0;
  });
}
```

`dartisan make:command SendReports` writes this and registers it in
`bootstrap/commands.dart`.

A command asks with `ask`, `secret`, `confirm` and `choice` (Laravel's
`$this->ask()` and its siblings, since 1.30): the question goes to stdout
and the answer is a line of stdin.

```dart
final name = ask('What is the name?', defaultValue: 'Ana');
final password = secret('Password?'); // not echoed on a terminal
final role = choice('Which role?', ['admin', 'editor'], defaultValue: 'editor');
if (!confirm('Create $name as $role?')) {
  return 1;
}
```

An empty answer, or the end of input (stdin closed, as in CI or a pipe), is
the default: `''` for `ask` and `secret` without one, `false` for `confirm`
unless `defaultValue: true`. `confirm` takes `y`, `yes`, `n` and `no` in any
case and asks again after anything else; `choice` takes an option or its
number and asks again after anything else (the question and its options
too, as Laravel does), and without a default the end
of input is an error. A plain `Command<int>` gets them with `with
ConsolePrompts`. A test answers them with `expectsQuestion` and its
siblings ([Testing](testing.md#commands)).

### Stopping cleanly

A command that runs background work (a periodic sync, parallel workers,
requests that go on after the code that started them) registers it with
`app.shutdownScope`, so that the work ends before the application closes
its Redis, database and broadcasting connections. With
`trapStopSignals: true`, `SIGTERM` (sent by systemd, Docker and Kubernetes)
and `SIGINT` (Ctrl+C) stop the scope instead of ending the process, as
Laravel's `$this->trap()` does:

```dart
@override
Future<int> run() => withApp((app) async {
  final scope = app.shutdownScope;
  scope.periodic(const Duration(seconds: 5), syncPrices);
  scope.track(warmCache().timeout(const Duration(seconds: 10)));
  await scope.stopped; // SIGTERM or SIGINT
  return 0;
}, trapStopSignals: true);
```

- `track(future)` lets that future finish first. Its error is logged and
  goes no further.
- `periodic(period, task)` runs `task` every `period`, one run at a time,
  until the scope stops. The run going at that moment finishes.
- `stopping` and `stopped` tell a loop to start no more work. `stop()`
  stops the scope from the command's own code.
- `cancellation` is a `CancellationToken`, cancelled when the work is
  abandoned (below). Work started with `scope.cancellation.run(...)` ends by
  itself then: its next query fails, and its transaction rolls back.

When the command returns, or once a stop signal comes, the command and the
work it tracked have `SHUTDOWN_TIMEOUT` (30s by default) to end. Then the
application shuts down. Work still running at that point is abandoned and
logged as a warning, along with the command's own error if it threw, and
the command exits with 1. A later release may give a forced drain a code of
its own, shared with the server's. A command with `trapStopSignals` then
ends its process, since abandoned work can hold a timer or a socket that
would keep it alive. It does not when the scheduler runs it in its own
process (`schedule.command`, `DartisanRunner.runNamed`), nor in an isolate
your program started: there it returns 1.
A second signal abandons the work at once. Set `SHUTDOWN_TIMEOUT` below the
stop timeout of your service manager: Docker waits 10s by default,
Kubernetes 30s and systemd 90s.

A command that tracks nothing and does not trap the signals runs as before:
it does not read `SHUTDOWN_TIMEOUT`, and the signals end the process at
once.
