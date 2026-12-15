# Changelog

All notable changes to the published Daravel packages (`daravel`, `daravel_test`,
`daravel_lints`, `daravel_mysql`, `daravel_permission`, `daravel_activitylog`,
`daravel_excel`, `daravel_log_viewer`, `daravel_pulse`, `daravel_payments`,
`daravel_medialibrary`, `daravel_redis`, `daravel_sqlite`, `daravel_postgres`,
`daravel_teorion`, `daravel_livekit`, `daravel_google`, `daravel_teobiefy`,
`daravel_s3`, `daravel_scout`, `daravel_session`, `daravel_mcp`,
`daravel_horizon`, `daravel_reverb`, `daravel_reverb_client`,
`daravel_lints_plugin`, `dartisan_cli`). Versions follow SemVer: breaking changes to the Dart API
wait for a new major version, and Laravel-facing formats change only to
match Laravel more closely.

## Unreleased

A release candidate of 1.29.0, for trying it before the release. To try it, name the version in `pubspec.yaml`: `^1.29.0-rc.1` for `daravel` and for every other Daravel package the application uses. These are the notes of 1.29.0 as they stand.

1.29 turns load shedding on by default in production, runs the `web` and `api` middleware groups on every route of their file as Laravel does, can keep maintenance mode in a cache store that several servers share, reads W3C Trace Context, gives the media library direct uploads to S3 and temporary URLs, vendors the MySQL and MariaDB client into `daravel_mysql`, compresses `daravel_teobiefy` responses with Zstandard and, on Linux, signs and verifies EdDSA tokens with the system's `libcrypto`.

The security fix comes first. Before upgrading an application, read "Upgrading can change what an application sees" under Changed, and [Upgrading to 1.29](docs/guide/upgrading.md#upgrading-to-129): a production server now needs an `APP_KEY`, and an HS256 JWT secret of zero bytes stops the boot.

### Added

### Changed

**Upgrading can change what an application sees:**

### Fixed

## 1.28.2

A patch: a security fix in `daravel_medialibrary`, and one new public
name. Upgrade an application that stores media on a disk the web
serves, such as S3 or a local public disk: a file whose type was read
from its content could be stored under a name of another type, so an
image followed by a `<script>` and named `y.html` was accepted by a
collection of images and then served as a page, running script in the
application's origin (see the entry under Security). The media library
now refuses, before writing anything, a file whose name and content
disagree when either is a page or an XML document (SVG included). Some
files that were accepted are now refused, such as `y.html.fr` (every
extension of the name counts), a `README` that starts with markup (a
name of no known type), or XML named as an image (see the upgrade
notes under Changed). Applications that need such names can turn the
check off with `MEDIA_CHECK_NAME_MATCHES_CONTENT=false` (the new
`MediaLibraryConfig.checkNameMatchesContent`), but only where users
never choose both a file's name and its content.

### Security

- `daravel_medialibrary` checked a file's type from its content but stored it where it is served under the type of its name: a PNG followed by a `<script>`, named `y.html`, was accepted by a collection that accepts images and served as `text/html`, running script in the application's origin, from an S3 disk (the object gets the `Content-Type` of its name's extension) and from a local public disk (a web server on `public/storage`, and `Storage.response`, type a file by its name). The media library now refuses a file whose name, in any of its extensions, and content disagree when either is a page or an XML document (SVG included), or the name is a script's and the content is not text, and content that starts as markup under a name of no known type, on every way in (`addMedia`, `addMediaFromBytes`, `addMediaFromPath`, `addMediaFromDisk`) and before it writes the file (`MEDIA_CHECK_NAME_MATCHES_CONTENT=false` turns this off). S3 objects still get the `Content-Type` of their extension: this check is what refuses such files on every disk.

### Changed

**Upgrading can change what an application sees:**

- `daravel_medialibrary`: a file whose name and content disagree, when either is a page or an XML document (SVG included), is now refused with `FileCannotBeAdded` whatever its collection accepts: an image named `.html` or `.svg`, and a page, SVG or XML named as an image or as `.txt`. Every extension of the name counts, not only the last, as Apache types a file by each of them: `y.html.fr`, `y.html.foo`, `y.html.` and `photo.svg.png` are refused for an image, and so are compressed `sitemap.xml.gz` and `index.html.gz` (where Apache's `AddEncoding x-gzip .gz` is set, it serves them as XML or a page with a gzip encoding), and the extensions are Daravel's (`mimeTypeOf`) and the page, XML and script ones of Debian's `mime.types` (`.xhtm`, `.xsd`, ...). Content that starts as a browser's sniffer takes for markup (`<p`, `<script`, `<!--`, `<svg`, ...), whatever type the content check reads (markup followed by a NUL is binary to it), is refused under a name of no known type (`README`, `y.foo`): a `README` starting `<p align="center">` (`README.md` is accepted), component and template sources such as `App.vue` starting `<script setup>` or a `.svelte` or `.hbs` file starting `<div>`; and XML under a name of another type is refused, such as an `Info.plist` starting `<?xml`. The opt-out below covers applications that store such files. An HTML file that does not start with `<!DOCTYPE html` or `<html` is text to the content check, so it is refused under an `.html` name too. A `.js` or `.mjs` name takes text (JavaScript cannot be told from it) and refuses an image, a PDF, an archive, a page or XML. Every XML type counts as one, so XML named `.gpx` is added as `text/xml`. `MEDIA_CHECK_NAME_MATCHES_CONTENT=false` (the new `MediaLibraryConfig.checkNameMatchesContent`, a constructor parameter with a default, `check_name_matches_content` in `toMap()`) turns the check off; a local public disk or S3 then serves an image named `y.html` as a page that runs script in the application's origin, so turn it off only where users never choose both a file's name and its content. Files added before stay as they are: look for media whose `file_name` has such an extension in any of its segments (`y.html.fr` included) and whose `mime_type` is another type.

## 1.28.1

A patch: fixes only, and no new public name. Upgrade an application
served with several isolates (`APP_ISOLATES` above 1, or `dartisan serve
--isolates`): when one worker failed to start while others became ready,
the ready ones kept serving on the port and kept the process running
after the start had failed; they are now stopped, and the server ends
and frees the port (`dartisan serve` with exit code 1). That fix also
changes what happens when the replacements of a crashed worker keep
dying before they are ready without reporting an error (an uncaught
asynchronous error, `Isolate.exit`): the supervisor now reaches its
crash-loop limit and exits, where it kept retrying with one worker
fewer, and a rolling restart reports such a replacement as `failed` at
once instead of `timedOut` (see the entry under Fixed). The other fixes
are in `dartisan`. A project from `dartisan new` passes the format step
of the CI workflow it writes, and that workflow keeps the SQLite library
between runs and retries its download; run `dart format .` in a project
made before, and copy the three new steps into its workflow if you want
them. `dartisan build` explains a failed download of that library. The
`validate()` of a `dartisan client:flutter` input with a file field
checks the file, and an input with an optional file field compiles;
regenerate the client to get both.

### Fixed

- `dartisan client:flutter`: `validate()` of an input with a required file field always failed with the file's `required` message, because it checked `toJson()`, which leaves the files out of the body; it now checks each file field's `http.MultipartFile`. `min`, `max`, `between` and `size` on a file field count kilobytes, as on the server, with its "kilobytes" message, instead of always failing with the "characters" message. Regenerate the client to get the fix (#347).
- `dartisan client:flutter`: an input with an optional file field now compiles under the generated `pubspec.yaml`, which allows Dart 3.6: its `files` getter used null-aware elements (`?doc`), which need Dart 3.8, and now uses `if (doc case final doc?) doc` (#347).
- `dartisan new` writes every Dart file of the `api` and `minimal` templates as `dart format` lays it out, so the format step of the CI workflow it writes (`dart format --output=none --set-exit-if-changed .`) passes on a new project: five files of a new `api` project and two of a new `minimal` project were changed by it (the user model, the database seeder and three tests). A project created before is put right with `dart format .`.
- `dartisan make:model` writes the `casts:` map of a new model on one line, as `dart format` lays it out.
- The `.github/workflows/ci.yml` that `dartisan new` writes failed now and then in `dart test` for no fault of the change under test: `package:sqlite3`'s build hook downloads the SQLite library from GitHub on the first Dart run of a fresh checkout, which on a hosted runner is every run, once and without a retry, so a transient error (`Unexpected response code: 618 jwt:expired`) failed the step. The workflow now keeps the downloaded library between runs in the Actions cache (`actions/cache/restore` and `actions/cache/save` pinned to a commit, keyed on the runner's OS, its architecture and `pubspec.lock`; the hook checks a restored library's SHA-256 before using it), and runs the hook once right after `dart pub get`, retrying a failed download once 10 seconds later. An existing application can copy those three steps into its own workflow. `dartisan build` now also explains the `This failed (attepted to download ...)` error of `package:sqlite3`, which it prints when the connection fails and, from 3.9.1, for an HTTP error status too, not only the hash mismatch that earlier versions report for an error status. (#534)
- Supervisor (`serve` with several isolates): when a worker failed to start (its boot or bind failed, it exited before it was ready, or it was not ready within the ready timeout) while others became ready, `Supervisor.start()` now stops the workers that did become ready, as `stop()` does, and completes `done` before it throws the failure; `Application.serveWith` then also shuts down its main isolate application when supervisor hooks kept it (a failure of that shutdown is logged, and the start failure is still what it throws), so `serveWith` (and `dartisan serve`, with exit code 1) ends with nothing left listening on the port, and neither the workers nor that application keep the process running. A worker that exits before it is ready without reporting an error (an uncaught asynchronous error, `Isolate.exit`) now fails its start at once instead of after the ready timeout (30 s by default). This also applies to replacement workers: such a death counts as a crash at once, as a replacement that fails with an error already did, so a worker whose replacements keep dying this way reaches the crash-loop limit (`maxCrashesPerMinute`, 5 by default) and the supervisor exits with code 1 in about 15 s, where it used to keep retrying with one worker fewer; and a rolling restart reports such a replacement as `failed` at once instead of `timedOut` after the round's ready timeout (in `WorkersRestarted` too). Before, the ready workers kept serving on the port after the failed start, their calls to the coordinator (throttling, the `process` cache) timed out once `serveWith` had closed it, and their isolates kept the process running (#442).

## 1.28.0

These are the notes of everything since 1.27.15, the three release candidates included (1.28.0-rc.1, 1.28.0-rc.2 and 1.28.0-rc.3). To upgrade, name `^1.28.0` in `pubspec.yaml` for `daravel` and for every other Daravel package the application uses. Every package of 1.28 requires Dart 3.14 or later.

Since 1.28.0-rc.3 (under Fixed): the file `dartisan make:command` writes imports `dart:io` again, so it compiles (#644); the `Dockerfile` of `dartisan new`, of `dartisan build --docker` and of the starter copies `lib/libdartaotdartisan.so`, the compiled program `bin/dartisan` runs, into the image, so `dartisan` commands run in the container (#651), and `dartisan build --with-cli` on Linux copies it into `build/server/bundle` (#662); with `serve --port=N --processes=M` each child serves on its own port instead of all but one failing with "Address already in use", a child that does not listen in time ends the command with one line and exit code 1, and after `SIGINT` or `SIGTERM` the children and the supervisor exit in about a second, where it took 32 seconds with the default shutdown timeout (#664); a child whose start was still under way when the supervisor began to stop is stopped like the others, and a startup that fails or is stopped stops the children it started (#654); `dartisan serve --watch` ends once it has stopped the server (#664); the `login` limiter of the starter and of the `api` template lowercases the email (#666); and the daravel.dev landing page no longer scrolls sideways on a 320-pixel phone (#641).

Also since 1.28.0-rc.3 (under Added and Changed): a `HASH_CONCURRENCY` that is unset or `0` is no longer one hashing isolate per processor in each HTTP isolate but what the isolates the Dart VM runs at a time leave for each HTTP isolate, at most one per processor and at least 1 (`HashConfig.defaultConcurrency`), `serve` puts `APP_ISOLATES`, `SERVER_EMBED_QUEUE`, `SERVER_EMBED_SCHEDULER` and `SERVER_EMBED_WORKERS` into the environment of the application of the main isolate and of every HTTP isolate, an empty `--embed-worker` list, as `reverb:start` passes, hides the `SERVER_EMBED_WORKERS` of the environment, and with the new default the warning of `serve` and the note of `dartisan doctor` come up in fewer configurations and no longer advise a lower `HASH_CONCURRENCY` when it is already 1 (#665); the code that `dartisan new`, `make:request`, `make:factory` and `make:job` write, and the starter, follow the style guide (`Rules` chains for the request and password rules, `?? abort(401)` in place of `!`), new projects turn on the lints `prefer_final_locals`, `unawaited_futures` and `string_column_name`, and the starter's 404 for a missing user carries Laravel's message (#644); the daravel.dev landing page and the "Getting started" page show the same code written with the strings Laravel taught and with Daravel's typed forms, from a test that checks that both do the same (#641); and the tagline and the deployment guide say that an application compiles to a native bundle, a folder copied to the server whole, not to a single binary (#667). Without a note of their own: many more of the guide's Dart examples, and those of several package READMEs, are now included from tests that compile and run them (#637, #639, #642, #645, #646); the READMEs of the repository and of `daravel` draw the runtime as a diagram of what the code does (#653); and the doc comment of `RequestIdMiddleware` no longer says that it keeps a client's `X-Request-Id`, which it never did (#667).

Since 1.28.0-rc.3 (under Security): `RateLimiter` gives its store the SHA-1 of every key, so a key that holds what the client sent, such as the email of a login, can no longer make the server hold any amount of memory (#666); and `daravel_medialibrary` reads an image's header and structure before it decodes anything, refuses an image past `MEDIA_MAX_IMAGE_PIXELS` (40 million), `MEDIA_MAX_IMAGE_FRAMES` (1 000) or the limits on its metadata with `ImageTooLargeException`, and runs at most `MEDIA_MAX_CONCURRENT_CONVERSIONS` (2) conversions at once in an isolate (#668). [Upgrading to 1.28](docs/guide/upgrading.md) now says what these two and the new default of `HASH_CONCURRENCY` change for an application. A note on `dartisan mcp:serve --allow-write`, whose fix came with 1.28.0-rc.1, moves from Changed to Security.

Five packages were first published with 1.28.0-rc.1 and are now released: `daravel_horizon` (queue supervisors after Laravel Horizon: worker isolates, auto-scaling, a dashboard), `daravel_reverb` (a Pusher-protocol WebSocket server of its own, after Laravel Reverb), `daravel_reverb_client` (a Pusher protocol client for Dart and Flutter, after Laravel Echo), `daravel_mcp` (Model Context Protocol servers, after `laravel/mcp`) and `daravel_lints_plugin` (the Daravel lint rules in the editor, as an analysis server plugin).

The security fixes come first. Before upgrading an application, read "Upgrading can change what an application sees" under Changed, and [Upgrading to 1.28](docs/guide/upgrading.md#upgrading-to-128).

### Security

- A PostgreSQL `DB_SSLMODE` the driver did not know (`required`, a typo) meant no TLS, with only a warning. Any value other than `disable`, `allow`, `prefer`, `require`, `verify-ca` or `verify-full` (any case, `-` or `_`) is now a `ConfigException` naming the six modes: at boot for the default connection, when first used for another. A misspelt `verify-…` is refused too, instead of read as `verify-full`. Since 1.0.0.
- `DB_SSLROOTCERT` was ignored on PostgreSQL, so `verify-full` could only check against the system's CAs and a private CA could not be used. `require` with `DB_SSLROOTCERT`, which libpq checks against that CA (as `verify-ca`) and this driver cannot check without the host name, is now a `ConfigException` naming both ways out (`verify-full`, or no `DB_SSLROOTCERT`), instead of connecting unchecked. Since 1.0.0.
- A database URL's password could reach an error message, the boot log or `doctor`'s output. `ConnectionConfig.redactUrl` masked it only for a lower-case scheme without `+` and a password without `@` or `/`, and a malformed `DB_URL` (`postgres://app:secret@[::1/db`) failed in `withUrl` with `Uri.parse`'s own error, which quotes the whole URL. `redactUrl` no longer needs a valid URL: everything between `scheme://user:` and the last `@` is masked, whatever the scheme. `withUrl`, `fromUrl` and `DB_URL` throw a `FormatException` that quotes the URL only redacted, also for a malformed percent-encoding. Since 1.0.0.
- A malformed `REDIS_URL` (`daravel_redis`) or `UPSTREAM_URL` failed with `Uri.parse`'s own error, password included. Both now name the URL only redacted; for Redis a lone `secret@` counts as the password, as Redis reads it.
- The JWT guard accepted a signed token without `exp`, which never expires, and any `JwtCodec` skipped an `exp`, `nbf` or `iat` that was not a number, so a token with `"exp": "never"` never expired either. The guard now requires `exp` by default, as tymon/jwt-auth does, and refuses such a token like any invalid one (401, the same answer); a time claim that is not a finite NumericDate within `DateTime`'s range is always refused, as firebase/php-jwt refuses non-numeric claims. Tokens the guard issues carry `exp`, and `nbf` and `iss` too when they are required. Since 1.0.0.
- `daravel_livekit` accepted a token or webhook token without `exp` (LiveKit's server SDKs require it) and an empty `LIVEKIT_API_KEY`, now refused (`JwtException`, `StateError`); a token's identity with a control character is refused (`ArgumentError`). With `maxAge` (the default), a webhook without an id or a readable `created_at` is refused (401), and the replay check remembers an event id for as long as an event is accepted (`maxAge` plus twice the 30 s skew, six minutes), not 30 s less, so an event dated ahead could be replayed once at the end of its window. A token claim, video grant or webhook field of the wrong type is a `JwtException` or a `LivekitWebhookException` instead of a type error (500), and a `created_at` no number holds reads as missing. Since 1.0.0.
- On MySQL and MariaDB, `DB.select`, `DB.statement` and `DB.insertGetId` without bindings ran every statement in their SQL (`SELECT 1; DROP TABLE users`): `mysql_dart` sends such a statement as text on a connection that announces multi-statement support. Each new text without bindings is now checked with a prepare, closed at once, and remembered per connection (256 texts of up to 4 096 characters), so a second statement fails with the server's syntax error and nothing runs. Laravel prepares these statements (`ATTR_EMULATE_PREPARES => false`). A `SET`, `CALL`, `EXECUTE`, a MariaDB compound statement outside a routine (`BEGIN NOT ATOMIC`, `IF`, `CASE`, `WHILE`, `LOOP`, `REPEAT`, `FOR`, or one behind a label) makes the connection check its texts again, also behind comments and inside executable comments (`/*!40101*/ SET`, `/*M!100616 SET … */`); any executable comment before the first keyword, or between the keywords read, does too, and its content is not read, since the server may skip it (MySQL skips `/*M!…*/`, both skip a version above their own); since `sql_mode` and the character set change how text splits; a trigger or stored function that changes `sql_mode` is not noticed. A statement the prepared protocol does not support (1295) runs as text, as `pdo_mysql` falls back for it, and is checked every time and makes the connection check its texts again, unless it is transaction control, a savepoint, a table lock, XA, `HANDLER`, `CHECK TABLE` or `HELP` with no executable comment before its first keyword, which is checked once per connection like any other text (MySQL answers 1295 for `SAVEPOINT`, so a nested transaction costs nothing extra once its savepoint text is known). A repeated text costs nothing extra; a text new to a connection costs one more round trip. Since 1.0.0.
- On MySQL and MariaDB, SQL holding a NUL character is refused before it is sent (`NulInSqlException`): the server read the NUL as the end of the text, so `SELECT 1` followed by a NUL and more ran as `SELECT 1`, and two statements split by a NUL ran the first before failing. Since 1.0.0.
- On SQLite, `DB.statement` and `DB.insertGetId` without bindings ran every statement in their SQL (`sqlite3_exec`). They now refuse a second statement, as `select` and every call with bindings already did, with a `QueryException` whose `previous` is a `MultipleStatementsException` (`select`'s refusal used to escape as a bare `ArgumentError`). Laravel on SQLite runs the first statement and drops the rest without an error; refusing is deliberate. SQL holding no statement (empty, a comment, `;`) still does nothing in `statement` and `insertGetId`, which now answer 0 rows and no id instead of the previous statement's; in `select` it is a `QueryException` (`NoStatementException`) instead of a bare `ArgumentError`. Since 1.0.0.
- `dartisan mcp:serve --allow-write`: in production, `run_command` refused commands by name from a short list and ran any other, such as `test`, `up`, `queue:retry` and `queue:forget` (before 1.14.0 also `down` and `env:encrypt --prune`, which deletes `.env`); from 1.14.0 on it ran `migrate --seed --force`, which seeds although `db:seed` was refused, and from 1.18.0 on `db:restore --force`, which replaces the SQLite database with its replica. It now runs only the commands it offers. Affected since 1.2.0.
- `daravel_medialibrary` decoded an image for its conversions whatever size its header declared, up to `package:image`'s own limit of 2^28 pixels, which counts pixels and not bytes: converting a 995 368-byte PNG that declares 16 000 x 16 000 RGBA pixels took 2.0 s and 2.0 GiB of memory, a 137-byte TIFF of 6 300 x 6 300 pixels of four 64-bit float samples 4.0 s and 4.9 GiB, inside the upload request with the default `QUEUE_CONNECTION=sync` or a `nonQueued()` conversion. The header is now read first, and an image that declares more than `MEDIA_MAX_IMAGE_PIXELS` pixels or more than `MEDIA_MAX_IMAGE_FRAMES` frames is refused with `ImageTooLargeException` before anything is decoded. The pixels are counted as 8-bit RGBA, 4 bytes each, so that the limit bounds the buffers of the decoded image: width x height, times the frames of an animation, the pages of a TIFF added up, and a pixel that `package:image` 4.13.1 decodes to more than 4 bytes counts as its bytes over 4 (a 16-bit RGBA PNG twice, a 32-bit RGBA TIFF four times, a 64-bit float RGBA TIFF 32 times, as `package:image` allocates four doubles for each such sample, and a TIFF's palette adds its bytes over 4). The buffer a TIFF is decoded into, a strip or a tile at a time, is held to the same limit, counted from its samples: a 161-byte TIFF of a 16 x 16 page in one LZW tile of 16 384 x 16 368 RGBA took 7.8 s and 1.0 GiB, and a 125-byte TIFF of 6 000 x 6 000 pixels of 16 samples 1.5 s and 1.1 GiB. Each of these files is now refused in under 1 ms, the process peaking under 11 MiB, and so are sizes past 2^28 pixels, which were refused by `package:image` with an `ImageException`. At the default limit, the most one conversion peaked at for its pixels in our measurements was 470 MiB (a deflate-compressed 32-bit TIFF), a progressive 40 MP JPEG 448 MiB, a baseline one 130 MiB; metadata at the limits of the next entry 112 MiB in a file of 10 MiB, a TIFF at both its pixel and metadata limits 592 MiB, two of those at once 1 155 MiB; and `MEDIA_MAX_CONCURRENT_CONVERSIONS` conversions can run at once in each isolate. Each image a conversion makes, every frame resized, a `Fit.fill`, `Fit.fillMax` or `Fit.crop` canvas, the channels `greyscale()` or `blur()` convert a palette image to, is held to `MEDIA_MAX_IMAGE_PIXELS` the same way before it is made: `width()` keeps the upload's aspect ratio, so a 159-byte PNG of 1 x 40 000 pixels converted to a width of 100 would make 100 x 4 000 000 pixels, which took 50.6 s and 432 MiB before and is now refused in 4 ms, the process peaking at 10.5 MiB; `fit(Fit.max, 100, 100)` converts it to 1 x 100. Content other than JPEG, PNG, GIF, WebP, BMP and TIFF, which `canConvert` already named, is no longer decoded whatever the file is named, since formats such as EXR decode their pixels while their header is read. Since 1.0.0.
- `package:image` keeps the ICC profile, EXIF and text of an image with every frame of an animation, and reads the tag values of a TIFF again for each directory that points at them, before any limit on pixels applies, even to read the header: a 226 KB TIFF of 1 000 directories whose tags all point at the same 16 KB took 19 s and 1.5 GiB, a 1 MB animated WebP of 1 000 frames with an ICC profile of 1 MiB 4.5 s and 2.0 GiB, a 384 KB APNG of 1 000 frames with 20 000 text chunks 10 s and 1.7 GiB, and a thumbnail of the TIFF carried 16 MB of its EXIF. The file's structure is now walked first, without `package:image`: a TIFF's chain of directories (and their EXIF, GPS and interoperability directories), the EXIF of a JPEG or WebP, the chunks of a PNG or WebP. An image is refused with `ImageTooLargeException` when its ICC profile, EXIF and PNG text, counted once for each frame, come to more than 16 MiB, when a TIFF's directories and tag values come to more than 16 MiB (a rational value counted as 64 bytes, the objects it is read to, as in a WebP's EXIF) or to more than the bytes that hold them (the directories share their values, 64 KiB aside), when an EXIF block's directories share their values, when its directories hold more than 65 536 entries (a WebP's EXIF counted once for each frame), and when a TIFF has more pages than `MEDIA_MAX_IMAGE_FRAMES`. Each of those files is now refused in under 1 ms, the process peaking under 9 MiB. A camera photo's metadata is far below these limits (a few hundred entries in a 64 KB segment, an ICC profile of a few KB to a few MB). Conversions keep what `package:image` writes: a JPEG the original's EXIF, GPS position included, and ICC profile, a TIFF its EXIF, a PNG its ICC profile; GIF and BMP none. Since 1.0.0.
- `convertImage` started an isolate of its own for every conversion (`Isolate.run`), with no bound, so simultaneous uploads were all converted at once: eight simultaneous conversions of a 24 MP JPEG peaked at 0.8 to 1.0 GiB of memory. Conversions now run on the framework's `Concurrency` workers, at most `MEDIA_MAX_CONCURRENT_CONVERSIONS` at once in an isolate, the others waiting their turn: the same eight peaked at 174 to 236 MiB, and took 3.7 s instead of 1.2 to 1.3 s on a 48-core machine.
- A client could make the server hold any amount of memory before logging in. A rate limit key often holds what the client sent (the starter's and the `api` template's `login` limiter keys by the email in the body), and `RateLimiter` gave its store the key as it was: the memory store and the coordinator kept it, and they bound how many keys they keep (100,000), not how long one is, and a window that is over is swept only once they hold more, so 100 requests with a 1 MiB email left 100 keys of over a million characters each in the store. (`CACHE_LIMITER=database` on PostgreSQL or MySQL refused a key longer than its 255-character column instead, and let the attempt through uncounted unless the limit fails closed.) `RateLimiter` now gives its store the SHA-1 of every key (`RateLimiter.storeKey`, 40 characters), in `attempt`, `attempts`, `tooManyAttempts`, `remaining`, `availableIn` and `clear`, so the throttle middleware, the `RateLimitedJob` job middleware and direct calls all store 40-character keys, and a direct call with the key the middleware builds (`limiter.clear('login:$email|$ip')`) still reaches the middleware's counter. Laravel's `ThrottleRequests` hashes the keys of its middleware too (the md5 of a named limiter's name and key, the sha1 of the request signature), but its `RateLimiter` does not, so there a direct call with the key does not reach the middleware's counter.

### Added

- `daravel_horizon` (Blueprint #134, ADR-033), first slice H3a: `HorizonConfig` (`HORIZON_*`; supervisors as `SupervisorPlan` with `defaults` and `environments[APP_ENV]`, checked by `ConfigValidator`), `BalanceStrategy`, `AutoScalingStrategy`, `SupervisorName`, `QueueName`, `HorizonTrim`, and the pure auto-scaler `decide` (EWMA-smoothed arrival rate and run time, Little's law for `time`, jobs per worker for `size`, `balanceMaxShift`, scaling down after two calm evaluations, `minProcesses: 0`).
- `daravel_horizon` supervisors (Blueprint #134, H3b/H3c): `withHorizon(createApp:, plans:, environments:, waits:)` registers the `horizon` config, the `HorizonService` store on the coordinator and the embedded worker `horizon` (`serve --embed-worker=horizon`); `HorizonMaster` runs a pool of worker isolates per plan, balanced by the auto-scaler, with leases (a silent worker is killed and its job reclaimed at once), kill grace past the timeout, quarantine of a job that brings its worker down twice (`JobQuarantinedException` in `failed_jobs`), recycling by jobs, time and `HORIZON_MEMORY_LIMIT`, and drain on stop. A killed worker's database sessions are ended before its job is reclaimed (`SessionTerminatingDriver`), the workers get `DB_IDLE_TRANSACTION_TIMEOUT` from `HORIZON_IDLE_TX_TIMEOUT`, and on a SQLite file queue (or a driver that cannot end sessions) a kill makes `dartisan horizon` exit 75 for a restart; embedding on SQLite is refused without `HORIZON_ALLOW_SQLITE`. Commands (`horizonCommands`, in `package:daravel_horizon/commands.dart` so a server does not compile the CLI): `horizon`, `horizon:status`, `horizon:list`, `horizon:supervisors`, `horizon:pause`, `horizon:continue`, `horizon:pause-supervisor`, `horizon:continue-supervisor`, `horizon:terminate [--wait]`, `horizon:clear`, `horizon:forget`; signals and status travel through the queue signal store. `HorizonTags.model` for `make:job --model`. `dartisan doctor` warns about Horizon on SQLite. `LongWaitDetected` (connection, queue, wait, threshold) is dispatched through the application's events when a queue's oldest job waits past its `waits` threshold, at most once per queue every 5 minutes, for a notification as in Laravel Horizon.
- Topology hooks for `daravel_horizon` and `daravel_reverb` (Blueprint #134, H2), additive. `ApplicationBuilder.withEmbeddedWorker(name, entry)` registers an embedded isolate (`EmbeddedWorkerEntry`, given its own booted `Application` and an `EmbeddedControl`: `messages`, `stopping`, `coordinator`) that `dartisan serve --embed-worker=<name>` (repeatable), `SERVER_EMBED_WORKERS`, `ServeOptions.embedWorkers` and `Application.serveWith(embedWorkers:)` start beside the HTTP server, with the queue worker's respawn, crash backoff and stop; a name nothing registered is a `ConfigException` at start. `EmbeddedWorkers(custom:)`, `EmbeddedWorkers.send(name, message)` and `Application.embeddedWorkerNames`. `ApplicationBuilder.withCoordinatorService(factory)` registers a coordinator service on the process's coordinator in every topology (the application's own with one isolate, the supervisor's with several, which the embedded workers share); `WorkerAwareService`s hear when a worker exits, and `dartisan coordinator:stats` lists them. `EmbeddedRole`, `--embed-queue` and `--embed-scheduler` are unchanged. Guide: [Operations](docs/guide/operations.md#embedded-workers-and-coordinator-services).
- `dartisan` appearance (Blueprint #137, C1). On a terminal, `dartisan` and `dartisan --help` show a three-line word-mark with the Daravel, Dart and OS versions, one dim line about the sponsors (`github.com/sponsors/daravel-dev`), and the commands grouped by the part of their name before `:`, as `php artisan list` does, with the project's own commands last as `project`. Off a terminal (a pipe, CI) the usage stays the plain text of `package:args`. `dartisan list` shows the same groups, with `--raw` for the names one per line and `--format=json` for `[{name, description, group}]`. The global flags `--no-color` and `--ansi` may come anywhere before `--`: colour is used on a terminal that takes ANSI escapes, unless `NO_COLOR`, `DARTISAN_NO_COLOR=1` or `TERM=dumb` is set; `--ansi` forces it and `--no-color` wins over everything. With colour on, `help <command>` shows option names in green. `Console` (`style`, `heading`, `success`, `warn`, `error`, `info`, `box`, `table`, `spinner`), `Ansi` and `Spinner` are the shared helper for commands; symbols are UTF-8 only when stdout is, and otherwise `[ok] [x] [!] [i]`. `DartisanRunner(console:)` and `GlobalDartisanRunner(console:)` take one for tests. No other command's output changes, and no dependency is added.
- `dartisan about` (Blueprint #137, C2) ends with a **Daravel** section (version, Dart SDK, OS, architecture, AOT or JIT, `APP_ENV`), for bug reports, and a **Community** section (docs, issues, sponsoring); `about --json` prints all three sections as JSON. `dartisan sponsor` shows how to support Daravel, with one link (`github.com/sponsors/daravel-dev`) and no network call; `--open` opens it in the browser (or prints it), `--hide` and `--show` keep in `~/.dartisan/config.json` (`{"nudge": false}`) whether the closing lines about sponsoring are shown, and `--status` says which. `SponsorCommand`, `DartisanUserConfig` and `ProcessStarter` are public.
- `daravel_teorion` (#196): `Filter.scopeValue(name)` calls the model's scope with the filter's value, after `alias` and `withDefault`, as a Laravel scope takes its argument (`scopeSearch($query, $term)`), so the model knows nothing of the request; a scope the model does not define is skipped, or refused in strict mode. `QueryFilter.sortScope` sends every allowed sort without a `customSorts` entry, the default sort included, to one model scope with `[column, direction]`. Both are Daravel-only. `Filter.scope` still gives the scope the request, as laravel-teorion's `ScopeFilter` does. Guide: [Query filters](docs/guide/query-filters.md#scopes-and-sorts-in-the-model).
- Sessions left inside a transaction (Blueprint #134, H3 prerequisite). Killing an isolate does not close its sockets while the process lives, so a connection it left in a transaction stays open on the server, holding its locks. `SessionTerminatingDriver` (`sessionIds()`, `terminateSession(id)`) ends such a session from another connection of the pool, rolling it back: `PostgresDriver` records each connection's `pg_backend_pid()` and runs `pg_terminate_backend`, and `daravel_mysql`'s `MySqlDriver` records `CONNECTION_ID()` and runs `KILL CONNECTION`; an unknown id answers `false`. `DatabaseManager.openSessions()` lists the session ids of the open connections by connection name. `DB_IDLE_TRANSACTION_TIMEOUT` (seconds, unset by default; `PostgresDriver(idleTransactionTimeout:)`, `MySqlDriver(idleTransactionTimeout:)`) makes the server end a session idle inside a transaction that long: PostgreSQL's `idle_in_transaction_session_timeout`, MariaDB's `idle_transaction_timeout`; MySQL has none and ignores it, which `dartisan doctor` notes. `Application.overrideEnv(overrides)` adds environment overrides to a built application before `boot()` (a `StateError` after), for hosts given an `Application` rather than its builder, such as worker isolates; they win over `withEnv`. Guide: [Database](docs/guide/database.md#transactions-left-open).
- Outbound HTTP retries (#164): `PendingRequest.retry` and `Http.retry` take `backoff:` (the wait after each try, in place of `delay`), `jitter:` (0 to 1, spreading each wait either way), `honorRetryAfter:` (a `429` or `503` with `Retry-After` waits what it asks) and `maxRetryAfter:` (10 s). `Http.exponentialBackoff({base, max, factor})`, `Http.backoffSequence(waits)` (Laravel's `retry(3, [100, 200, 500])`), and the `when:` predicates `Http.retryOnConnectionOr5xx` (connection errors, 429 and 5xx) and `Http.retryOnConnectionOnly`. `HttpClientFactory(random:, sleep:)` for tests. The default is unchanged and Laravel's: every failed response is retried, with the fixed delay.
- Pusher server hooks for `daravel_reverb` (Blueprint #135, R1), with Reverb's `.env` names. `REVERB_APP_MAX_CONNECTIONS` (`BroadcastConfig.maxConnections`, none by default) caps the application's open connections on this server, every worker isolate counted in the coordinator (`channels` ops `open`/`close`); past it the client gets `pusher:error` `4004` "Application is over connection quota" before `connection_established`, as from Reverb. `REVERB_APP_RATE_LIMITING_ENABLED`, `REVERB_APP_RATE_LIMIT_MAX_ATTEMPTS` (60), `REVERB_APP_RATE_LIMIT_DECAY_SECONDS` (60) and `REVERB_APP_RATE_LIMIT_TERMINATE` (`BroadcastConfig.rateLimiting`, `rateLimitMaxAttempts`, `rateLimitDecay`, `rateLimitTerminate`) limit each connection's messages as Reverb's `rate_limiting` does: every message counts, `pusher:ping` included, and past the limit the message gets `pusher:error` `4301`, the connection closed with `4301` when terminating. `REVERB_DRAIN_SPREAD` (`BroadcastConfig.drainSpread`, 2 s) closes the Pusher connections at random moments within it at shutdown, bounded by the shutdown timeout; `router.ws(drainSpread:)`, `Response.webSocket(drainSpread:)` and `Response.webSocketDrainSpread` do the same for any WebSocket route (without it, `1001` at once as before). Server-sent event streams get a random `retry:` of 1 to 5 s before they end at shutdown. `BROADCAST_AFTER_COMMIT` (`BroadcastConfig.afterCommit`, true): `Broadcast.send`, `Broadcast.event` and `ShouldBroadcast` events made inside a database transaction are sent at its commit and dropped on rollback; `Broadcast.send(..., afterCommit: false)` and `BroadcastManager(database:)`. `Channels.private`, `Channels.presence` and `Channels.encrypted` write the Pusher prefixes. When a worker isolate crashes, the coordinator announces `pusher_internal:member_removed` for the presence members whose every connection it held (`ChannelMembershipService(broadcast:)`). `PusherServer(onRejected:)` and `/metrics` `reverb_rejected_total{reason}` (`connection_quota`, `rate_limit`, `client_event_rate`, `channel_limit`) and `reverb_rate_limited_total{app}` (`AppMetrics.recordReverbRejected`). Guide: [Broadcasting](docs/guide/broadcasting.md#origins-and-limits).
- Queue hooks for `daravel_horizon` (Blueprint #134, H1), all additive. `QueueWorker.reassign(queues)` moves a running worker to other queues from its next job on (an idle worker polls them at once), and `QueueWorker.queues` says which it polls. `BrowsableQueueDriver` lists waiting jobs without reserving them, `pending(queue, limit:, offset:)` in pop order and `delayed(...)` soonest first, as `QueuedJobView`s (id, uuid, name, display name, queue, tags, pushed and available times, attempts, the stored payload). `ReclaimableQueueDriver.reclaim(queue, jobId)` makes a reserved job available again at once instead of after `retry_after`, keeping its attempts, for a supervisor that knows the job's worker is gone. `MemoryQueue`, `DatabaseQueue` (through the query builder; jobs pushed by Laravel are listed too) and `daravel_redis`'s `RedisQueue` (both engines; on the stream engine the pending entry is acknowledged and the id added again, without `XCLAIM`) implement both. `JobProcessing` gains `uuid`, `displayName`, `tags`, `pushedAt` and `context`, `JobProcessed` `uuid` and `attempt`, `JobExceptionOccurred` `uuid`, `attempt` and `stackTrace`, and `JobFailed` `uuid`, `stackTrace` and `failedId` (the `failed_jobs` id): optional named parameters the worker fills, so the old constructors still work. The `jobs` and `failed_jobs` tables and the payload are unchanged.
- `dartisan make:job SendReminder --model=User:candidate` (repeatable; `--model=User` names the field `user`): a `ModelRef<User> candidate` field saved as its id, `fromJson`/`toJson`, and `tags` of `'User:${candidate.id}'`, or `HorizonTags.model(candidate)` when the project depends on `daravel_horizon`. It uses the new `job.model` stub; without `--model` the `job` stub is unchanged. `JobModelField` is the parsed option.
- Several Pusher applications on one server (Blueprint #135, R2a), as Reverb's `reverb.apps.apps`: `withBroadcasting(apps:)` takes a `BroadcastAppProvider` (`byKey`, `byId`), such as `ListAppProvider([BroadcastApp(id:, key:, secret:, allowedOrigins:, maxConnections:, maxMessageSize:, activityTimeout:, encryptionMasterKey:, rateLimiting: BroadcastRateLimit(...))])`. Each application has its own secret (channel authorizations and the signed HTTP API), origins, connection quota (counted per application in the coordinator), message size and rate limiting, and the same channel name in two applications is two channels; the HTTP API lists only the application's own. Without `apps:` the server serves the `REVERB_APP_*` application through `SingleAppProvider.fromConfig`, and that application's channels, state and wire format are as before. `PusherServer(apps:)`, `PusherServer.apps`, `topicOf` and `channelOf`. Channels describe themselves: `channels.channel(pattern, authorize, type: 'private' | 'presence' | 'encrypted', events: [BroadcastEventSchema(name, data: JsonSchema...)])`, `ChannelRegistry.describe()` (`ChannelDescription`), `Application.broadcastChannels` and `dartisan route:list --channels [--json]`; they change nothing at run time. Guide: [Broadcasting](docs/guide/broadcasting.md#several-applications).
- Testing and watching broadcasts (Blueprint #135, R2b). `Broadcast.fake()` (`BroadcastManager.fake()`, `restore()`, `faked`) records `BroadcastRecord`s (event, channels, data, the connection left out, the `ShouldBroadcast` it came from) instead of sending, after the transaction rules, so a broadcast rolled back is not recorded; `BroadcastFake` has `broadcasted<E>()`, `named()`, `assertBroadcasted<E>(channel:, where:)`, `assertBroadcastedTimes<E>`, `assertSent(name)`, `assertNotBroadcasted<E>`, `assertNothingBroadcastedTo(channel)` and `assertNothingBroadcasted()` (Laravel tests broadcasts with `Event::fake()`). `/metrics` gains `reverb_connections{app,worker}`, `reverb_channels{app,type}`, `reverb_messages_total{app,direction}` and `reverb_fanout_seconds{app}` (`AppMetrics.recordReverbConnection`, `recordReverbSubscription`, `recordReverbMessage`, `recordReverbFanout`). `PusherObserver` (`PusherServer(observer:)`, `PusherObservers`) is told about connections, subscriptions, messages, fan-out and refusals per application; `ReverbStats` reports each isolate's activity to the coordinator as `WorkerReports` topic `reverb` every `REVERB_PULSE_INGEST_INTERVAL` seconds (`BroadcastConfig.pulseIngestInterval`, 15, as Reverb) while it has connections, and `daravel_pulse` shows it as a *Reverb* card (`Pulse.reverb`). Guide: [Broadcasting](docs/guide/broadcasting.md#testing-broadcasts).
- Changelog fragments (Blueprint #142, ADR-038): a pull request may write its notes in `changelog.d/<slug>.md` (sections `### Added`, `### Changed`, `### Upgrade notes`, `### Fixed`; `changelog.d/README.md`) instead of `## Unreleased` of CHANGELOG.md, so pull requests stop conflicting on that file. `tool/release.dart` assembles them into the version (notes still in CHANGELOG.md first, then the fragments by name) and removes them in the release commit; `dart run tool/changelog.dart --preview` prints the result. `tool/changelog_check.dart` validates fragments, counts their `### Upgrade notes` for the rule on new exports, and has a `--fragments-only` switch, not yet used in CI. Both forms are accepted for now.
- Coordinator bulk credit (Blueprint #141, K1b): a worker's `RemoteCoordinatorChannel` keeps at most `bulkWindow` (16) bulk calls unanswered (`sendBulk`, or `callBulk` on any `CoordinatorChannel`), so the coordinator's port holds at most workers × 16 of them whatever the load, and critical calls (rate limits, locks) no longer wait behind a flood of broadcasts. Bulk calls beyond the window wait in order in a buffer of `bulkBuffer` (1 024) and go together as one `CoordinatorBatch` message once half the window is free; their answers come back together (`CoordinatorBatchReply`) when ready at once. A call gives its credit back with its answer or at its own timeout. A full buffer refuses a broadcast (`CoordinatorOverloaded`, dropped and told as `BroadcastShed`) and drops the oldest metrics, worker report or Horizon record (its future fails with `CoordinatorOverloaded`). A worker's last bulk calls are flushed (at most 2 s) when its application shuts down. `Coordinator.stats()` gains `port_messages` (a batch is one).
- Coordinator priorities and health (Blueprint #141, K1; #148). A coordinator service says how urgent its calls are with `PrioritizedService` (`priority`, and `priorityFor(op, args)` per operation): `CoordinatorPriority.critical` (rate limits, the JWT denylist, the `process` cache's locks) is always served at once; `normal` (the `process` cache, presence channels, and any service that does not say) is put off while the coordinator is saturated and still answered; `bulk` (broadcast fan-out, metrics, worker reports, Horizon's job records) is put off while it is lagging and refused with `CoordinatorOverloaded` while it is saturated. The coordinator is `lagging` after three lag measurements at `COORDINATOR_LAG_WARN_MS` (5) and `saturated` at `COORDINATOR_LAG_SHED_MS` (50) or with `maxQueue` calls put off; it gets better only after `Coordinator.recoverySamples` (3) quiet measurements in a row. Workers hear the state (`CoordinatorHealth`, deeply immutable, sent on each change, each second while unhealthy, and to a worker first heard from while unhealthy before its reply): `RemoteCoordinatorChannel.coordinatorState`, `onStateChange`, and shed services failed in the worker without a round trip (`onShortCircuit`); the rate limiter then applies the limit's failure policy at once instead of after its timeout. `/metrics`: `coordinator_state{state}` and `coordinator_short_circuit_total{service}` per worker, `coordinator_health{state}`, `coordinator_deferred`, `coordinator_deferred_peak`, `coordinator_shed_total{service}` and `coordinator_served_total{priority}` for the coordinator. `Coordinator(lagWarn:, lagShed:, probeEvery:)` and `observeLag` (for tests).
- Broadcasts through this server are best effort (K1): when the coordinator cannot take one (`CoordinatorOverloaded`, `CoordinatorTimeoutException`), `Broadcast.send` and `ShouldBroadcast` events no longer fail the request that sent them, after a commit included: the broadcast is dropped, logged (a warning at most once a second, with the count), counted in `/metrics` `broadcast_shed_total{reason}` (`overloaded`, `timeout`) and dispatched as the application event `BroadcastShed` (event, channels, reason). Inside a job a worker runs the error is raised instead, so the job is retried (a `sync` job, run inline and never retried, drops and tells as a request does); any other error is raised as before; the `reverb`, `pusher`, `log` and `null` connections are unchanged. Guide: [Broadcasting](docs/guide/broadcasting.md#where-events-go).
- `RemoteCoordinatorChannel.refusalClockForTesting` (`@visibleForTesting`): replaces the wall clock that tells a refusal storm, so a test checks the storm rule without depending on how the operating system schedules the isolate. The coordinator's storm test uses it: on a loaded machine (CI) a descheduled isolate put more than the storm spacing between two ticks, which the rule rightly counted as no storm, and the test's exact bound failed.
- `daravel_mcp`, a new first-party package: Model Context Protocol servers for applications, after `laravel/mcp`. `McpServerDefinition` holds tools (`McpServerTool`: Daravel validation rules that become the `inputSchema` and validate every call before `handle`, annotations, `outputSchema` and structured results, a per-tool `authorize` that hides it), resources (`McpServerResource`), RFC 6570 resource templates (`McpServerResourceTemplate`, matched without backtracking, variables validated by rules) and prompts (`McpServerPrompt`, arguments from rules). Handlers run in the request's zone, so `Auth`, `Gate`, `DB.transaction`, `Cache` and `Log` work; `McpContext.progress` and `McpContext.log` stream notifications, and `notifications/cancelled` cancels the handler's `CancellationToken`. `router.mcp(path, server:)` serves Streamable HTTP (MCP 2025-11-25, 2025-06-18, 2025-03-26 and 2024-11-05) behind the route's middleware: stateful sessions in the `MCP_SESSION_STORE` cache store (`process`, shared by every isolate of `serve --isolates=N`) bound to the authenticated user, or `stateless: true`; a `POST` becomes a server-sent event stream at the first notification, `GET` streams `Mcp.notify` messages with `Last-Event-ID` replay, `DELETE` ends the session. `Origin` checks against DNS rebinding, bounded bodies, JSON nesting, batches (2025-03-26 and older only) and replay, and sanitized errors. `dartisan mcp:app [name]` (`mcpAppCommands`) serves a server over stdio. `McpTestClient` (`package:daravel_mcp/testing.dart`) tests endpoints through `TestClient`, over a socket too. `withMcp()` and `MCP_*` settings; `dartisan pub:add mcp` installs it. Guide page `mcp.md`; sample application `apps/mcp_demo`.
- `Container.runScoped(holdOpen:)` keeps a scope alive after the call completes, until the future it returns completes; `Response.withBody` copies a response with another body.
- Guide for the `dartisan` appearance and sponsoring (Blueprint #137, C4): [dartisan](docs/guide/dartisan.md#appearance-and-sponsoring) shows the banner and grouped list, `list --raw` and `--format=json`, the colour flags and `NO_COLOR`, the new sections of `about`, the `sponsor` command and the closing lines with every way to turn them off (English and Indonesian). The root READMEs show the banner as text, and the starter README links the sponsor page in one sentence.
- `dartisan` closing lines (Blueprint #137, C3). After a successful `build`, `upgrade`, `self-update`, `test`, or the first `migrate` of a project (the one that creates its `migrations` table), one dim line thanks the sponsors, with the one link, followed by `(hide this with: dartisan sponsor --hide)`; it is never shown after a failure, in CI (`CI`, `GITHUB_ACTIONS`, `GITLAB_CI`, `TF_BUILD`), off a terminal, with `DARTISAN_NO_NUDGE=1` or after `dartisan sponsor --hide`, and at most once in 24 hours per machine (`~/.dartisan/last_nudge`). The line changes daily among three; it thanks or informs and never asks. `dartisan new` ends its next steps with a fixed line, under the same conditions but without the 24 hours. `Nudges`, `nudgeLines`, `nudgeFor`, `nudgeCommands` and `ciVariables` are public; `DartisanRunner(nudges:)` and `GlobalDartisanRunner(nudges:)` replace them in tests, and a project command may call `DartisanConsole.celebrate()`. `security:audit` colours through `Console` (`--no-color`, `NO_COLOR` and a pipe turn it off; the uncoloured and coloured text are byte for byte as before), and `Console.box` ends a line it cuts with `…`.
- `DashboardGate` (`package:daravel`): the one rule of the dashboards (Horizon, Pulse, Reverb, the log viewer). `DashboardGate.allows(request, ability:, name:, callback:)` passes in `APP_ENV=local`, else asks the callback when there is one, else the gate `ability` when it is defined; anything else is no, a callback or gate that throws is no (logged), and it never throws. `DashboardGate.middleware(registry, given, setup:, authHint:)` chooses what a dashboard sits behind: the given middleware when the application registers it (else a `ConfigException` naming `withSession()` and the callback), without it the `web` group when there is one.
- `Pulse.auth((request) => ...)`, `ReverbDashboard.auth((request) => ...)` and `LogViewer.auth((request) => ...)`: who may open the dashboard outside `APP_ENV=local`, before the gate (`viewPulse`, `viewReverb`, `viewLogViewer`), for applications without sessions; kept per isolate, so call them inside `createApp`. `Pulse.auth` is a Daravel addition (Laravel Pulse has only the gate); `LogViewer.auth` is opcodesio/log-viewer's `LogViewer::auth`.
- `runDetached(body, name:, stop:)` and `runDetachedAsync(body, name:, stop:)` (Review #149): run work that outlives the request, job or command starting it (a periodic timer, a stream listened to for the life of the process, a loop) in a zone forked from the root that holds only the application's container: no request scope or log context, no cancellation token, no transaction and no query capture of the caller. Errors it leaves uncaught are logged with its name (`Detached task <name> failed`), never handed to the caller's zone; the application stops every such task at shutdown (`DetachedTasks.cancelAll`, at most 2 s, errors while stopping logged at debug). `runDetachedAsync` gives the caller a future of its own zone; wrap it in `SharedResult` when callers of several zones share it.
- `apps/docs_mcp`, the public MCP server of the Daravel guide, served at `https://mcp.daravel.dev/mcp`: stateless and read-only, with the tools `docs_search` (the search of `dartisan mcp:serve`, on sections prepared once, at most 8 words and 10 results), `docs_read` (a page, or one section of it), `docs_pages` and `conventions`, the resource `daravel://guide/index` and the template `daravel://guide/{locale}/{page}`, in English and Indonesian; a rate limit per client behind a trusted proxy on the same host (`DOCS_MCP_RATE_LIMIT`, IPv6 clients by their /64), one JSON-RPC message per request, 64 KiB request bodies, and a Dockerfile built from the repository root. A browser that opens `/` gets a page with the endpoint, how to connect, the tools and limits and a search box, under a strict `Content-Security-Policy`; other clients still get JSON.
- `dartisan_cli` exports `guidePages`, the guide pages `dartisan mcp:serve` searches (Indonesian ones under `id/`), from `package:dartisan_cli/dartisan_cli.dart`.
- `Response.downloadBytes(bytes, name:)` and `Response.streamDownload(stream, name:)` (#323), downloads of content made for the request, as Laravel's `response()->streamDownload()`: the type comes from the name's extension (`mimeTypeOf`), else `application/octet-stream`, unless `contentType` is given, and the `Content-Disposition` is `contentDisposition(name)`. `streamDownload` writes the stream as it is produced; a client that goes away cancels it, and a `HEAD` request never starts it. The Responses guide (EN/ID) shows both under "Content made for the request".
- `model:sync --reset-regions` empties the generated `accessors` and `relation-path` regions (never `statics`), so an application they broke compiles again; with `--dry-run` it only says which.
- `bootstrap/database.dart` (`databaseDrivers`) in new projects and the starter, read by `createApp` through the new `ApplicationBuilder.withDatabaseDrivers` and by `model:sync`; `db:install mysql` (and a driver package installed by name) adds its entries there when the file exists, `bootstrap/app.dart` otherwise.
- `Schema.getForeignKeys(table)` (and `SchemaBuilder.getForeignKeys`), Laravel's `Schema::getForeignKeys` (#330, first part): one `ForeignKeyInfo` per foreign key, with the constraint `name` (null on SQLite, as in Laravel), the `columns` and the `foreignColumns` of `foreignTable` they reference in order (empty when the DDL leaves them out, `REFERENCES parent`; Laravel gives `[""]`), `foreignSchema`, and the `onUpdate`/`onDelete` actions in lower case. The queries are those of Laravel 13's grammars for SQLite, PostgreSQL and MySQL/MariaDB, checked against what Laravel 13.40 returns on SQLite and run on PostgreSQL 16 and MySQL 8.4.
- `model:sync` types foreign keys (#330): a one-column foreign key to the primary key of a model with a typed id gets that type (`AssessmentId get assessmentId`, nullable as the column is) in its getter, setter, `cols` token, `createWith` and `updateWith`, read from the table's constraints (`Schema.getForeignKeys`); a key to the model's own table takes its own id. Left `int`: a referenced model without a typed id (one line says so), a table no model maps (one summary line) or two models map (a warning), a composite key, a key to another column, a column the model casts itself, and a driver that does not report foreign keys.
- When the typed id of a foreign key is declared in another model file that the file does not import yet (itself, or through `models.dart`), `model:sync` adds one import line at its sorted place (or after the last import), prints it, and honours `--dry-run` and `--check`; it never removes or reorders imports.
- `model:sync Attempt AttemptItem --typed-ids`: several models in one run.
- New in `package:dartisan_cli`: `foreignIdTypes`, `addModelImports`, `untypeStatics`, `hasTypedIds` and `TypedModel`; `columnType`, `colsLines`, `planAccessors`, `typedWriteLines` and `syncModelSource` take `foreignIds:`.
- `DataExceptionErrors` (a driver's `isDataException`), `DatabaseManager.isDataException(error, connection:)` and `PostgresDriver.isDataException`: whether a query failed because the database could not read a value as its column's type (SQLSTATE class 22). `SchemaBuilder.changes` counts the tables a schema builder of the isolate created, altered, renamed or dropped.
- `FileStore(isolateLocks:)`: the store holding a lock between the isolates of the process before the lock file is taken for other processes; `CACHE_STORE=file` passes the `process` store. `daravel_mysql`'s `MySqlDriver` reports MySQL's data exceptions (1264, 1292, 1366, 1406, 1690) through `DataExceptionErrors`.
- `QueuedJob.attemptsExhausted`: the driver cannot count another attempt (the database queue at 255); the worker fails such a job with `MaxAttemptsExceededException` without running it. `DatabaseQueue` takes `isKnownJob` (the application passes its job registry) and `logger`, and `DatabaseQueue.isForeignPayload` an optional `isKnownJob`.
- `OwnershipQueueDriver` (`owns`, `deleteOwned`): a queue that can tell whether a reserved job is still the caller's reservation. `DatabaseQueue` and `daravel_redis`'s `RedisQueue` implement it.
- `CorruptPayloadException.remove`: the worker records a job whose payload does not decode in `failed_jobs` first and then calls it to remove the job.
- PostgreSQL: `DB_SSLROOTCERT` (the CA that signed the server certificate), `DB_SSLCERT` and `DB_SSLKEY` (a client certificate), also as `?sslrootcert=`, `?sslcert=`, `?sslkey=` in `DB_URL`, as Laravel's `PostgresConnector` passes them to libpq; `PostgresDriver(securityContext:)` and `PostgresDriver.securityContextOf`. A file that cannot be read, or a certificate without its key, is a `ConfigException` naming the setting.
- `redactUrlPassword(url, {loneUserIsPassword})`: a URL with the password in its user info masked, for messages and logs; it needs no valid URL. `ConnectionConfig.redactUrl`, Redis and the upstream proxy use it.
- The rule builder's `distinct` (`RuleBuilder.distinct`, and the `distinct` step on a rule, `RuleChain.distinct`) takes the named parameters `strict` and `ignoreCase` that `Rules.distinct(strict: true, ignoreCase: true)` has since 1.27.8.
- `HTTP_MAX_JSON_BODY` and `HTTP_MAX_FORM_BODY` (bytes, 1 MiB each; `0` for none of their own): the engine's limit for JSON (`application/json`, `+json`) and `application/x-www-form-urlencoded` bodies, applied to every request, from a socket and from the test client alike, and never above `HTTP_MAX_BODY`; a body over it is refused with Laravel's `413` body when it is read (`HttpKernel.jsonBodyLimit`, `formBodyLimit`, `BodyLimits`). A route's `bodyLimit` and `BodyLimitsMiddleware` replace it. `dartisan doctor` shows the limits of each body type and warns when either is `0` in production without `BodyLimitsMiddleware`. Guide: [Configuration](docs/guide/configuration.md).
- `Rules.differentFrom(others)` and `Rules.excludeWithoutAny(others)` (also chain steps): `different` and `exclude_without` over several fields, as `different:a,b` and `exclude_without:a,b`.
- `Rules.requiredIfIn(other, values)` and `Rules.requiredUnlessIn(other, values)` (also chain steps): `required_if` and `required_unless` with several values, as `required_if:role,admin,owner`.
- `HTTP_JSON_MAX_DEPTH` (default 512) sets how deep a JSON request body may nest, with the meaning of PHP's `json_decode` `$depth`, which Laravel reads bodies with: arrays and objects nested 511 deep are read, and a body nested 512 deep or deeper is read as no input at all, as in Laravel 13 (checked against a golden of 94 bodies run through Laravel 13.40). The same limit applies to served requests and to the test client. `dartisan doctor` warns in production when it is `0` (off) or above 1 024.
- `dartisan lint` runs the opt-in rules a project enables. It reads them from `diagnostics:` in the project's `analysis_options.yaml`: under `plugins: daravel_lints_plugin:` (the block the editor plugin reads) or, without the plugin, under a top-level `daravel_lints:` block of the same shape, which the analyzer ignores. `true` turns an opt-in rule on and `false` turns a default rule (or `registry_entry_missing`) off. As in the analyzer, a severity (`info`, `warning`, `error`) also turns a rule on, and so does a list of names.
- When both blocks exist, the plugin's is read and a warning says the other was ignored. Only the project's own file is read: `include:` is not followed (a warning says so when the file includes a local file and has no block of its own), and in a pub workspace the file is the one of the package `dartisan` runs in.
- An unknown rule name or any other value exits 64 and lists the rule names. `ignore` exits 64 too: the analysis server accepts it there but turns the rule on, so the message says to write `false`. `--enable=<rule>` and `--disable=<rule>` change one run, and the summary line names the opt-in rules that ran and the rules turned off.
- `daravel_lints`: `lintConfig(root)` returns a `LintConfig` (`rules`, `registries`, `withOverrides`, `warnings`); `lintProject` gains `registries:`. `daravel_test`: `expectLintClean()` reads the same configuration, so an architecture test and `dartisan lint` agree.
- `JwtCodec(requiredClaims: [...])` and `JwtCodec.hs256(requiredClaims:)`: claims a token must carry to verify (present and not null; `exp`, `nbf` and `iat` a finite NumericDate within `DateTime`'s range), tymon/jwt-auth's `required_claims`. `JWT_REQUIRED_CLAIMS` (comma-separated) sets them for the JWT guard (`AuthConfig.jwtRequiredClaims`, `exp` when unset), checked at boot by `AuthConfig.check`: a name that is not a claim name stops the boot, a claim the guard does not write into its tokens and an empty list in production are warnings. `LivekitWebhookReceiver.acceptance(maxAge)`: how long an event is accepted, and so remembered by the replay check.
- `Request.bodyBytesRead` and `Request.enforceLimitOnBodyRead()`.
- `model:sync --check` writes nothing and exits 1 when a model is out of date with the schema, as `request:sync --check` does, for CI. The CI of this repository now migrates the starter and runs both checks.
- MySQL and MariaDB: `DB_SSLROOTCERT` (or Laravel's `MYSQL_ATTR_SSL_CA`) names the CA that signed the server certificate; given without `DB_SSLMODE` it verifies the server, as PDO MySQL does. `MySqlDriver` takes `verifyServerCertificate`, `securityContext` and `sslCa`; `MySqlDriver.sslOptions` shows how a mode maps.
- `DB.unprepared(sql)` (Laravel's `DB::unprepared`), `DatabaseManager.unprepared`: runs a script of several statements, or one the server cannot prepare, on MySQL/MariaDB (text protocol), PostgreSQL (simple query protocol) and SQLite (`sqlite3_exec`). Drivers expose it through the `UnpreparedExecutor` interface. `SqlTextException` (`MultipleStatementsException`, `NoStatementException`, `NulInSqlException`) is a driver's refusal of SQL text for its shape, reported as a `QueryException`. `dartisan lint` (`no_sql_string_interpolation`) checks `unprepared` too.
- `PostgresDriver.sslModeOf` shows how a `DB_SSLMODE` maps; `PostgresDriver.fromConfig` takes `onWarning` (standard error by default).
- Typed relation paths (Blueprint #155 Rev. 1): `dartisan model:sync` writes, after each model's class, a `<Model>RelationPath` extension with one getter per relation of its `rels`, so `User.rels.posts.comments.author` is `posts.comments.author`, checked at every step, with the editor offering each model's relations in turn. The path is its string at run time, so `with_`, `whereHas`, `has`, `load` and the others behave as with the string, which stays accepted; `nested(...)` builds the same path from tokens. A relation named like a member of `RelationToken` (`relationTokenMembers`) gets no getter and a warning; after a `MorphTo` relation the path stops.
- New projects get `lib/app/models/models.dart`, exporting every model, which `make:model` keeps up to date, so one import brings every model and its relation paths; in a project without it, `model:sync` suggests it once.
- `FailedJobPages` (`lastId`, `page`, `countBetween`), implemented by `DatabaseFailedJobProvider` and `MemoryFailedJobProvider`: failed jobs read a page at a time by id. `RetryAllResult`, `SkippedFailedJob` and `RetryAllRunningException`. `dartisan queue:retry --queue=name` retries every failed job of a queue, as Laravel's.
- `daravel_session`: `SweepsInRounds`, a `SessionHandler` whose sweep the session middleware runs detached from the request through `SessionGarbageCollector` (`SessionManager.garbageCollector`): one at a time per application, its errors logged, the shutdown waiting for the round in progress. `FileSessionHandler` is one, and takes `gcBatch` (2000) and `gcBudget` (250 ms) and reports `gcPosition`.
- `withSession(dontFlash: [...])` (Laravel's `$exceptions->dontFlash()`): keys, in dot notation as `Arr::forget`, that a failed validation does not flash back, added to `defaultDontFlash` (`current_password`, `password`, `password_confirmation`). `flashableInput` gives the input a redirect flashes.
- `SmtpException.cause` and `SmtpException.connection(message, cause)`.
- `normalizeFilePath`: `normalizeDiskPath` for an operation on a file, refusing a path that names the disk root.
- `unique` and `exists` read the `column,value` where conditions Laravel reads after their arguments, so rules move from Laravel as they are: `unique:users,email,NULL,id,deleted_at,NULL`, `exists:users,id,active,1,role,!guest`.
- They follow Laravel 13's `getExtraConditions` and `DatabasePresenceVerifier::addWhere`: `NULL` is `whereNull`, `NOT_NULL` is `whereNotNull`, a value starting with `!` is `!=`, and any other value is `=`.
- A column given twice keeps its first place and its last value, as in the PHP array Laravel builds.
- The values are always bound. A column that is not a plain identifier is refused before any query runs. Tested on SQLite, PostgreSQL 16 and MySQL 8.4.
- New public names `UniqueRule.ignoreFrom` (the input field whose value is the key to skip) and `UniqueRule.skippedKey` (Laravel's reading of an ignore value). They are public because the string parser is a separate library.
- `bootTestApp(createApp, env: {...})` in `daravel_test` creates the application with the test environment and the current directory as base path, and boots it; shutting it down stays in the test. `testEnv([overrides])` is that environment (`APP_ENV=testing`, `DB_CONNECTION=sqlite`, `DB_URL=sqlite::memory:`, overrides last), also for `refreshDatabase`. `TestAppFactory` names the type of `createApp` as `dartisan new` writes it. The starter's tests, `dartisan new` and `make:test` use them.
- `daravel_lints_plugin` (W5.5): the `daravel_lints` rules as a Dart analysis server plugin (`analysis_server_plugin`), so `dartisan lint`'s findings appear in the editor and in `dart analyze`, with the same messages, the same `// daravel-lint-ignore:` comments (and the analyzer's `// ignore:`) and the same paths skipped. The default rules are warning rules (on once the plugin is enabled), the opt-in ones lint rules (enabled under `diagnostics:`). It is a package of its own because `analysis_server_plugin` pins `analyzer` to one exact version per release; the analysis server resolves the plugin apart from the application, so that pin never reaches an application's dependencies. Enable it with `plugins: daravel_lints_plugin: ^1.28.0` in `analysis_options.yaml`.
- `daravel_lints` (W9.8): the opt-in rule `string_validation_rule` (`StringValidationRule`) reports a string rule list (`'required|email|max:255'`) where a `Rules` chain means the same, and its message names that chain (`Rules.required().email().max(255)`). The editor completes the chain and the compiler checks it. The rule reports nothing where no exact chain exists (`regex`, an unknown rule, a non-numeric `min`), so the editor fix that follows can always keep the meaning.
- `ruleChainSource(dsl)` writes the chain and mirrors `RuleParser` rule by rule. `dartisan_cli`'s `rule_chain_equivalence_test.dart` (generated by `tool/rule_chain_cases.dart`) checks 133 string lists, one or more per rule name, against the chain written for each: the same rules, parameters and schema hints, and the same validation results on sample inputs.
- `InvalidValidationRule.forEachRuleString` finds the rule strings of a file for both rules.
- `daravel_lints` (W9.8): the opt-in rule `string_column_name` (`StringColumnName`) reports a column name written as a string in a model query (`User.query().where('email', x)`, `User.where(...)`), and its message names the typed token (`User.cols.email`).
- It reports only where that model's `cols` record holds the column, and only in a method that takes a typed column: `where`, `orWhere`, `orderBy`, `orderByDesc`, `latest`, `oldest`, `pluck`, `increment`, `decrement`, `min`, `max`, `sum`, `avg`, `count`, `select` and `groupBy`. So the editor fix that follows always compiles.
- `ModelColumnIndex` reads the field of each column from the `cols` region `dartisan model:sync` writes, never deriving it from the column's name. `StringColumnName.forProject(root)` builds the rule from `lib/app/models`; a model directory that cannot be read leaves the rule silent, with a warning.
- `packages/daravel/test/database/string_column_equivalence_test.dart` runs every method in the rule's lists once with the string and once with the token, and expects the same SQL, bindings and results.
- ORM: typed conditions on typed columns (wave 9, W9.2): `User.cols.age.gte(18)`, `.eq`, `.neq` (`IS [NOT] NULL` for null), `.gt`, `.lt`, `.lte`, `.between`, `.notBetween`, `.inValues`, `.notInValues`, `.isNull`, `.isNotNull`, and on text columns `.like`, `.startsWith`, `.endsWith`, `.contains`, for `where` and `orWhere`. The value must have the column's type, a comparison's bound is never null, and text conditions do not exist on number columns: mistakes do not compile. Each condition is the node `where(column, operator, value)` builds, so the SQL and the bindings are the string form's.
- `startsWith`, `endsWith` and `contains` take their text literally: `%`, `_` and `!` in it are escaped, and the SQL adds `ESCAPE '!'` (`BasicWhere.escaped`, `BasicWhere.escapeLike`), the same on SQLite, PostgreSQL and MySQL.
- `Mw` and `MiddlewareToken` (wave 9, W9.6): middleware aliases with the compiler's help, `Mw.auth(['token'])`, `Mw.can('update', ['post'])`, `Mw.throttle('login')`, `Mw.throttleLimit(maxAttempts: 60)`, `Mw.cacheHeaders(public: true, maxAge: 3600, etag: true)`, `Mw.feature([...])` and `Mw.signed`. Each token is exactly the alias string (`'can:update,post'`), so it resolves to the same middleware and mixes with strings in one list.
- `dartisan names:sync [--check] [--boot]` (wave 9, W9.6) writes `lib/app/names.dart` from the application's registrations: a `Routes.*` URL builder per named route, through `routeUrl`, whose dartdoc gives its methods and pattern, and `RouteNames`, `Abilities`, `RateLimiters`, `Guards`, `Disks` and `Connections`. Path parameters are read as the router reads them: `{post}`, `:id`, `{post:slug}` and the wildcards `{path*}`/`*path` are required (the router matches no empty wildcard), `{slug?}` is optional. Names are taken in sorted order, so the file is the same on every machine. `--check` exits 1 when the file is out of date.
- `names:sync` boots the application for inspection, with no database connection; `--boot` boots it fully, for a provider that needs the database while booting, and the error of a failed inspection boot says so.
- `Application.bootForInspection()`: a boot for tooling that only reads registrations. The metrics publisher, the only timer `boot()` starts, does not start, and every attempt to open a database connection throws a `StateError` with the reason (`DatabaseManager.refuseConnections`). `route:list` keeps its ordinary boot.
- `routeUrl(name, params:, query:, absolute:)`: the named route's URL from the running application's router, with a clear error outside a booted application. `Ability`, an ability name that is its string (`implements String`). `AuthorizationGate.abilities`, `AuthorizationGate.hasPolicies` and `RateLimiter.names`, read-only.
- `dartisan request:sync [Request] [--check]` (wave 9, W9.5): writes the typed input of a `FormRequest<Input>` from its `static const x = Field<T>('key')` constants into a `// <dartisan:input>` region (an extension type over `ValidatedData` with one getter per field); `--check` writes nothing and exits 1 when a region is out of date, for CI. An input type declared by hand without the region, and an untyped `FormRequest`, are left as they are.
- `expectFormRequestTyped(form, input, read: (input) => input.typed)` in `daravel_test` (wave 9, W9.5): validates a sample input with a typed form request and reads every field as its declared type, so a `Field<T>` whose rules do not guarantee `T` (a `Field<int>` with only `required`) fails a test instead of throwing in the handler as a 500. `authorize` is not run; `prepare` and `passed` are. A failure names the request class and the failed rules or the mistyped field, never the input values.
- `Validator.failed()`: the rules that failed in the last run, by attribute (Laravel's `$validator->failed()`, rule names only, without parameters).
- `request:sync` adds `Map<String, Object?> get typed` to the input type: every field by its input key, already converted (left out, with a note, when a field is named `typed`). The region is laid out as `dart format` would for any name length.
- `make:request` also writes `test/unit/requests/<name>_test.dart` with an `expectFormRequestTyped` call when the project depends on `daravel_test`, and the request it writes is already in sync.
- Routing: `Router.postValidated`, `putValidated`, `patchValidated` and `deleteValidated` (wave 9, W9.5). They take a typed form request and a handler `(Request request, D data)` that receives its validated input as the request's input type: the same as `post(path, ...).validates(form)` (403, 422, the rules in OpenAPI), with `D` tied to the form, so a handler written for another request's input does not compile. New typedef `ValidatedHandler<D>`.
- Validation: every `Rules.*` builder is now also a step of the rule chain, on `RuleBuilder` and on any rule (`Rules.required().missingIf('plan', ['free']).gt('min')`): the 36 builders that had no step (`gt`, `gte`, `lt`, `lte`, `decimal`, `multipleOf`, `minDigits`, `maxDigits`, `dateEquals`, `dateFormat`, `timezone`, the `exclude*`, `missing*`, `present*`, `prohibited*` and `required*` families, `requiredArrayKeys`, `enum_`), and `array` on a rule. `rule_completeness_test.dart` checks a fourth direction: every builder is a chain step (wave 9, W9.4).
- `current_password` / `current_password:guard` and `Rules.currentPassword(guard:)` (wave 9, W9.4a): the password of the user signed in on the guard; a guest fails. `Rules.can(ability, [arguments])` (`Rule::can`): the gate allows the current user the ability with the arguments and the value, PHP's empty values left out as Laravel's `array_filter`. Both ask through interfaces the validation module owns, `CurrentPasswordVerifier` and `AbilityChecker`, which the Application binds from the auth module; a `Validator` outside an Application throws a `StateError` naming what to bind instead of passing.
- Validation: the eleven content rules of Laravel 13 that Daravel lacked, as strings, `Rules.*` builders and chain steps, with Laravel's messages and placeholders: `contains`, `doesnt_contain`, `doesnt_start_with`, `doesnt_end_with`, `in_array`, `in_array_keys`, `array_keys` (13.x), `hex_color`, `mac_address`, `encoding` (UTF-8, ASCII, ISO-8859-1; another encoding PHP knows throws `UnsupportedError` when the rule runs, and `invalid_validation_rule` flags it), `base64` (13.x); `invalid_validation_rule` knows them (wave 9, W9.4a). The five that need the outside world or are objects (`active_url`, `dimensions`, `current_password`, `can`, `any_of`) have notes of their own in this list.
- `dimensions` / `Rules.dimensions(...)` (wave 9, W9.4a): Laravel's image size constraints (`width`, `height`, `min_*`, `max_*`, `ratio`, `min_ratio`, `max_ratio`, ratios read as PHP's `sscanf('%f/%d')`), with the size read from the upload's header as PHP's `getimagesize` for PNG, GIF, JPEG, WebP and BMP (checked against PHP 8.2 on 16 headers). Only the first 256 KiB are read, every offset is checked, and a cut or malformed header fails the rule; an SVG passes. With this, every rule of Laravel 13's `validation.php` has a Daravel string rule or builder.
- `email` takes Laravel's modes (wave 9, W9.4a): `email:rfc,dns`, `email:filter`, `email:filter_unicode`, `email:strict` and `email:spoof`, or `Rules.email(rfc: true, dns: true, ...)`; the DSL no longer drops them. Every mode given must pass. `filter`/`filter_unicode` are PHP's `FILTER_VALIDATE_EMAIL`, read in one pass over the address instead of with PHP's regex, whose lookaheads backtrack exponentially without PCRE's backtrack limit (57 characters took 18 s in Dart); compared with PHP 8.3 on 3 857 addresses; `dns` follows egulias' `DNSCheckValidation` (reserved and single-label domains fail, a parent name may answer, a null MX fails, at most 4 names looked up per address); `rfc`/`strict` keep the current check until the egulias RFC parser is ported; `spoof` needs ICU and throws `UnsupportedError` when the rules are built (`Rules.email(spoof: true)`, or a `Validator` with `email:spoof`), not on each value checked. `dartisan lint` reports `spoof` and unknown modes.
- `active_url` / `Rules.activeUrl()`: the URL's host has an A or AAAA record; an IP address fails, as in Laravel.
- `DnsResolver` and `SystemDnsResolver`: A/AAAA through the operating system, MX through a small UDP client (random id and source port, answers only from the server asked and only to the question asked, bounded parsing, truncated or missing answers fall back to A/AAAA), 2 seconds per lookup. Bind another in the container; `daravel_test` has `FakeDnsResolver`, as Laravel's `fakeDnsLookups`.
- Laravel's object rules (wave 9, W9.4a): `Rules.when` / `Rules.whenInput` and `Rules.unless` / `Rules.unlessInput` (`Rule::when`/`Rule::unless`, decided once per validation on the whole input, as `filterConditionalRules`), `Rules.forEach` and `Rules.forEachNested` (`Rule::forEach`, rules built per element; keyed rules validate keys of each element and are part of `validated()`), and `Rules.anyOf` / `Rules.anyOfKeyed` (`Rule::anyOf`, each alternative validated on the value alone, with Laravel's `any_of` message). Each is also a chain step. `when`/`unless`/`forEach` nest at most `Validator.maxRuleNesting` (8) levels, so a `forEach` that returns itself fails with an error naming the attribute instead of looping; Laravel has no limit.
- The `when`/`unless` rules and the `forEach` rules are expanded for every attribute before any rule runs, as Laravel's `addRules` does. So a dependent rule (`accepted_if:flag,true`, `exclude_if`, `present_if`, ...) compares the other field as a boolean when a `when` or `forEach` gave it a `boolean` rule.
- Validation: the twelve presence rules of Laravel 13 that Daravel lacked, as strings and as `Rules.*` builders, with Laravel's messages and placeholders: `missing`, `missing_if`, `missing_unless`, `missing_with`, `missing_with_all`, `present_unless`, `present_with`, `present_with_all`, `prohibited_if_accepted`, `prohibited_if_declined`, `required_if_declined`, `required_array_keys`; `invalid_validation_rule` knows them (wave 9, W9.4a).
- Validation: `rule_completeness_test.dart` keeps the string rules, the `Rules.*` builders and the rules of Laravel 13's `lang/en/validation.php` in step; a Laravel rule with no Daravel rule fails it unless it is listed there by name (only `uploaded`, a message and not a rule).
- Validation: typed rule arguments (wave 9, W9.4b). `Field<T>` names an input field once (`static const email = Field<String>('email')`): it is the key of `rules()`, `messages()` (`email.on(Rules.required())` is `email.required`) and `attributes()`, and any rule argument that takes a field name (`Rules.same(password)`), so a misspelt field does not compile. `Rules.of(User.definition).unique(User.cols.email)` and `.exists(User.cols.id)` read the model's table with its typed columns; the model is fixed by `Rules.of`, so a column of another model does not compile. They make the same `UniqueRule`/`ExistsRule` as `Rules.unique('users', 'email')`.
- ORM: typed columns (wave 9, W9.1). `dartisan model:sync` writes `static const cols = (...)` into a model's accessors region, one `ModelColumn<Model, Type>` per column, so `User.cols.` lists the columns in the editor and a misspelt one does not compile. A token is the column's name at run time: the SQL is the string's. `where`, `orderBy`, `orderByDesc`, `select`, `groupBy`, the aggregates and now `latest`, `oldest`, `value` and `pluck` take it; elsewhere write `User.cols.email.name`.
- Tests: `test/typed_api/compile_negative_test.dart` (tag `typed-api`) analyzes snippets that must, or must not, compile against the typed API.
- ORM: typed create and update (wave 9, W9.13). `dartisan model:sync` writes `createWith`, `makeWith`, `fillWith` and `updateWith` into a model's accessors region: its fillable columns (by `fillable:` and `guarded:`, as `ModelDefinition.isFillable`) as typed named parameters, through `create`, `make`, `fill` and `update`. A column with no default is `required` in `createWith`/`makeWith`, so leaving it out does not compile; a misspelt column does not compile either. In `fillWith`/`updateWith` a nullable column is a `Patch<T?>`: `Patch(null)` sets it to null, the default `Patch.absent()` leaves it. Without a fillable column nothing is written, with a warning. The starter and `dartisan new` use `User.createWith` and `updateWith`.
- `Patch<T>`: an extension type that tells "leave the column" from "set it to null".
- Validation: typed form requests (wave 9, W9.5). `FormRequest<D extends ValidatedData>`: a request names its input type `D`, an extension type over `ValidatedData` with one getter per `Field`, and `validateRequest(request)` returns it (no conversion: it is the same object). `ValidatedData.field<T>(Field<T>)` reads a field as its declared type, converting as the typed accessors do; a value the field's rules let through but `T` cannot hold (a `Field<int>` without `integer`), or a missing value of a non-nullable field, is a `StateError` naming the field, the declared type and the type of the value (never the value: it is user input and reaches the log). `extends FormRequest` without a type argument is `FormRequest<ValidatedData>`, as before.
- ORM: typed relations (wave 9, W9.3). `dartisan model:sync` reads a model's `relations:` map and writes `static const rels = (...)` (one `RelationToken<Model, Related>` per relation), a typed getter (`user.posts`, `ModelCollection<Post>`; `Post?` for a single model, `Model?` for `MorphTo`) and a loader (`user.loadPosts()`). `User.rels.` lists the relations; `User.rels.posts.nested(Post.rels.comments)` is `posts.comments` and only follows the models; `User.rels.posts.only([Post.cols.id, Post.cols.title])` is `posts:id,title` and only takes the related model's columns. A token is the relation's name at run time: `with_`, `withCount`, `load` and the others see the same string. A relation named like a column accessor, a `Model` member or a keyword is left out with a warning; so are a relation and a column accessor named `cols` or `rels` (the static records). A loader whose name is taken (`Model.load`/`loadMissing`, a column accessor such as `loadPosts` for `load_posts`, a relation or another loader) is not generated, with a warning naming both.
- `string_column_name` can be enabled like the other opt-in rules (`diagnostics: string_column_name: true`, `dartisan lint --enable=string_column_name`): `LintConfig.rulesIn(root)` builds it over the project's `lib/app/models` (`StringColumnName.forProject`), and `dartisan lint` and `expectLintClean()` run it; `projectRuleNames` lists the opt-in rules built per project.
- `string_column_name` offers its fix: the column string becomes the model's token (`User.cols.email`), named as the query chain names the model; a `const` list loses its `const` (the message then says `(removes const)`); not offered in a list typed `<String>`.
- `daravel_lints_plugin` runs `string_column_name` (opt-in) over the models each file refers to (resolved by the analysis server, under `lib/app/models` of the file's package), each read through the server (unsaved edits count) and parsed once per modification stamp, so a file analysis costs under 1 ms with 200 models (0.6 to 0.7 ms measured on Windows) (`ModelIndexCache`, `DaravelAnalysisRule.stringColumnName`), with its quick fix and "Fix all in file".
- `ModelColumnIndex.ofSources` and `ModelColumnIndex.merge` build an index from model sources or other indexes.
- `daravel_lints` fixes (W9.8): `LintRule.fixFor(unit, node)` returns a `LintFix` (message and text edits, `apply(source)`), `LintRule.fixesIn(unit)` every fix in a file, and `LintFixMerger` combines them so an edit two fixes share is made once; `daravelName` and `leaveConstantContext` are the helpers a fix uses to name a `package:daravel` member and to leave a constant context.
- `string_validation_rule` offers its fix: the string rule list becomes the `Rules` chain the finding names (`ruleChainSource`), with the import's prefix or an added import. Not offered for interpolated or adjacent strings, in a list or map typed to hold strings (by its type arguments, or by the variable, field, method, getter or function it initializes or returns from), in a `const` variable or `const` constructor call, or when the import hides `Rules`; a `const` list or map loses its `const` when that is enough, and the message then says `(removes const)`.
- `daravel_lints_plugin` offers each rule's fix as a quick fix, with "Fix all in file" (`DaravelFix`); today that is `string_validation_rule`.
- `dartisan lint --fix` applies the fixes the rules offer (the editor quick fixes: `string_validation_rule`, `string_column_name`) to the files `dartisan lint` reads, leaving findings silenced with `// daravel-lint-ignore:` alone, then runs `dart format` on the files it changed and `dart analyze` on them together with the rest of their library (a part shares its library's imports, so an import a fix adds can break a part that was not changed): a file whose library has errors is compared with its text before the fix (kept in memory, analyzed again), and put back when the fix added errors, which it says. When `dart analyze` does not run (it cannot start, or ends without a verdict, or reports an error in a file it was not asked about; paths are compared in their real form, so a symbolic link, macOS's `/var` or a Windows 8.3 short name in the project path does not hide an error) or a write fails (a file open elsewhere, no permission), every file written is put back and the command fails, naming the cause. Each file is written whole (a temporary file renamed over it, keeping its permissions on Linux and macOS), so a killed run never leaves one half written; a `*.lint-fix.tmp` such a run left is removed on the next run (listed with `--dry-run`). `--dry-run` prints the changed lines (Myers' diff: a long file with fixes far apart stays cheap) and writes nothing. Without `--force` it refuses files with uncommitted changes, files git ignores, and a project outside a git work tree, so `git checkout` can always undo it. After fixing it reports what is left, as `dartisan lint` does; with `--json` its own lines go to stderr, so stdout is only the JSON of what is left. A `dart format` that cannot run is reported (the files are still analyzed); a part not generated yet (`part 'x.g.dart';`) is left out of the analysis; git paths are read NUL-separated, so a non-ASCII path is listed as it is.
- `daravel_lints`: `fixSource(source, path, rules:)` applies every fix in a file (a fix left out for an overlap is taken in a later pass), and `lintDirectories` names the folders `dartisan lint` reads.
- `dartisan_cli`: `planLintFixes`, `lintFixDiff`, `lineEdits`, `uncommittedFiles`, `analyzeErrors`, `countAnalyzeErrors`, `machineFields`, `libraryFiles`, `writeFileAtomically` and `removeStaleLintFixFiles` (the pieces of `lint --fix`); `LintCommand(analyzer:)` replaces the `dart` it analyzes with (tests).
- `QueryBuilder.absent`: the default of the optional operator and value of `where` and its relatives, which tells a left-out argument from `null`; a method that passes them on (a model's `where` static) uses it as its own default.
- `daravel_reverb_client`: `EchoAuth.bearer` and `EchoAuth.endpoint` take a `timeout` (30 s by default); an authorization that takes longer fails with `EchoAuthException(channel, 0, 'timeout')`. Without a `client` of the application's, one HTTP client is made when first needed, used for every authorization and closed by `Echo.disconnect` (a client the application gives is not closed).
- `TimeoutExceededException` (Laravel's `TimeoutExceededException::forJob`, "<name> has timed out."): the error of a job failed for running past its timeout, in `failed_jobs`, `JobFailed` and `failed()`. It implements `dart:async`'s `TimeoutException`. `JobProcessor.failsAfterTimeout(payload, attempts, tries:)` is the rule of Laravel's timeout handler (tries used up or `retryUntil` passed, then the last allowed exception of `maxExceptions`, then `failOnTimeout`); `JobProcessor.failReserved` fails a reserved job without running it; `WorkerOptions.failBeforeRun` lets a supervisor fail a job at its reservation. Guide: [Background work](docs/guide/background.md).
- `daravel_horizon` dashboard API (Blueprint #134 §3.7, H4a): `withHorizon(middleware:)` serves `HorizonDashboard.routes` under `HORIZON_PATH` with Laravel Horizon's route names (`horizon.stats.index`, `horizon.workload.index`, `horizon.masters.index`, `horizon.monitoring.*`, `horizon.jobs-metrics.*`, `horizon.queues-metrics.*`, `horizon.pending-jobs.index`, `horizon.completed-jobs.index`, `horizon.silenced-jobs.index`, `horizon.failed-jobs.*`, `horizon.retry-jobs.show`, `horizon.jobs.show`) plus `horizon.stream` (server-sent stats and workload every second, ending when the server drains) and `horizon.retry-all`; outside `local` the `viewHorizon` gate or `HorizonDashboard.auth` decides every request, 404 with `HORIZON_ENABLED=false`. Batches wait for a core batch repository. The `process` store records silenced jobs (`silenced`, `silencedTags`), monitored tags, metric snapshots per job and queue, and a summary; `horizon:snapshot` asks the running Horizon to take one. Core: `QueueManager.retryFailed(id)` and `retryAllFailed()`, which `queue:retry` now uses (its output is unchanged).
- `daravel_horizon` dashboard page (H4b): `HORIZON_PATH` and `HORIZON_PATH/{tab}` (`horizon.index`, `horizon.view`) serve one page built with `package:daravel/html.dart` (`horizonPage`, `horizonTabs`): Dashboard, Monitoring, Metrics, Workload, Pending, Completed, Silenced and Failed; its inline style and script carry a fresh CSP nonce, every value is shown as text, the dashboard follows `/horizon/api/stream` and falls back to polling, and Retry sends `X-XSRF-TOKEN` when a session cookie exists. `dartisan horizon --dashboard=[host]:port` serves only the dashboard on a port of its own (`HorizonCommand.serveDashboard`, `HorizonRoutes`). `daravel_pulse`: the Queues card links to the dashboard when a `horizon.index` route exists (`Pulse.horizonPath`).
- `daravel_horizon`: the `database` store (`HORIZON_STORE=database`, `HORIZON_STORE_CONNECTION`): `DatabaseHorizonStore` keeps the jobs Horizon shows, their counts, the monitored tags and the metric snapshots in the tables of `CreateHorizonTables` (`horizon_jobs`, `horizon_job_counts`, `horizon_job_tags`, `horizon_monitored_tags`, `horizon_snapshots`; add it to the migrations, as `CreateSessionsTable`), so a dashboard served by another process than `dartisan horizon` shows what its workers recorded. Records are buffered per isolate and written in batches (every 250 ms or 100 jobs) outside the job's transaction, the newest record of a job winning when two workers write it at once; the buffer is written at shutdown, before the connections close; a record dropped (buffer full, store closed, database failing) is counted in `horizon_store_dropped_total{store,reason}` and logged at most once a minute. Writes trim up to 100 rows past their retention, at most once a second per store (`HorizonConfig.trim`: completed, failed, monitored), portably across SQLite, PostgreSQL and MySQL; `dartisan horizon:prune` trims all. Laravel Horizon keeps its data in Redis and creates no table, so a database shared with Laravel has no `horizon_*` table to collide with.
- `dartisan horizon` warns when it runs with `HORIZON_STORE=process` and serves no dashboard of its own (`--dashboard`): a dashboard in another process would show nothing.
- `JobProcessing.timeout`: how long the handler may run, the value the processor enforces (the worker's `--timeout` when given, otherwise the job's own `timeout`), so a supervisor kills a worker whose handler blocks at the same point.
- `daravel_horizon`: `HorizonConfig.check` (boot and `dartisan doctor`) warns when `HORIZON_HEARTBEAT_MS` is under 250 ms outside `APP_ENV=testing`: an idle worker is killed after four silent heartbeats, and a busy host delays heartbeats by a few hundred milliseconds, so healthy workers were killed. The Horizon guide says so.
- `daravel_horizon` install and sample (H4c): `dartisan pub:add horizon` adds the dependency, `.withHorizon(createApp: createApp, middleware: ['auth', 'can:viewHorizon'])`, `horizonCommands` (from the new `package:daravel_horizon/commands.dart`) and the `HORIZON_*` lines of `.env.example`, and says how to define the `viewHorizon` gate and schedule `horizon:snapshot`. `apps/horizon_demo`: two supervisors, three jobs (quick, slow, flaky), `POST /demo/dispatch`, embedded or apart (`dartisan horizon --dashboard`), tested in CI.
- `daravel_redis`: the `redis` Horizon store (`HORIZON_STORE=redis` with `withRedis()`; Blueprint #134, H6a). `RedisHorizonStore` keeps what Horizon shows in keys under `REDIS_PREFIX` and the hash tag `{daravel:horizon}` (one slot on a Redis Cluster, so each Lua script runs on one node), written in batches (every 250 ms or 100 jobs, one script each, all keys through `KEYS`, the time through `ARGV`) outside the job's zone, and closed at shutdown. Job lists are bounded by retention and by `HORIZON_STORE_MAX_PER_STATUS` (10 000, `HorizonConfig.storeMaxPerStatus`): about 15 MB of Redis at any rate; a job's hash is deleted, atomically, once no list or monitored tag refers to it. The counts behind `rates`, `summary` and the metric snapshots live in per-second, per-minute and per-hour buckets and a snapshot accumulator, so the list limit never cuts them. Every key but the monitored-tags set expires by itself. A record that cannot be written is counted in `horizon_store_dropped_total{store="redis",reason}`. Measured: 3 ms of Redis time for a batch of 100 records. Tested on a standalone Redis 7.4 and on a three-node Redis Cluster.
- `daravel_horizon`: `HorizonStoreDrivers` (`extend(name, factory)`), through which a package adds a `HORIZON_STORE` (as `withRedis()` adds `redis`), and `BufferedHorizonStore`, the stores `withHorizon()` closes at shutdown (`DatabaseHorizonStore`, `RedisHorizonStore`).
- `WorkerOptions.onReserved`: called synchronously with each job the moment the driver reserved it, before it is decoded (`fromJson`), announced (`JobProcessing`) or run. An error it throws is logged and the job is processed all the same. `WorkerOptions.onFinished`: called once the worker is done with each such job, whatever happened (processed, failed, released, deleted, or failed before it ran), since not every way out has a lifecycle event.
- `QueuedJob.reservedUntil`: for a queue that reserves, the moment before which the driver never hands the job to another worker, on the clock of the process that pops next. The database queue counts whole seconds (`reserved_at`), so a job popped at second *r* with `retry_after` *R* is kept until exactly second *r + R*: 2 to 3 s after the pop for a `retry_after` of 3 s, and a `retry_after` of 2.5 s counts as 2. The Redis queue keeps it until the pop plus `retry_after` to the millisecond (the stream engine on the Redis server's clock). `null` from a driver that does not say.
- `ExtendingQueueDriver`: a queue that reserves and says how far it extended a running job's reservation (`extend`, the new end with the guarantee of `QueuedJob.reservedUntil`, or `null` when nothing changed). The database and Redis queues implement it; `touch` stays as it is.
- `WorkerOptions.extendEvery` (how often a running job's reservation is extended; half `retry_after` by default, above zero) and `WorkerOptions.onReservationExtended` (told each new end).
- `daravel_horizon`: `HorizonStore`, the contract of where Horizon keeps what it shows (recorded jobs, monitored tags, metric snapshots), so the `database` and `redis` stores (`HORIZON_STORE`) can serve a dashboard in another process. `ProcessHorizonStore` is the store in the process's coordinator and stays the default; `horizonStoreOf(container)` gives the bound store, else that one. The workers, the master (`HorizonMaster.horizonStore`) and the dashboard go through it; what they read and write is unchanged.
- `serve` and `dartisan doctor` say when more isolates of one process can be busy at once than the Dart VM runs at a time (#574). The isolates of a process are one group for the VM, which runs 16 of them at the same time with its default flags, the main isolate among them, and half of `--new_gen_semi_max_size` (megabytes) with that flag; one more isolate that has work to do waits for another one, also when cores are idle. Counted are the HTTP isolates (`APP_ISOLATES`), for each of them its hashing isolates (`HASH_CONCURRENCY`; every HTTP isolate has a pool of its own) and its `Concurrency` workers, the main isolate next to several HTTP isolates, and the embedded queue worker, scheduler and workers. `serve` (and `reverb:start`, which starts its server the same way) logs a warning at its start in production, from the flags its own VM was started with; `doctor` shows a note, which never fails `doctor --production`, from `DART_VM_OPTIONS` in the environment it runs in. The warning and the note start or hold back no isolate; the default of `HASH_CONCURRENCY` that keeps a default configuration within the number is under Changed.
- `package:daravel`: `isolateBudgetAdvice`, `isolateRunBudget`, `defaultIsolateRunBudget`, `vmOptions` and `ServeOptions.embeddedIsolates`; `dartisan_cli`: `DoctorCommand(dartVmOptions:)`.
- Deployment guide, "Concurrency": which isolates of a process count, what was measured, and the four ways to stay within the number (a lower `HASH_CONCURRENCY`, processes, `DART_VM_OPTIONS=--new_gen_semi_max_size`, fewer isolates in blocking native calls).
- `QueueLockKeys`: the cache keys of a job's unique lock, `WithoutOverlapping` lock and debounce owner (ADR-041, `docs/adr/0041-laravel-queue-lock-keys.md`).
- `daravel_medialibrary`: `MEDIA_MAX_IMAGE_PIXELS` (40 000 000), `MEDIA_MAX_IMAGE_FRAMES` (1 000) and `MEDIA_MAX_CONCURRENT_CONVERSIONS` (2), as `MediaLibraryConfig.maxImagePixels`, `maxImageFrames` and `maxConcurrentConversions`; a value below 1 stops the boot with a `ConfigException`. `convertImage` takes `maxPixels`, `maxFrames` and `maxConcurrent`, `convertImageSync` takes `maxPixels` and `maxFrames`; `ImageTooLargeException`, and `activeImageConversions` for the conversions running in an isolate.
- Multipart limits from the environment: `HTTP_MULTIPART_MAX_PARTS` (1 000), `HTTP_MULTIPART_MAX_FILES` (20), `HTTP_MULTIPART_MAX_FIELD_BYTES` (1 MiB), `HTTP_MULTIPART_MAX_PART_HEADER_BYTES` (16 KiB) and `HTTP_MULTIPART_MAX_PART_HEADERS` (100), `0` for no limit (`MultipartLimits.fromEnv`, `MultipartLimits.unlimited`, `anyUnlimited`). The kernel gives them to every request (`HttpKernel(multipartLimits:)`, `Request.multipartLimits`), so the test client reads a multipart body as the server does; before, every request used the defaults. Above a limit the body is refused as before: `400`, or `413` for a field. `dartisan doctor` warns in production when a request header limit (`HTTP_MAX_HEADER_BYTES`, `HTTP_MAX_HEADER_LINE_BYTES`, `HTTP_MAX_HEADERS`) or a multipart limit is `0`.
- `daravel_mysql`: `MySqlDriver.defaultSessionTimeZone` (`+00:00`), `sessionTimeZone` (the zone every connection of the pool sets: `DB_TIMEZONE`, or the default) and `timeZoneOption` (reads `DB_TIMEZONE`: missing, empty or blank is the default).
- `DatabaseManager.isRetryable(error, connection:)`: whether a statement's error is one a retry may clear (a deadlock or serialization failure, SQLite busy or locked), what `transaction(attempts:)` retries, for a statement run alone.
- `daravel_reverb_client` (Blueprint #135, R4a): a Pusher protocol 7 client after Laravel Echo in pure Dart (VM, Flutter, web) for Laravel Reverb, Daravel and Pusher, without a dependency on the server. `Echo.reverb(key:, host:, path:, auth:)` with `channel`, `private`, `encryptedPrivate`, `join` (presence `here`/`joining`/`leaving`), `listen` with Laravel Echo's event names, `whisper`/`listenForWhisper`, `notification`, `leave`/`leaveAll`, `socketId` (`X-Socket-ID`), `connectionState`; pings by `activity_timeout`, reconnects with exponential backoff and jitter and subscribes again; cache channels; encrypted channels opened with the authorization's `shared_secret`; `EchoAuth.bearer`, `EchoAuth.endpoint`, `EchoAuth.custom`. `bench/interop` runs the Laravel Echo scenarios with it against Daravel and Laravel Reverb.
- The `/reverb` dashboard (Blueprint #135, R3b): `withReverb(dashboard: '/reverb', middleware: [...])` (in place of R3's `dashboard:` middleware list and `dashboardPath:`, before the package's first release) serves a page from `package:daravel/html.dart` with tabs Overview (connections per application and isolate, channels by type, messages per second, fan-out p50/p95), Limits (slow consumers, rate limited, refusals by reason), Apps (without secrets) and Workers, a CSP nonce per response and every value written as text; `GET /reverb/api/stats` (what `reverb:stats --json` prints), `/api/apps`, `/api/stream` (server-sent events every second, a random `retry:`, ended by the drain) and `POST /api/restart` (`reverb:restart`). Outside `local` and `testing` every route answers 403 until `middleware:` guards it; `dashboard: ''` serves none. The numbers come from `/metrics`: this process's, or a `reverb:start` server's at `REVERB_METRICS_URL`. `ReverbReport` moves to the main library and reads fan-out percentiles, `reverb_rate_limited_total` and `realtime_slow_clients_total`; `ReverbDashboard`, `reverbPage`, `reverbTabs`. `pub:add reverb` registers `.withReverb(middleware: ['auth', 'can:viewReverb'])` and prints the `viewReverb` gate; `daravel_pulse`'s *Reverb* card links to the dashboard (`Pulse.reverbPath`). Guide: [Broadcasting](docs/guide/broadcasting.md#reverb-dashboard).
- `daravel_reverb` (Blueprint #135, R3): the Pusher server in a process of its own, after Laravel Reverb. `withReverb()` reads `ReverbConfig` (`REVERB_SERVER_HOST/PORT/PATH/ISOLATES/AUTH`, `REVERB_HOST`, `REVERB_APPS` with the entries of Reverb's `config/reverb.php` as JSON, `REVERB_APPS_PROVIDER`, `REVERB_APPS_CACHE_TTL`; secrets never in `toMap`; checks for duplicate ids or keys, origins that are not host names, secrets under 32 bytes) and gives the server its applications (`ReverbApps.fromEnv`, `ReverbApps.database()` with `DatabaseAppProvider` and `CreateReverbAppsTable`). `dartisan reverb:start [--host] [--port] [--path] [--hostname] [--isolates] [--debug]` serves only the broadcasting routes, `/up`, `/up/ready` and `/metrics` in worker isolates; `reverb:restart` drains every isolate over `REVERB_DRAIN_SPREAD` and spawns it again; `reverb:stats [--url] [--token] [--json]` reads the server's `/metrics`. The commands are in `package:daravel_reverb/commands.dart`; `dartisan pub:add reverb`. Core hooks, additive: `Application.serveBroadcastingOnly(path:, auth:, debug:)` and `servesBroadcastingOnly`; `Application.restart()` and `restartRequested` (a supervisor worker that restarts is spawned again at once, not counted as a crash: `WorkerRestarting`); `ApplicationBuilder.withBroadcastApps(factory)` (the app provider made at boot; `withBroadcasting(apps:)` still wins); `PusherObserver.frame` and `PusherFrameLog` (frames with signatures masked); `Application.configChecks` (the checks boot runs), which `dartisan doctor` now runs too, so a package's checks (`withConfigCheck`) appear in `doctor --production`. Guide: [Broadcasting](docs/guide/broadcasting.md#a-separate-websocket-server).
- Rolling restarts (Blueprint #135, after R3). `Supervisor.rollingRestart({readyTimeout})` restarts the workers one at a time, the next only once the previous one's replacement is ready, so the server keeps accepting connections; `readyTimeout` (30 s) counts from the old worker's exit, whose drain is bounded as at shutdown. A replacement that is not ready in time, or fails, stops the round there and the other workers serve on; a worker respawning already is skipped, and while stopping every worker is. One round at a time: calls during a round make one more round after it. The result is a `RollingRestart` (`WorkerRestartOutcome` per worker, `WorkerRestartStatus`), logged and dispatched as `WorkersRestarted` in the main isolate. `ApplicationBuilder.withSupervisorHook(SupervisorHook)` runs code in the main isolate once the workers started, with its booted application (kept only while a hook returned a stop function) and the supervisor; a hook's errors are logged. `Application.supervised` is true in a supervisor's workers (`markSupervised()`). `daravel_reverb`: with several isolates, `reverb:restart` is heard once by the main isolate, through one signal store connection, and rolls the workers; with one isolate nothing changes.
- `daravel_scout`: `hybrid(rerank: true)` orders the first 1 000 fused models by their cosine similarity to the query's vector, computed in Dart with `Float32x4` (a scalar loop for the dimensions past the last multiple of four) on the vectors the database already returned with the models, so no other query runs and no vector store is kept in memory. Models without a vector (the embedding column not selected in `constrain()`) follow in fused order. About 3× faster than a scalar cosine for 1 000 candidates of 1 536 or 3 072 dimensions (Windows x64 AOT, `bench/bin/scout_rerank.dart`; numbers in the package README). Without `rerank` nothing changes. `daravel_scout` now depends on `postgres` directly, to read pgvector's binary form. No new export.
- Request header limits in the server: `HTTP_MAX_HEADER_BYTES` (the request line and headers together, 32 KiB), `HTTP_MAX_HEADER_LINE_BYTES` (one header, 16 KiB) and `HTTP_MAX_HEADERS` (100, as Apache's `LimitRequestFields`); above any of them the request is refused with `431 Request Header Fields Too Large` and its connection closed, before routing, middleware and the request scope, for a WebSocket handshake too, and logged at most once a second without the header's value. `0` turns a limit off. They bound what the application parses (cookies, tokens, every middleware reading a header); `dart:io` still reads up to 1 MiB before the server sees a request. `ServeOptions.maxHeaderBytes`, `maxHeaderLineBytes`, `maxHeaders` and their defaults `ServeOptions.defaultMaxHeaderBytes`, `defaultMaxHeaderLineBytes`, `defaultMaxHeaders`.
- Multipart part header limits: `MultipartLimits.maxPartHeaderBytes` (16 KiB, as busboy) and `maxPartHeaders` (100). A part whose header block goes past either is refused with `400` before `package:mime` buffers it; before, a part's headers were buffered up to the body limit (50 MiB). The body is scanned once, in linear time.
- The daravel.dev landing page (English and Indonesian) has a panel "Strings or typed: both are Daravel" with five pairs, the same code written with the strings Laravel taught and with Daravel's typed forms: middleware aliases and `Mw` tokens (`['auth', 'throttle:60,1']`, `[Mw.auth(), Mw.throttleLimit(maxAttempts: 60)]`), a query with column names and with `Post.cols`, eager loading with relation names and with `User.rels`, rule strings and the `Rules` chain, and `const Duration(minutes: 10)` and `10.minutes`; the two sides stand one above the other, and side by side from 1180 pixels wide, where each pane shows its whole code (the test file that holds the pairs is formatted at 66 columns with `// dart format width=66`). The guide's "Getting started" page (English and Indonesian) has a section "Strings or typed" with a table of equivalents, the same pairs, and the APIs that take only strings so far (the relation names of `attach`, `detach`, `sync`, `toggle`, `relatedQuery` and other model methods, the columns of `whereIn`, `whereNull`, `whereBetween` and other `where…` methods of a model query, `DB.table()` queries, the middleware aliases packages register). Every pair is a pair of regions of `packages/daravel/test/docs/strings_and_typed_test.dart`, which checks that both forms send the same SQL with the same bindings, give the same middleware and statuses, the same validation errors and the same `Duration`, and that the code spans of the guide's table are code of those regions; the landing page reads the same regions, and `tool/docs/generate.dart --check` fails when one is gone.
- `daravel_test`: `runDartScript(script, arguments:, environment:)` runs a Dart program as a process of its own for a test of what only a process shows (its output after a shutdown, its exit code). It runs on the bare VM (`dartvm`) with the workspace's package config instead of `dart run`, which copies the native assets again: on Windows a test runner that has already opened SQLite holds `.dart_tool/lib/sqlite3.dll`, and that copy failed. It falls back to `dart run` on an SDK without `dartvm`.
- `DB.afterRollback(callback)` / `DatabaseManager.afterRollback` (G1.5, Laravel's `DB::afterRollBack`): runs when the active transaction level rolls back, and before a retry of `transaction(attempts:)` runs the body again, to undo what the body did outside the database (a unique lock taken at dispatch). A released savepoint passes its callbacks to the level around it, so that level's rollback still runs them; Laravel drops them there, Daravel keeps them on purpose. A failing callback is logged, the others still run, and the caller gets the error that caused the rollback.
- `Request.port`: the port the client used, as Symfony's `Request::getPort()` reads it. From a trusted proxy's `X-Forwarded-Port`, else the port of its `X-Forwarded-Host`, else the port of `Host`, else the default of the scheme. A trusted `X-Forwarded-Port: 0` gives the scheme's default, as there.
- `Job.uniqueKeyHashesDisplayName` (ADR-041): a job whose Laravel class defines `displayName()` sets it, and its unique lock is `laravel_unique_job:<xxh128 of the display name>:<uniqueId>`, as `UniqueLock::getKey` builds it (12.x and 13.x), so both applications take the same lock. `QueueLockKeys.unique(displayName, uniqueId, hashed:)` builds that key; the conformance test checks it against the value PHP gives.
- `JobPushFailedAfterCommit` event and `queue_after_commit_push_failures_total{connection}` on `/metrics`: a job dispatched inside a transaction that could not be pushed after the commit (its unique lock and debounce owner were given back; the error reaches the caller of `transaction()`, logged once; a listener that throws does not replace it).
- Validation messages name a field by the application's translation line `validation.attributes.<field>` (the `attributes` array of Laravel's `lang/<locale>/validation.php`, registered with `withTranslations`), which the validator never read: after the `attributes:` argument of `request.validate`, `Validator` and `FormRequest.attributes()` and before the field's own name, in the request's locale and then in the fallback locale. The order is Laravel's `getDisplayableAttribute`, measured in Laravel 13.44.1 on 156 rows (12.74.0 answers the same): for the field's own key (`items.0.price`) the custom attributes and then the lines, each answering with its entry under that key or, without one, under the rule key (`items.*.price`), and then the same for the rule key. The other fields a message names (`:other` of `same`, `different`, `prohibits`, `required_if` and the rules like them, `:values` of `required_with` and the rules like it, `:date` of `after` and `date_equals`, the list of `in_array`) are named the same way, and a line is looked up once per validation run however many rules fail on its field. What stays different from Laravel is listed in the validation guide under "Field names in messages": a key with `*` counts only when it is the rule key, a line missing in the locale is taken from the fallback locale line by line, a field without a name is shown as written with `_` as spaces, a line that is not a string is shown as its text, and a JSON line under the same key names the field too. The Flutter client generated by `client:flutter` validates with the names it was generated with and does not read these lines (#489).
- `Xxh128`: XXH3-128 (default secret, seed 0) in pure Dart, the same digest as PHP's `hash('xxh128', …)`, ported from xxHash v0.8.2 (BSD 2-Clause, notice kept in the source). Laravel uses it for the queue lock key of a job class that defines `displayName()` (ADR-041); tested against xxHash's own sanity vectors (lengths 0 to 4161, every length path and block boundary) and against values computed by PHP 8.2.

### Changed

- `daravel_mysql` enforces `DB_QUERY_TIMEOUT` on the server (#156): each pooled connection sets `max_execution_time` (MySQL 5.7.8+, `SELECT` only) or `max_statement_time` (MariaDB 10.1+) once, and a statement past it fails with the new `StatementTimeoutException` (code 3024 or 1969, the `previous` of the `QueryException`, never retried) without the second connection `mysql_dart` opened for `KILL QUERY` (a connect with no timeout of its own). Outside a transaction a client backstop (`MySqlDriver.backstopGrace`, 5 s past the timeout) closes a connection that still has not answered, and the pool replaces it; inside one only the server bounds the statement. `MySqlDriver(statementTimeoutMode:)` and the connection option `statement_timeout_mode` (`StatementTimeoutMode.server`, the default, or `client` for the previous behaviour), `MySqlDriver(onWarning:)`; a server that refuses the variable (1227, 1193) falls back to `client` with one warning. `MySqlDriver.sessionTimeoutStatement`, `isTimeoutCode` and `serverSideTimeouts`.
- A failed login through a `ModelUserProvider` costs one password check, whatever the stored value or the credentials hold. `validateCredentials` answers through the new `HashManager.checkLogin`: the check runs against the stored hash when one can run against it, and otherwise against a dummy hash of the configured driver and cost, and the answer is then `false`. When no account matches, `equalizeLoginTiming` runs that dummy check on the provider's hasher, with the credential named by `passwordKey`. This holds for `Auth.validate`, `Auth.retrieveByCredentials`, `Auth.once` and for `attempt` and `validate` of the session guard. A check costs what the hash it runs against costs, so an account whose stored hash has other parameters than the configured ones is answered in another time until a successful login rehashes it.
- With a provider that is not a `ModelUserProvider`, and with a guard without a provider, `equalizeLoginTiming` runs its check when a credential whose name contains `password` is a string, and none otherwise: a provider that does not hash (a one-time code, an API key) and is sent no such credential costs no password check.
- The hashing costs are checked at boot: the application does not start when the configured driver cannot hash with its settings (`BCRYPT_ROUNDS` outside 4 to 31; for argon2id `ARGON_TIME` or `ARGON_THREADS` below 1, or `ARGON_MEMORY` below 8 times `ARGON_THREADS`; for pbkdf2 `PBKDF2_ITERATIONS` below 1), and the `ConfigException` names the setting. The settings of the drivers that are not configured are not looked at; `Hash.make` throws that `ConfigException` when it is asked for a driver whose settings it cannot run, and so does a check against the dummy hash of a `HashManager` built by hand. The dummy hash is assembled from the configured parameters, so making it derives nothing.
- `Hash.check` answers `false`, before anything is derived, for a stored hash whose parameters are not run: a bcrypt cost outside 4 to 31; argon2id with `t` or `p` below 1, with `m` below 8 times `p`, or with `m` above `HashManager.maxArgonMemory` KiB (256 MiB; the configured `ARGON_MEMORY` when that is more); pbkdf2 without an iteration. `HashManager.isReadable` tells whether a check runs against a hash, and `Hash.info` never throws: a parameter that does not fit an integer is left out of its options.
- `ModelUserProvider.retrieveByCredentials` leaves the credential named by `passwordKey` out of the lookup, whatever its name, besides the credentials whose name contains `password` (Laravel's `EloquentUserProvider` leaves out those; the comparison is case-sensitive, there and here).
- `AuthManager.register`, and so `auth.token`, `auth.jwt`, `auth.viaRequest` and `auth.session` in `withAuth`, throws a `ConfigException` for a guard whose `name` is not the name it is registered as (naming the guard and both names), and for a guard whose `name` is that of a guard registered already (naming both guards): the request keeps the user and the token of each guard under the guard's name, so two guards of one name would share them, and one guard's `revokeCurrent` could delete a row of the other guard's table. Daravel 1.27.12 logged a warning for both and kept them. Registering the same guard object again changes nothing. The `onWarning` parameter of the `AuthManager` constructor, which carried those warnings, is deprecated and never called.
- `boolean:strict` is now honoured, as Laravel 12.x `validateBoolean` reads it: when the first parameter is `strict`, compared exactly (`boolean:strict`, `boolean:strict,x`, and the alias `bool:strict`; `bool` is an alias of `boolean` in Laravel too), only the values `true` and `false` pass and the error is the `boolean` message under the `boolean` key. It was read as plain `boolean`. One difference stays: Laravel does not trim a parameter, so `boolean: strict` and `boolean:strict ` (a space before or after) are not strict there, while Daravel's rule parser trims every parameter of every rule, so they are strict here; `boolean:x,strict` and `boolean:STRICT` are not strict in either. Plain `boolean` is unchanged and still accepts `'true'`, `'false'`, `1.0` and `0.0` (ADR-030). `Rules.boolean({strict})`, `BooleanRule(strict:)` and the `boolean({strict})` step of `RuleBuilder` and rule chains build the same rule.
- `client:flutter`: the generated runtime's `dispositionFilename` returns only a file name to save under: the part after the last `/` or `\`, without control characters, leading spaces or trailing spaces and dots, and `null` when nothing is left (a name of dots only); Windows device names (`CON`, `NUL`) are not refused. A route's summary and path, a model's description and the application's name are written into `///` comments on one line, and into `pubspec.yaml` as one quoted value.
- Generators write outside values (column names in `model:sync`, `.env` keys in `env:obfuscate`, route names and paths in `names:sync`, `make:migration --create/--table`, `make:model --table`, `make:command --command`) as escaped Dart string literals and one-line comments, so a quote, `$`, backslash or line break in them stays part of the value. `request:sync` copies a `Field` key's literal as written (it no longer escapes it a second time) and reads a key only from a literal on one line.
- `env:obfuscate`: a variable with no letter or digit (`_`) is named `value`, a reserved word gets `Value` (`IF` is `ifValue`), and names that clash get a number (`FOO_BAR` and `FOO__BAR` are `fooBar` and `fooBar2`). `--class` must be a class name (letters and digits).
- `build --docker` writes `Dockerfile` and `.dockerignore` each only when it does not exist yet, or with `--force`.
- `coordinator:stats` sends the application's `METRICS_TOKEN` without `--token` only to `APP_URL`'s host or a loopback address; to another host it is a usage error unless `--token` is passed.
- The coordinator learns its workers from one `CoordinatorHello` each channel sends when it opens, instead of from every request, and works out a call's priority only when it is not healthy (`served_by_priority` is sampled one call in 16 while healthy): the healthy path no longer pays for K1's bookkeeping on every message.
- The coordinator is `lagging` or `saturated` only on evidence of a queue: a probe's wait counts as lag only when at least `Coordinator.queueEvidence` (16) other messages were handled meanwhile. A wait with fewer (a busy host, a GC pause) or a late timer is starvation, shown as `starved_ms`/`starved_peak_ms` in `stats()` (`coordinator_starved_seconds`/`coordinator_starved_peak_seconds` in the metrics) and never a reason to refuse work. Before, a merely busy host made the coordinator refuse every bulk call.
- Rate limits are always asked of the coordinator; they no longer fail open at once while it says it is saturated, which turned limits off on a busy host (K1: `supervisor_test` failed 19 of 27 times under CPU load, main 0 of 30). Only their own timeout applies the failure policy, as before K1.
- Priorities per operation: a broadcast `publish`, a metrics `publish`, a worker report `publish` and a Horizon `record` are bulk (`PrioritizedService.bulkOperations`); subscriptions, the metrics scrape (`collect`, critical) and reading reports are not, so `/metrics` and new subscriptions keep working while the coordinator is saturated. Announcements and the workers' short-circuit name `service.operation`.
- A coordinator refusal is recognised by `CoordinatorReply.errorKind` (`CoordinatorErrorKind`), not by its text. A saturation recovers only after `recoverySamples` measurements below it and not while calls put off are waiting, and new calls go behind those calls, so one worker's calls keep their order. A broadcast rethrown in a retryable job keeps its original stack trace. A `RemoteCoordinatorChannel`'s timeout sweep runs detached (`runDetached`), not in the zone of the request whose call started it.
- A bulk call the worker refuses itself (its bulk buffer full under `BulkOverflow.refuse`, the oldest call dropped under `dropOldest`, or a bulk operation while the coordinator is saturated) now fails on the next turn of the event loop instead of with an already failed future. All refusals of one turn are failed together by one timer, each in its caller's zone. A sender that caught `CoordinatorOverloaded` and tried again at once used to spin in microtasks and starve its isolate's timers and sockets (16 such senders took a 16-core machine: a rate limit waited 21 s). The refusals of one turn are failed on the next turn, or after `RemoteCoordinatorChannel.refusalStormSpacing` (1 ms) when the previous refusal tick fired less than that ago: an occasional refusal costs one turn, while a sender retrying at once is held to about a thousand attempts a second (the next turn alone still let 16 such senders take a 16-core machine). Critical and normal calls are unchanged.
- A worker no longer refuses its own bulk calls forever on a stale "saturated": an announced state other than healthy that is not announced again within `RemoteCoordinatorChannel.staleHealthAfter` (3 s; the coordinator repeats it every second) counts as healthy. The coordinator remembers workers by name (`CoordinatorHello.worker`, given by the supervisor, embedded workers and Horizon workers), so a restarted worker replaces its old port and `forgetWorker` drops it; past `Coordinator.maxPeers` it forgets only the oldest worker instead of all of them, and learns a forgotten worker again from its next call while not healthy. Inside a batch, each call is judged by its own priority while the coordinator is not healthy, as when sent alone. A bulk call waiting for credit times out at its own deadline, not only once it reaches the head of the queue.
- `/metrics` of each worker shows `coordinator_bulk_dropped_total{service,overflow}` (bulk calls a full buffer dropped or refused: worker reports, metrics snapshots and Horizon records were dropped without a trace), `coordinator_bulk_waiting` and `coordinator_bulk_in_flight`.
- The coordinator's lag probe (`queue_lag_ms`) measures how long a message to its own isolate waits behind the others, or how late its timer fired past `Coordinator.defaultTimerSlack` (16 ms), whichever is larger. It used to measure only the timer, which on Windows fires 5 to 8 ms late on an idle loop (timer resolution 15.6 ms), so an idle coordinator there read several milliseconds of lag.
- A broadcast the coordinator cannot take, possible under a flood since the priorities above, does not become a 500 (nor a 500 after the transaction committed): it is dropped and told, as described under Added.
- The minimum Dart SDK is 3.14 (Flutter 3.50 ships it): every package's `environment: sdk` is `^3.14.0`, `dartisan new` writes that constraint, the repository pins Flutter 3.50.1 (Dart 3.14.0) in `.fvmrc`, and CI's oldest-SDK job runs Dart 3.14.0. The reason is Windows: up to Dart 3.13, each `dart run` and `dart test` deletes and copies the native libraries into the shared `.dart_tool/lib` again, so while a process started with `dart run` has the SQLite library loaded (the dev server, or the MCP server), every other `dart run` and `dart test` in the workspace fails with `PathAccessException: Cannot delete file ... sqlite3.dll` (#510). Dart 3.14.0 no longer does that (dart-lang/sdk#63933); measured on Windows with the starter application, beside a running `dart run bin/dartisan.dart serve` and beside `mcp:serve`: `dart run` and `dart test` fail on Dart 3.13.4 and pass on Dart 3.14.0.
- Pulse, the Reverb dashboard and the log viewer decide who may see them as the Horizon dashboard does (`DashboardGate`): open in `APP_ENV=local` only; elsewhere, `APP_ENV=testing` included, every route (Pulse's page and API; Reverb's page, tabs, stats, apps, stream and restart; the log viewer's page, files, entries, tail, download and delete) answers 403 unless the callback or the gate allows the request. Middleware never opens a dashboard any more: `withPulse`, `withReverb` and `withLogViewer` take `middleware: List<Object>?`, run it before that decision, and without it put the dashboard behind the `web` group when the application has sessions. `dartisan pub:add pulse`, `reverb` and `log-viewer` register `.withPulse()`, `.withReverb()` and `.withLogViewer()` and print the gate and the callback as next steps. Horizon moved onto `DashboardGate` without a change of behaviour.
- Horizon dashboard: a master status whose workers are not maps no longer fails `/api/stats` and `/api/workload` (those workers are on no queue); with `HORIZON_PATH=/`, a path that is not a tab is no longer the dashboard's (the application's own route answers, or 404) instead of a 403; `starting_at` is held at `HorizonDashboard.maxOffset` (100 000), so the pending list's count of a skipped queue reads at most 17 jobs one by one.
- Reverb and Pulse dashboards mounted at `/` keep their links and API requests on the current origin. A Reverb tab route accepts only its named tabs, so an application route or fallback keeps any other root path and an unknown dashboard tab is a 404 before authorization.
- `dartisan security:audit` (DARAVEL-SEC-012) advises upgrading `daravel_log_viewer` and its gate or callback, no longer middleware.
- A value taken from the request that a validation message shows is limited to 255 characters, followed by `...` when it is longer: `:value` of `required_if`, `accepted_if`, `declined_if`, `prohibited_if`, `missing_if` and `present_if` (the input of the other field), and `:unexpected` of `array_keys` (the keys of the request that the rule does not allow, which only a custom message shows). The size of the error messages no longer grows with the length of a field times the number of attributes that depend on it. A character is a Unicode code point and is never cut in half; the form is that of Laravel's `Str::limit($value, 255)`, except that every character counts one whatever its width and the characters kept are not trimmed. Laravel shows such a value whole, so this is a deliberate difference for a value longer than 255 characters (ADR-030, section 4; the rows of these rules on the parity page name it). The limit is on what `:value` of these six rules and `:unexpected` show, whatever its origin: `:value` is the input, so a rule value of more than 255 characters that the input matches is shown cut too. Everything else the developer writes in a rule (`:values`, `:min`, the `:value` of `missing_unless` and `present_unless`, field names) is shown whole, as before.
- `runDetachedAsync` without `stop` no longer swallows the error of a `Detached.value` nobody handles: its own bookkeeping listened to that future and so counted as its handler. The error is now an uncaught error of the caller's zone (its request's, job's or command's handler), as it already was with `stop`. The documentation states the contract: the caller must await `Detached.value` or attach a handler; only what the body starts and leaves uncaught goes to `DetachedTasks.onError`. `PostgresDriver` and `MySqlDriver` document that a further pool connection opened under load is opened in the zone of the query that needed it (Review #149).
- The database connection log lines name the driver after the connection: `Database connection [sqlite] (pgsql) opened.` (and `closed.`), so a connection named `sqlite` that `DB_URL` points at PostgreSQL reads as what it is. Log parsers matching the old text need the new form.
- The guide describes `makeVisible`, `makeHidden` and `append` (#512): a section "Serialization" on the ORM page, in English and Indonesian, and two rows in the parity table, with what differs from Eloquent (no `setVisible`, `setHidden`, `mergeVisible`, `mergeHidden`, `makeVisibleIf` or `makeHiddenIf`; no `append` on a `ModelCollection`). The parity table's list of what is missing names generated columns (`virtualAs`, `storedAs`). The MCP tool `docs_search` answers from the same pages, so it now finds `makeVisible`, `makeHidden` and `generated column`, where it returned nothing. `Model.append` is held by a test against Laravel 13.44.1: an appended accessor that is hidden, or left out of a `visible` list, is not written.
- The MCP tool `docs_search` no longer answers with nothing because of one word (#512). When no section of the guide has every word of the query, it returns the sections that have the most telling ones, each with the words it lacks in a new key `missing`; a word tells more the fewer sections have it, so a common word does not bring in unrelated sections. A query with no word in the guide still returns an empty list, and an answer in which a section has every word is the same sections in the same order as before, without `missing`.
- `docs_search` cuts a section longer than 4 000 characters where the query matches: when the word of the query that the section has least often first stands beyond the excerpt, the excerpt starts at that word's line, after a line `[...]`, instead of at the top of the section. A row far down a table of the parity page (`makeVisible`) was cut off before.
- The job that `dartisan make:job` writes (with or without `--model`) and the `SendWelcomeEmail` job of `apps/daravel_starter` write their backoff with Daravel's duration shorthand, `[10.seconds, 60.seconds]`, in place of `const [Duration(seconds: 10), Duration(seconds: 60)]`; the delays are the same. The code examples of the guide, the READMEs (the repository's and `daravel`'s, English and Indonesian) and the daravel.dev landing page use the shorthand too (`5.seconds`, `200.milliseconds`, `30.days`, …) wherever Dart does not need a constant; the "Time" section of the "Strings, helpers and collections" page says the shorthand is not `const` and to write `const Duration(...)` where a constant is needed. The job example of the `daravel` README declares `List<Duration> get backoff` and `handle(JobContext ctx)`, the types `Job` has.
- `prefer_sql_identifier` judges a query that starts at a model's static (`Region.where(sort)`, the passthrough `make:model` writes into the statics region) at the caller (#322); the passthrough itself stays unreported. A model is a class in `lib/app/models` that extends `Model`, directly or through a class of that folder (`ModelColumnIndex.modelClasses`); `dartisan lint` and `expectLintClean()` read them (`LintConfig.rulesIn`), and the editor plugin asks the resolved class (`ModelIndexCache.modelClassesIn`, `DaravelAnalysisRule.preferSqlIdentifier`). `PreferSqlIdentifier(modelClasses:)` takes them; `const PreferSqlIdentifier()` knows none and behaves as before.
- `dartisan model:sync` no longer compiles the application (#329). It reads the models from their sources and the tables through a database connection the environment configures (`.env`, `DB_*`), from a small program written to `.dart_tool/dartisan/model_sync.dart` that imports only the framework, the CLI and the database drivers, in the versions the project's `pubspec.lock` resolves. Generated code the application no longer accepts is now repaired by syncing again, where the old run stopped with the compiler's errors. `--check` and `--dry-run` work the same way. `--boot` reads through the application as before (it must compile), for a connection configured in code; when the application then does not compile, it says how to get out (`model:sync` without `--boot`, or `--reset-regions`) and names the generated lines at fault, if any.
- Typed ids are opted in per model and the opt-in stays in the source (#330): a model with a `<dartisan:ids>` region keeps its typed id when `model:sync` runs without `--typed-ids` (it used to write the untyped version back), and `--typed-ids` opts in only the models the run syncs. Deleting the region opts a model out: the next sync gives `find`/`findOrFail` back their `Object` parameter.
- `dartisan_cli` depends on `analyzer` directly (it already came through `daravel_lints` and `dart_style`).
- Route model binding by a custom column (`{post:number}`) reads the value from the URL as the column's type first, as PostgreSQL reads it: an integer column takes an integer within its range (spaces around it, a sign and leading zeros are fine, so `007` finds 7), a decimal column a plain decimal, and anything else is a `404` on every database. A PostgreSQL data exception from the lookup (a uuid, date or boolean of another shape) is a `404` too, inside a transaction through a savepoint. The column types come from `Schema.getColumns`, once per connection and table in each isolate (a schema builder's change reads them again): measured, the first such request costs about 0.5 ms more on SQLite, 10 ms on PostgreSQL and 24 ms on MySQL, later ones nothing. Binding by the primary key reads no schema and keeps its SQL; a uuid or string key the database refuses (PostgreSQL, `abc` for a uuid) is a `404` too, through the same savepoint inside a transaction. Guide: [Routing](docs/guide/routing.md#route-model-binding).
- `distinct` and `in_array` now decide as Laravel 13 does, checked against a golden of 1 203 cases run through Laravel 13.40 and a fuzz against a quadratic reference written from Laravel's code. `distinct` compares every value the attribute's pattern matches, by PHP 8's `==` unless `strict`: `[1, 1.0]`, `['1', '1.0']`, `[true, 1]`, `[null, '']` and `[0, '0.0']` now fail, where the text comparison passed them. `distinct:strict` and `distinct:ignore_case`, read since 1.27.8 as Laravel 12.x decides them, follow Laravel 13's `validateDistinct` as well: with `ignore_case` only an item that is a string is compared ignoring case, with every value as PHP writes it, and an item that is not a string (a number, a bool, null) is compared as without `ignore_case`, by `==`, or by `===` when `strict` is given too, so `[0, false]` and `[null, 0]` now fail and, with both parameters, `[1, 1.0]` now passes (1.27.8 compared every value as PHP writes it, and `ignore_case` won over `strict`). `in_array:others.*` is strict, as Laravel's: `1` against `[1.0]` now fails; its `*` matches any text, dots and line breaks included (`Str::is`).
- Where validation casts a float to text as PHP does, it now writes it as PHP's `(string)` does, with 14 significant digits (`0.1 + 0.2` is `0.3`, `-0.0` is `-0`, `1e14` is `1.0E+14`), from one function instead of three copies: `:value` in messages (for example `accepted_if`), `starts_with`, `ends_with`, `doesnt_start_with` and `doesnt_end_with` (`1e14` now starts with `1.0E`), the key a `unique` ignore skips (`1e14` skipped the row `100000000000000`; Laravel skips `1.0E+14`), and the values `exists` on a list counts once (`array_unique`).
- An int and a float now compare as PHP 8 compares them, as floats, in `distinct` and in the rules that compare another field's value (`required_if`, `exclude_if`, `prohibited_if` and the like): above 2^53, `9007199254740993` equals `9007199254740992.0`, where Dart's exact `==` told them apart.
- `same`, `confirmed` and `different` compare as PHP's `===`, as Laravel 13's `validateSame` (which `validateConfirmed` calls) and `validateDifferent` do: `5` is not `'5'` or `5.0`, and lists and maps must match element by element, maps in the same key order. Before, they compared the values as text. Two strings from a form compare as before (`'secret'` confirms `'secret'`, not `'Secret'`).
- `unique` and `exists` written as strings with the `column,value` where conditions Laravel reads after their arguments (`exists:users,id,active,1`) are refused when the rules are parsed: when a `Validator` is built with them, which for a route or a form request is the first request that validates (a 500, with the `ArgumentError` in the log), and when OpenAPI is generated; not at boot. Before, those conditions were silently ignored, so the rule checked less than it said: an `exists:users,id,active,1` accepted an inactive user. The `invalid_validation_rule` lint reports them too.
- The 422 messages of `required_with`, `required_with_all`, `required_without`, `required_without_all`, `before`, `after`, `before_or_equal` and `after_or_equal` name the other fields as Laravel does: a field written with `*` is named by the item's own field (`items.0.o`, not `items.*.o`), and `_` is a space. `required_with` and `required_without` join several fields with ` / ` (`a / b`), as Laravel's `getAttributeList`, instead of `, `. `date_equals` and `in_array` keep the `*`, since Laravel does not replace it for them.
- `request.all()` now lists the body's fields first, then the query parameters the body does not have, as Laravel's `input + query` does; it listed the query first. The values are the same; only the order changed, which shows where `all()` is returned as JSON or iterated, and in the order of `*` rules over the top level. `validated()` keeps the order of the rules, `only()` the order of the keys asked for and `except()` the order of the data, as in Laravel.
- `MethodOverrideMiddleware` parses a form body on a path with a `PUT`, `PATCH` or `DELETE` route under the loosest `bodyLimit` of the routes it may reach (that path's `POST` route and those), with or without a `Content-Length` or `BodyLimitsMiddleware`; 1.27.8 does so only for a form whose declared length is over the limit of a global `BodyLimitsMiddleware`. The kernel now checks the matched route's `bodyLimit` against whatever was read before routing, by any global middleware: a form within the global limit but over the route's was accepted when the handler read it parsed (`all()`, `validate`). `BodyLimitsMiddleware` on a route group also refuses a body already read over its limit (a chunked one declares no length).
- `model:sync` lays out the code it writes into the `<dartisan:accessors>`, `<dartisan:statics>` (when it fills an empty one) and `<dartisan:ids>` regions as `dart format` would for the project (the lower bound of its `environment: sdk:`, or the latest version `dart_style` knows when that is newer, and its `formatter: page_width`), so a synced model stays format-clean whatever the length of its model and column names. Code outside the regions is never touched; a region the formatter cannot parse is written as generated, with a warning. `dartisan_cli` depends on `dart_style` for this.
- `request:sync` (and `make:request`) lay out the `<dartisan:input>` region with the same formatter, for the project's language version and page width, instead of a hand layout fixed at 80 columns.
- `daravel_mysql` moves to `mysql_dart` ^4.0.1 (B4): TLS connections can verify the server certificate, connect, TLS and authentication are bounded by the connect timeout, and the pool no longer exceeds `maxConnections` or leaves waiters hanging. `DB_SSLMODE` reads as for PostgreSQL (libpq names) and MySQL's `--ssl-mode` names: `disable`/`DISABLED`; `require`/`REQUIRED`/`PREFERRED` encrypt without checking the certificate (as before); `verify-full`, `verify-ca`, `VERIFY_IDENTITY`, `VERIFY_CA` check the certificate and the host name. An unknown value is reported once at boot and read as `verify-full` when it starts with `verify` (a misspelt `verify-full` must not weaken the check), otherwise as `require`. An unreadable CA file fails with an error that names the connection, the path and the variables.
- `model:sync` now says when a relation of the `relations:` map cannot be read (a closure with a body, a relation built by a helper), where it left it out without a word: such a relation has no `rels` entry, getter or path.
- `registry_entry_missing` no longer reports a file that declares no class, such as the models barrel.
- The global `dartisan request:sync` no longer compiles the application: it runs in the project's own `dartisan_cli` (`dart run dartisan_cli:dartisan`, the version the project's `pubspec.lock` resolves), since it only reads and writes sources. It now works while the project does not compile, such as after a request is changed to `FormRequest<StoreNoteRequestInput>` before that type exists, where every command of `bin/dartisan.dart` failed to compile, the one that writes the type included. `model:sync` still runs in the application, since it reads the database through its connection; `--help` of both says so.
- `QueueManager.retryAllFailed` (`queue:retry all`, Horizon's retry-all) reads the failed jobs a page at a time instead of all at once (measured: 100 000 failed jobs on SQLite in 100 calls with RSS at most 3 MiB higher, 20 000 on PostgreSQL and MySQL at most 5 and 6 MiB), never goes past the last failed job there was when the run began (a job failing again at once is not retried again by the same run), and holds the lock `queue:retry-all` in the queue's signal store while it runs: a second run at the same time throws `RetryAllRunningException` instead of pushing the same jobs twice. A job whose payload cannot be read stays in `failed_jobs` and is reported as skipped, and the others are still retried (Laravel pushes it as `null`). It takes `limit`, `budget`, `after`, `upTo` and `queue`, and returns a `RetryAllResult`. Horizon's `POST /horizon/api/jobs/retry-all` pushes at most 1 000 jobs or 10 seconds' worth per request and nothing after its answer, which is `{"retried": n, "skipped": [...], "skipped_count": n, "remaining": n, "after": id, "up_to": id}`; a retry-all already running answers 409, and the dashboard calls again until none remain. `dartisan queue:retry all` goes on past a skipped job and ends with 1 when it left one.
- `daravel_session`: with the `file` driver, the 2 requests in 100 that win the session lottery no longer wait for the sweep, which held every request of the isolate meanwhile (it listed and stat'ed the whole directory synchronously: 50 000 files froze the isolate for about 30 s). The sweep now runs in the background, asynchronously, in rounds of at most `gcBatch` files or `gcBudget`, each resuming where the last stopped; the file driver compares modification times with `Clock.now()` in `read` and `gc`. The `database`, `cache` and `redis` drivers still sweep in the winning request, inside its transaction.
- An odd number of condition arguments (a column without a value, `exists:users,id,active`) is an `ArgumentError` when the rule is parsed; Laravel fails there too. The `invalid_validation_rule` lint reports it. Before this change, any condition argument was refused.
- The starter and `dartisan new --template=api` use the typed APIs (wave 9, W9.11): form requests with `Field`s and an input type written by `request:sync`, `postValidated` routes whose handlers take that input (`data.email`, not `data.string('email')`), `Rules` chains and `Rules.of(User.definition).unique(User.cols.email)` instead of rule strings, `User.cols.id` in queries, `Mw.throttle('login')` and `Mw.auth()` instead of middleware strings, and `Config.section<AppConfig>()`. Both turn on the opt-in lints `string_validation_rule` and `prefer_sql_identifier` (`daravel_lints: diagnostics:` in `analysis_options.yaml`) and lint clean.
- The starter's `PATCH /api/users/{id}` validates an `UpdateUserRequest` after the policy check (`validateRequest`), so a stranger still gets 403.
- `dartisan new` writes a template request's input region with `request:sync`'s own code, so the two cannot drift.
- `QueryBuilder.where`/`orWhere` take a typed condition (`ColumnPredicate`); the refusal of a `bool` now also shows `where(User.cols.email.eq(value))`.
- `where(column, operator, value)` checks the operator when it is called (`ArgumentError` "Unsupported SQL operator"), as the typed conditions do, instead of when the query is compiled; same error type and message, earlier. A typed condition given an extra operator or value (`where(User.cols.age.gte(18), 5)`) is an `ArgumentError` instead of the extra argument being ignored.
- `email`, `email:rfc` and `email:strict` use a port of egulias/EmailValidator 4's RFC parser (MIT), the one Laravel uses, instead of an HTML-style pattern. Checked against Laravel 13.40's own `Validator` with `email`, `email:rfc` and `email:strict` on the 155 text addresses of egulias' test data (egulias 4.0.4; Laravel 12.71 gives the same results), and on the is_email test set egulias ships plus addresses of 300 and 1 000 characters (175 more): no difference. Laravel accepts a 1 000-character local part with `email:rfc` (egulias only warns), so there is no length cap before the parser.
- The parser reads an address in time linear in its length: 100 000 characters take tens of milliseconds. Unlike PHP, appending to a Dart string copies it, so the recorded parts are buffers, and the lexer splits by hand what doctrine's regex split.
- `model:sync`: the dartdoc of `fillWith` and `updateWith` mentions `Patch(null)` only when the model has a nullable fillable column (a `Patch` parameter); the starter `User` and `dartisan new` follow.
- `make:request` writes a typed form request: `extends FormRequest<XInput>`, an example `Field`, rules keyed by it, and the `<dartisan:input>` region that `request:sync` keeps up to date. Untyped requests keep working.
- `QueryBuilder.latest`/`oldest`/`value`/`pluck` and `ModelQuery.latest`/`oldest`/`pluck` take `Object` columns (a `String` or a typed column); anything else is an `ArgumentError` naming the parameter.
- `where` (and `orWhere`) refuse a `bool` with an `ArgumentError`: `where(User.cols.email == value)` compares in Dart (always false) instead of building a condition; the message shows `where(User.cols.email, value)`.
- `model:sync` names accessors and `cols` fields with one rule: a column whose camelCase name is an `Object` member (`to_string`), not a Dart name (`1st_name`) or already taken by an earlier column gets no accessor (such a file did not compile before) and a `cols` field that is valid (`toStringColumn`, `c1stName`, `lftColumn`), with a warning naming it.
- A relation read before it is loaded (`Model.related`, and the generated getters) names the ways to load it: `loadPosts()`, `load(['posts'])` or `with_([User.rels.posts])`.
- `ModelQuery.whereHas`, `orWhereHas`, `has`, `whereDoesntHave`, `orWhereDoesntHave` and `doesntHave` take `Object` relations (a `String` or a typed relation); anything else is an `ArgumentError` naming the parameter.
- `QueryBuilder.increment`/`decrement`, `ModelQuery.increment`/`decrement`, the column of `ModelQuery.withSum`/`withAvg`/`withMin`/`withMax`, and `ModelCollection.loadMissing` take `Object` names, so a typed column (`User.cols.views`) or relation works there too; anything else is an `ArgumentError` naming the parameter (wave 9, second widening of Review #151 R2). `Model.increment`/`decrement`/`loadMissing` keep `String` (an application model may override them): write `User.cols.views.name` there.
- The code of the `daravel` README (pub.dev, English and Indonesian) compiles and is run by the test suite: its Dart code blocks are include blocks of `packages/daravel/test/docs/package_readme_examples_test.dart`, refreshed and checked by `tool/docs/generate.dart`, which now expands include blocks in the READMEs as well, and that test fails when a Dart code span of its Laravel ↔ Daravel table is not code it compiles and runs (the table had `paginate(15)`, which does not compile, and calls of futures without `await`). They use `postValidated` with a typed input, `Mw.*` middleware, `Rules` chains, `createWith`, a job with `jobName` and `toJson`, `Broadcast.subscribe` behind `Response.sse`, and a quick start that sets the exit code `Application.serveWith` returns. The table of the repository's README runs all its Dart cells now (the bootstrap and the job were not run), and the code tabs of daravel.dev show that table's rows, their Dart read from the same tested regions; their Laravel and Daravel panes stand side by side from 1600 pixels wide and one above the other below that, so no line is cut off on a desktop. The links at the top of the `daravel` README point at headings that exist. `docs/contributing/examples.md` describes how examples are written and which test each kind comes from.
- `dartisan make:request` writes its rule as a `Rules` chain (`name: Rules.required().string()`), and `dartisan new --template=api` and the starter write the password rule as one (`Rules.required().password(min: 8).confirmed()`): the same rules, with the same messages. In the api template and the starter, `GET /api/auth/me` reads the signed-in user with `?? abort(401)` instead of `!`; in both templates of `dartisan new` and the starter, `GET /api/ping` takes the time from `now()`, so `freezeTime()` applies to it. `make:factory`, `make:job` and the user factories of the api template and the starter leave out the type arguments inference supplies (`ModelFactory(`, `(f) => {`, `toJson() => const {}`).
- `dartisan new` writes an `analysis_options.yaml` that turns on the analyzer lints `prefer_final_locals` and `unawaited_futures` and the opt-in Daravel lint `string_column_name`; the starter turns on `string_column_name` as well.
- The starter's `GET /api/users/{id}` finds the user with `User.findOrFail`, so the 404 for a missing user carries Laravel's message, `No query results for model [App\Models\User] 2`, instead of `User [2] not found.`; a conformance test of the starter checks that body.
- A job failed by its timeout records `TimeoutExceededException: <name> has timed out.` in `failed_jobs.exception` instead of `TimeoutException after 0:00:…: Future not completed`. Code catching `TimeoutException` still catches it.
- Only the worker's own timer is a job's timeout: a `TimeoutException` the handler throws itself (an HTTP client's, say) is an ordinary failure, retried with backoff. Before, it counted as the job's timeout, so a `failOnTimeout` job failed at once and any other job stopped the worker for a restart.
- A timeout counts towards `maxExceptions`, as in Laravel's timeout handler; before, only other exceptions did.
- `daravel_horizon`: a job whose worker the master killed past its timeout now fails by that same rule. The master decides from the job's retry settings the worker reported at reservation (`Heartbeat.jobMaxTries`, `jobRetryUntil`, `jobMaxExceptions`, `jobFailsOnTimeout`; never the job's data) and marks the job in the queue's signal store (`HorizonSignals.markTimedOut`, at least `HorizonMaster.timedOutMarkTtl`); the worker that reserves it next fails it without running it, with `TimeoutExceededException`, its `failed()` hook and `JobFailed` running in that worker's application, never in the master. A job on its last try that times out therefore fails with `TimeoutExceededException` rather than `MaxAttemptsExceededException` on the pop after. `JobTimedOut` and `horizon:list` give each killed attempt's `fate` ("will fail on next reservation", "made available again", "left to retry_after"). Unlike Laravel, the failure is recorded at that next reservation, not at the moment of the timeout. Wired by `dartisan horizon` and `withHorizon()`; a `HorizonMaster` built in code without `signals` and `failsAfterTimeout` keeps the old behaviour.
- The default of `HASH_CONCURRENCY` (unset or `0`) is no longer one hashing isolate per processor in each HTTP isolate (#574). It is what the isolates the Dart VM runs at a time leave for each HTTP isolate once the HTTP isolates (`APP_ISOLATES`), the main isolate next to several of them, the embedded queue worker, scheduler and workers, and the `Concurrency` workers of each HTTP isolate are counted (`HashConfig.defaultConcurrency`): at most one per processor, as before, and at least 1. With the default VM flags (16 at a time) and four `Concurrency` workers that is 11 for one HTTP isolate on eleven processors or more, 2 for each of two HTTP isolates, and 1 for each of three or more; `DART_VM_OPTIONS=--new_gen_semi_max_size=<megabytes>` raises it with the number (27, 10 and 5 with `64`). The default changes only where one per processor made more isolates busy at once than the VM runs, which is where `serve` and `dartisan doctor` warn since #579: there a burst of logins could hold every isolate the VM runs, and the HTTP isolates and the main isolate stopped answering until one of the hashes ended, while cores were idle. Measured on a 48-core Linux host, a compiled server pinned to 16 of its cores, 64 connections of failed logins (a bcrypt check of cost 12 each) and 4 asking `/up` at the same time, two runs of 10 s each: with one HTTP isolate, `/up` answered with a p99 of 123 to 125 ms before and 0.5 ms now, at 80 logins a second before and 56 now; with two HTTP isolates, 126 ms before and 0.3 to 0.4 ms now, at 81 and 20 logins a second; with two HTTP isolates and `DART_VM_OPTIONS=--new_gen_semi_max_size=64` (10 each), 3.7 ms and 76 logins a second, in one run. A `HASH_CONCURRENCY` that is set is used as before.
- `serve --isolates`, `--embed-queue` and `--embed-scheduler` are now in the environment of the application of the main isolate and of every HTTP isolate (`APP_ISOLATES`, `SERVER_EMBED_QUEUE`, `SERVER_EMBED_SCHEDULER`), as they already were in each process of `APP_PROCESSES`, and so is the list of `--embed-worker` (until now only in the main isolate, and only when not empty), so that the default counts the isolates the server runs. An empty list, which `reverb:start` passes, now hides the `SERVER_EMBED_WORKERS` of the environment, so the hashing default of `reverb:start`'s isolates no longer counts embedded workers it does not run.
- The warning of `serve` and the note of `dartisan doctor` (#579) no longer advise a lower `HASH_CONCURRENCY` when it is already 1.
- `daravel_horizon`: `withHorizon()` builds the store at boot, so a `HORIZON_STORE` that cannot be built (such as `redis` without `daravel_redis`'s `withRedis()`) stops the boot with a configuration error instead of failing later.
- `daravel_horizon` dashboard (HZ-1): every request is authorized after its middleware, as Laravel Horizon's `Authenticate` middleware does. `APP_ENV=local` is open; otherwise `HorizonDashboard.auth(callback)` decides (Laravel's `Horizon::auth`), or without it the `viewHorizon` gate; anything else is a 403, for the page and every API route, mutations included. Middleware is no longer taken as protection, and `APP_ENV=testing` is no longer open. A callback or gate that throws denies the request and is logged. Without `middleware:`, `withHorizon()` uses the application's `web` group when it registers one (`withSession()`), else none; a `middleware:` entry the application does not register stops the boot with a `ConfigException` naming `withSession()` and `HorizonDashboard.auth`. `dartisan pub:add horizon` writes `.withHorizon(createApp: createApp)` and explains both ways in.
- `daravel_horizon`: a worker reports the job it runs the moment it reserved it (`onReserved`), not at `JobProcessing`: the same one message per job, sent before anything of the job can block the isolate. A worker blocked in a job's `fromJson` is now known to run that job: it is judged by the job's timeout (not killed for its lease) and its job reclaimed at once, instead of coming back after `QUEUE_RETRY_AFTER`. The report is cleared at `onFinished`, so a job that leaves with no lifecycle event (an unknown name, tries used up on its pop, released by middleware, a superseded debounce) leaves its worker idle. The job's limit counts from its reservation, as the driver's `retry_after` does. The heartbeat field `jobStartedAtMs` is now `jobReservedAtMs`; Horizon's dashboard does not show it.
- `daravel_horizon`: the `process` store keeps one record per job uuid: a job recorded again replaces its record (in whichever status), and an older record arriving late from another worker never replaces a newer one. Before, a second record of the same job was listed twice. The lists are replaced, the counts are not: the rates, the summary (`jobs_per_minute`, `jobs_past_hour`, `failed_past_week`) and the snapshots count every job that finished, once per uuid and status, so a job that failed and then completed is listed once (completed) and its failure is still counted. A record sent twice counts once.
- A method longer than 32 characters is held as its first 32 characters and `…` in the access line, in the error lines of the log and in the message of a `405` (`Request.methodText`).
- The advice for `APP_ISOLATES=1` on a machine with several cores (`isolateSizingAdvice`: the notice of `serve` in production and the note of `dartisan doctor`) no longer says "about the number of cores" without a bound: it names the 16 isolates the VM runs at a time, and `APP_PROCESSES` and `DART_VM_OPTIONS=--new_gen_semi_max_size` for more.
- `JwtCodec` derives the Ed25519 key pair of an `Ed25519JwtKey` (EdDSA) from its seed at the key's first signature and uses it again for the later ones, instead of deriving it for every token (#523, step 1): one of the three scalar multiplications of a signed token is gone, about a third of the signing time. The tokens are the same byte for byte, and verification is unchanged. The pair is used again only while the key's `seed` holds the bytes it was derived from: a seed list changed in place is derived again, and the seed is read when the signature is asked for, before anything is awaited. Signatures asked for while a derivation is under way, the first of a key or the one after any change of its seed, each derive for themselves. A copy of the seed and its pair are kept beside the key object for as long as that object lives: a seed list overwritten in place does not remove them until that key signs again or is collected. A seed that is not 32 bytes fails with the same `ArgumentError` for every signature, as before.
- The limits of `BodyLimitsMiddleware` replace the engine's `HTTP_MAX_JSON_BODY` and `HTTP_MAX_FORM_BODY`, also with a larger value, and stay, as since 1.27.8, at or below `HTTP_MAX_BODY` (`ServeOptions.maxBodyBytes`): the smaller of its limit and `HTTP_MAX_BODY` applies.
- A queued job's unique lock, `WithoutOverlapping` lock and debounce owner use Laravel's cache keys (ADR-041): `laravel_unique_job:<displayName>:<uniqueId>` (`UniqueLock::getKey`), `laravel-queue-overlap:[<displayName>:]<key>` (`WithoutOverlapping::getLockKey`) and `laravel_debounced_job:<displayName>:<debounceId>` (Laravel 13's `DebounceLock::getKey`), so a Laravel and a Daravel application sharing a cache (same `CACHE_PREFIX`) and naming a job alike (its Daravel `displayName` = its Laravel class) see each other's locks; before, the same unique job could be pending on both sides. Laravel's `xxh128(displayName())` branch, for a job class that defines `displayName()`, is not followed yet.
- `daravel_lints`: `// daravel-lint-ignore: <rule>` is also accepted on the line directly above the statement that holds the finding, so a comment above a call that `dart format` writes on several lines silences the finding on the argument's line; it was honoured only on the finding's own line and on the line above that one, which is inside the call. Above a statement the comment must be a `//` comment on a line of its own that begins with `daravel-lint-ignore:`: a comment at the end of the previous statement's last line does not silence the statement below it (that is where `dart format` moves a trailing comment when it splits a statement, so write the comment above the statement), nor does a block comment, a `///` comment, a string or a doc comment that holds the text, or code that is commented out. The statement is the nearest one: the statement in a closure's body rather than the call the closure is passed to (a closure with an expression body has no statement of its own, so the statement it stands in holds its findings), the `if` or `for` itself for a finding in its condition or iterable, and a cascade or a chain of calls as a whole. A block is not a statement here, so a comment above a method, an `if`, a `for`, a `try` or a `switch` does not silence the statements in the body. A finding in no statement (the initializer of a field or a top-level variable, a constructor's initializer list, an expression body, the arguments of an enum constant, a directive) takes the comment above its declaration: above the doc comment, above the first annotation or above the declaration itself, in whichever order the declaration has them. The two placements that worked before are unchanged, and they are looser than the new one: they read the whole line and take the marker anywhere on it (after other words, in a `///` or `/* */` comment), so a comment at the end of a statement's last line still silences a finding on the very next line, as before. `dartisan lint --fix` (`fixSource`) leaves a finding silenced above its statement alone, as it does one silenced on its own line (#511).
- `dartisan mcp:serve --allow-write`: `run_command` reads the command with dartisan's own parser before it decides, so global flags in front (`--no-color`, `--ansi`), `--` and aliases name the command that would really run, and a `command` starting with `-` is refused. It offers a fixed list (`mcpOfferedCommands`, every `make:*`, and `mcpOfferedOutsideProduction` outside production) and refuses any other command; `migrate --seed` is refused in production whatever the flags, and `test` is offered outside production only. Options that would take an offered command outside the project are refused (`route:diff --laravel`, `security:audit --target`). The paths an offered command reads or writes (`--output`, `--laravel-json`, the files given to `test`) are resolved, links included, and must stay inside the project (`mcpProjectPath`); a path that is a link, a path in a form Windows reads elsewhere (`C:name`, `\\server\share`, a `:` in a name, a device name, a name ending in a dot or a space) and, for `--output`, a file that exists (other than the command's default output) are refused. The command runs with the command line `run_command` read and checked, the paths resolved, not the client's text; `mcpArgumentUses` classifies every option of every offered command. `security:audit --output` is relative to the project directory, as `openapi:generate --output`. The dartisan process `run_command` starts (`mcpRunCommandVariable` set in its environment) checks again with the configuration it boots and refuses what `mcpProductionRefusal` names when that is production, so a `.env` changed after the server started is caught; `dartisan test` leaves the variable out of the `dart test` process. `mcp:serve --allow-command=<name>` (repeatable, with `--allow-write`) opens a further command, such as a project's own; it cannot open `mcpNeverOffered`, nor `mcpProductionOnlyInTerminal` in production. The tool's description lists what is offered. Guide: [dartisan](docs/guide/dartisan.md).
- `queue:flush --hours=<value>`: a value that is not a whole number of hours above 0 is a usage error (exit 64) and deletes nothing.
- `queue:clear` needs `--force` when `APP_ENV=production`, as artisan's (`ConfirmableTrait`); `queue:flush` has no such guard, as artisan's.
- `daravel_medialibrary` needs `image` 4.13.1 or later (was 4.8.0): 4.12.0 gives every decoder a `maxPixels` limit and stops looping EXIF and TIFF IFDs from hanging the decoder, 4.13.0 bounds memory when inflating crafted zlib data and applies `maxPixels` to WebP animation frames, and 4.13.1 fixes `maxPixels` overflowing for huge sizes.
- `daravel_mysql`: every connection sets its session time zone to `+00:00` when `DB_TIMEZONE` is not set (until now it followed the server), so a `TIMESTAMP` column holds the instant Daravel wrote whatever the time zone of the server. `DB_TIMEZONE` set to the zone the session had keeps that session (`SYSTEM` is the zone of the server's host), and an empty or blank `DB_TIMEZONE` is the default, not a zone named by an empty string. The warning when the pool opens is now for a session that an init command moved away from UTC.
- The welcome page of a new project (`dartisan new`) and of `apps/daravel_starter` has a highlighted glass banner under the hero, "Give your coding agent the Daravel docs": the public docs MCP server at `https://mcp.daravel.dev/mcp` (the latest guide, from the main branch, English and Indonesian, read-only, no account), its tools, the `claude mcp add --scope user --transport http daravel-docs https://mcp.daravel.dev/mcp` command in a code block that selects whole, and a link to https://mcp.daravel.dev. The link card that pointed to the same server now points to `dartisan mcp:serve`, the local counterpart that also knows the project (`daravel.dev/docs/1.x/dartisan.html#ai-coding-agents-mcp`). The page stays self-contained (inline CSS, no script, nothing from another host), and the banner moves in only under `prefers-reduced-motion: no-preference`. A project created before keeps its page; to take the new one, copy `apps/daravel_starter/lib/resources/views/welcome_page.dart` over `lib/resources/views/welcome_page.dart`.
- The headline of that welcome page reads "Batteries included, compiled to native Dart." in place of "The Laravel experience, compiled to native Dart."
- The READMEs of `daravel`, `dartisan_cli` and `daravel_mcp` (English and Indonesian) name the docs MCP server near the top, with the Claude Code command; the guide's "Getting started" and "MCP servers" pages carry it in a tip, and the daravel.dev landing page in a banner under the hero. The tagline of the `daravel` README and of the repository's README reads "A batteries-included web framework for Dart: your app compiles to a native bundle you copy to the server.", as do the headline and description of the daravel.dev landing page and the social preview image, in place of taglines that named Laravel; the landing page's title is "Daravel: a batteries-included web framework for Dart".
- The docs MCP server (`apps/docs_mcp`) says what it serves: its instructions, the `docs_search` description, the guide index and its home page name the latest guide, from the main branch, and no longer call it the guide of the Daravel version the server reports; that version is labelled as the server's own.
- `sum()` without rows (or with only `NULL` values) returns `0`, as Laravel's `sum` (`$result ?: 0`), instead of `null`; `avg()`, `min()` and `max()` still return `null` there. The return type stays `Future<num?>`. (1.27.2 fixed the cast error of `sum()` and `avg()` on PostgreSQL and MySQL and kept `null` there.)
- `dartisan daragic:export` is deprecated and no longer listed by `dartisan list` or the help: the `daragic` generator it was written for is retired, and a Laravel application is brought over with the MCP workflow instead (`dartisan mcp:install` and `dartisan mcp:serve`, `dartisan adopt`, `dartisan route:diff`, `withUpstream`). The command still runs, writes the same files, and prints one warning line to standard error; it is removed in 2.0.0. In the guide, "Migrating from Laravel" describes the MCP workflow in place of the application model.
- The welcome page of a new project (`dartisan new`, both templates) and of `apps/daravel_starter` has a new look, "Aurora", dark only (it no longer follows a light system setting): three slowly drifting, blurred blobs of violet, plum and terracotta behind glass cards, a floating pill navbar with the logo tile and links to the guide, the MCP docs server and the repository, a gradient headline, link cards that lift on hover, a "Next steps" code block (`dartisan serve --watch`, `make:model Post --all`, `migrate --seed`, `route:list`, `test`, `build`) and a footer with the Daravel and Dart versions, `APP_ENV` and the request id. It stays one self-contained file: inline CSS, no script, no web fonts, nothing fetched from another host. The blobs and the hover lift move only under `prefers-reduced-motion: no-preference`, and on screens of 640px and less the blobs neither blur nor move. `GET /` still answers JSON clients with the status document. A project created before keeps its page; to take the new one, copy `apps/daravel_starter/lib/resources/views/welcome_page.dart` over `lib/resources/views/welcome_page.dart`.
- Every after-commit callback runs even when one throws: each error is logged and the first is rethrown to the caller of `transaction()` once all have run. Before, as in Laravel, the first error stopped the rest, so a job pushed after commit could be lost because an earlier callback failed.
- Inside a transaction, a unique job's lock is taken at dispatch, as Laravel's `PendingDispatch::shouldDispatch` does, and given back when the transaction (or the savepoint that dispatched it) rolls back, before a retry of `transaction(attempts:)` runs the body again; only the push waits for the commit (`Queue::enqueueUsing`). Before, the lock was taken at commit, so two transactions dispatching the same id both appeared to succeed and the later one was dropped silently after its commit. A savepoint released and then rolled back with its parent gives its lock back too (Laravel keeps it until `uniqueFor`). A debounced job's owner still moves at the push, after the commit: moved at the dispatch, the job already queued would drop itself while the transaction is open and a rollback would lose both.
- A custom attribute name given both for a field of a wildcard rule and for its rule key is taken from the field's own key first, as Laravel does and as the `:other` of a rule already did; the rule key won before. A custom name that is empty or `'0'` counts as not given, as in Laravel, whose `getDisplayableAttribute` takes a name only when PHP reads it as true: the translation line, the name under the rule key or the field's own name is shown instead of nothing.
- WebSocket compression (permessage-deflate) is off unless a route asks for it: `router.ws(..., compress: true)` or `Response.webSocket(..., compress: true)`; the default of `compress` and `Response.webSocketCompression` is now false. A small compressed message can inflate to its route's `maxPayloadBytes`, and nothing limited what one connection inflated over many messages. The Pusher server stays uncompressed, as Laravel Reverb (it does not negotiate permessage-deflate).
- The warnings for a WebSocket violation and a slow client, and the error of a WebSocket handler, name the request's path besides its id.

**Upgrading can change what an application sees:**

- `Application.serveWith(embedWorkers:)` (`serve --embed-worker`) now also sets `SERVER_EMBED_WORKERS` for the boot of the application it starts from (`Application.overrideEnv`), so configuration checks at boot (such as `daravel_horizon` refusing to embed on SQLite) see the names given on the command line, not only those in the environment. When both are set, the flag wins, as it already did for the isolates it starts (H3).
- `dartisan` (C1): new public names `Console`, `Ansi`, `Spinner` and `sponsorUrl` in `package:dartisan_cli`; a project command file that declares one of them and imports the barrel gets an ambiguous-import error (`hide` them or rename yours). A project command named `list` now clashes with the built-in one. The flags `--no-color` and `--ansi` are taken by the runner, so a project command option of either name no longer reaches the command.
- `dartisan` (C2): new public names `SponsorCommand`, `DartisanUserConfig`, `ProcessStarter`, `aboutDaravel` and `aboutCommunity` in `package:dartisan_cli` (same remedy: `hide` or rename); a project command named `sponsor` now clashes with the built-in one. `dartisan about` prints two more tables after the one it printed before, which is unchanged.
- `daravel_teorion` (#196): a `QueryFilter` subclass that declares a member named `sortScope` now overrides the new getter; a `String?` getter of that name sends its sorts to that scope, and any other type no longer compiles (rename it).
- MySQL and MariaDB: a statement past `DB_QUERY_TIMEOUT` now fails with a `QueryException` whose `previous` is a `StatementTimeoutException` (server error 3024 or 1969, or the client backstop) instead of the `MySQLClientException` "Query timed out" of `mysql_dart`; on MySQL the server stops only `SELECT` statements (writes wait on `innodb_lock_wait_timeout`, and outside a transaction on the backstop). On MySQL (not MariaDB) a write inside a transaction is therefore bounded by nothing in `server` mode, where `client` mode stopped it with `KILL QUERY`: rely on `innodb_lock_wait_timeout`, or set `statement_timeout_mode: client`. New public names `StatementTimeoutException` and `StatementTimeoutMode` in `package:daravel_mysql`. `statement_timeout_mode: client` keeps the previous behaviour.
- New public names (H2): `EmbeddedControl` and `EmbeddedWorkerEntry` in `package:daravel`; an application declaring the same names and importing the barrel gets an ambiguous-import error (`hide` them or rename yours).
- New public name `SessionTerminatingDriver` in `package:daravel`: an application class of that name and the barrel import give an ambiguous-import error; `hide SessionTerminatingDriver` or rename yours. Every new pooled PostgreSQL, MySQL and MariaDB connection runs one more statement when it opens (`SELECT pg_backend_pid()`, `SELECT CONNECTION_ID()`), to know its server session; a query listener (`DB.listen`) does not see it.
- Broadcasts made inside a database transaction now wait for its commit and are dropped on rollback (`BROADCAST_AFTER_COMMIT`, true by default, as queued jobs already do): a client no longer hears of a change that was rolled back, and one made in a long transaction arrives at its end. `BROADCAST_AFTER_COMMIT=false`, or `Broadcast.send(..., afterCommit: false)`, sends at once as before (R1).
- New public name `Channels` in `package:daravel` (R1): an application class of that name and the barrel import give an ambiguous-import error; `import 'package:daravel/daravel.dart' hide Channels;` or rename yours.
- New public names (H1): `QueuedJobView`, `BrowsableQueueDriver` and `ReclaimableQueueDriver` in `package:daravel`, `JobModelField` in `package:dartisan_cli`. An application declaring a class of the same name and importing the barrel gets an ambiguous-import error; hide the framework's (`import 'package:daravel/daravel.dart' hide QueuedJobView;`) or rename yours. A custom `QueueDriver` needs no change: the new interfaces are opt-in.
- An application whose configured hashing driver cannot hash with its settings no longer boots: `BCRYPT_ROUNDS` must be 4 to 31; with `HASH_DRIVER=argon2id`, `ARGON_TIME` and `ARGON_THREADS` 1 or more and `ARGON_MEMORY` 8 times `ARGON_THREADS` or more; with `HASH_DRIVER=pbkdf2`, `PBKDF2_ITERATIONS` 1 or more. The check accepts any cost the driver can run, however slow (`BCRYPT_ROUNDS=31` boots). A pbkdf2 hash without an iteration (`i=0`) is not read: its account cannot log in until the password is set again.
- A check allocates the memory the stored hash names, and `HASH_CONCURRENCY` checks may run at once: an allocation the machine cannot give reaches the login as an error, so the bound times `HASH_CONCURRENCY` must fit in memory. A stored argon2id hash that names more than 256 MiB (`HashManager.maxArgonMemory`; more when `ARGON_MEMORY` is set higher) is not read: `Hash.check` answers `false` for it, and its account cannot log in until the hash is made again or `ARGON_MEMORY` is raised. At login the application logs a warning with the memory the hash names and the bound, at most one a minute in each isolate (`HashManager.onHashAboveMemoryBound`).
- With `HASH_VERIFY=true`, `ModelUserProvider.validateCredentials` answers `false` for a stored hash of a refused driver (`pbkdf2` under another `HASH_DRIVER`), as for a wrong password, and no longer throws `HashException`; `Hash.check` still throws it. The application logs a warning naming the two drivers and `HASH_VERIFY`, at most one a minute in each isolate (`HashManager.onRefusedHash`; a `HashManager` you construct yourself has no listener until you set one). To accept such hashes and have them rehashed at login, set `HASH_VERIFY=false`.
- A `passwordKey` is never a lookup column: a `ModelUserProvider` whose `passwordKey` names the column the account is looked up by (`email`, say) finds nobody. Only the exact `passwordKey` is left out besides the names containing `password`: a credential that differs from it in case (`PIN` for `pin`) is a lookup column like any other.
- A custom `UserProvider` is called as before, and a login it finds no account for runs a password check only when a string credential whose name contains `password` was sent, on the container's `HashManager`. One that hashes passwords itself can answer `validateCredentials` through `HashManager.checkLogin`; its failed logins then cost alike only when it uses the container's `HashManager`: with a manager of its own, a login that finds no account costs what the container's configuration costs.
- New public names in `package:daravel`: `HashManager.checkLogin`, `HashManager.isReadable`, `HashManager.maxArgonMemory`, `HashManager.onRefusedHash`, `HashManager.onHashAboveMemoryBound`, `HashConfig.costProblem`, `HashConfig.check`, for tests `HashManager.checks`, `HashManager.makes`, `HashManager.recordChecks` and `HashManager.lastCheck`, and the optional `provider` parameter of `equalizeLoginTiming` (members of existing declarations, so no top-level name is added and no import can clash).
- A guard is registered under its own `name`, and one guard to a name: an application that calls `register` with a name other than the guard's `name`, or registers a second guard under a name already taken, no longer boots (`ConfigException`). `auth.token`, `auth.jwt`, `auth.viaRequest` and `auth.session` give the guard the name they register it as, so only two registrations of one name, or a hand-written `register(key, guard)` whose `key` is not `guard.name`, are refused: give each guard a name of its own, and register it under that name.
- A request that passed `boolean:strict` with `1`, `0`, `1.0`, `0.0`, `'1'`, `'0'`, `'true'` or `'false'` now fails with 422; send JSON `true` or `false`, or drop `:strict` to keep the lenient rule. A form (`application/x-www-form-urlencoded`), multipart or query value is always a string, so `boolean:strict` rejects every value sent that way, as in Laravel; use plain `boolean` for form input. A client generated by `client:flutter` checks `boolean:strict` fields the same way once it is regenerated: its pre-check accepts only the Dart values `true` and `false`.
- New public name `BooleanRule.strict` (a field) and a `strict` parameter on `Rules.boolean`, `RuleBuilder.boolean` and `RuleChain.boolean` in `package:daravel` (members of existing classes, so no top-level name is added and no import can clash).
- Broadcasting (R2a): a channel name containing `:` is refused even with `REVERB_APP_VALIDATE_CHANNEL_NAMES=false` (`pusher:error` `4300` on subscribe, `422` from the HTTP API, an `ArgumentError` from `PusherServer.publish`), because `:` now separates another application's channels; Pusher never allowed it. New public names `BroadcastApp`, `BroadcastAppProvider`, `SingleAppProvider`, `ListAppProvider`, `BroadcastRateLimit`, `BroadcastEventSchema` and `ChannelDescription` in `package:daravel` (an application class of one of these names and the barrel import give an ambiguous-import error; `hide` it or rename yours). The connection quota and rate limiting of a connection now come from its application (`BroadcastApp`), which for the `REVERB_APP_*` application are the same `REVERB_APP_*` values.
- Broadcasting (R2b): `reverb_rejected_total` gains an `app` label (`{app="42",reason="rate_limit"}`), so a dashboard or alert matching the exact old series `{reason="..."}` needs `sum without (app)`. New public names `BroadcastFake`, `BroadcastRecord`, `PusherObserver`, `PusherObservers` and `ReverbStats` in `package:daravel` (same remedy: `hide` or rename). The application's `PusherServer` no longer sets `onRejected` (its metrics come through `observer`); a `PusherServer` built in code keeps `onRejected` as before.
- Regenerate clients made with `client:flutter` (`dartisan client:flutter`) so that their `runtime.dart` carries the new `dispositionFilename`.
- `coordinator:stats --url=<another host>` with `METRICS_TOKEN` configured now needs `--token`. `build --docker` no longer replaces an existing `.dockerignore` without `--force`.
- New public names `CoordinatorBatch`, `CoordinatorBatchReply`, `CoordinatorHello`, `CoordinatorErrorKind`, `BulkOverflow` and `BulkCoordinatorCalls` in `package:daravel` (an application class of one of these names and the barrel import give an ambiguous-import error; `hide` it or rename yours). Code that sends raw `CoordinatorRequest`s to a coordinator's port without a `RemoteCoordinatorChannel` is not told of its health unless it sends a `CoordinatorHello` first.
- Coordinator (K1): new public names `CoordinatorPriority`, `PrioritizedService`, `CoordinatorState`, `CoordinatorHealth`, `CoordinatorOverloaded` and `BroadcastShed` in `package:daravel` (an application class of one of these names and the barrel import give an ambiguous-import error; `hide` it or rename yours). A coordinator service of a package or an application that does not mix in `PrioritizedService` is `normal`: while the coordinator is saturated its calls wait (they are never refused); mark telemetry that may be lost as `bulk`, and locks or limits as `critical`. While saturated, `broadcast`, `metrics` and `workerReport` calls fail with `CoordinatorOverloaded` (counted in `coordinator_shed_total`) instead of queueing behind the critical ones.
- `daravel_mcp`: new package with the public names `McpServerDefinition`, `McpServerTool`, `McpServerResource`, `McpServerResourceTemplate`, `McpServerPrompt`, `McpToolAnnotations`, `McpContext`, `McpSession`, `McpExchange`, `McpToolResult`, `McpContent` (and its `McpTextContent`, `McpImageContent`, `McpAudioContent`, `McpEmbeddedResource`, `McpResourceLink`), `McpResourceContents`, `McpPromptMessage`, `McpPromptResult`, `McpAnnotations`, `McpRole`, `McpLogLevel`, `McpError`, `McpErrorCode`, `McpUriTemplate`, `McpConfig`, `McpServers`, `McpSessionStore`, `McpHttpEndpoint`, `McpStdioRunner`, `Mcp`, the extensions `McpRouter` (`router.mcp`) and `McpApplicationBuilder` (`withMcp`), and `mcpServerProtocolVersions`, `jsonRpcResult`, `jsonRpcError`, `jsonRpcNotification`, `jsonNestingOf` in `package:daravel_mcp/daravel_mcp.dart`; `McpAppCommand` and `mcpAppCommands` in `package:daravel_mcp/commands.dart`; `McpTestClient` and `McpTestResponse` in `package:daravel_mcp/testing.dart`. None collides with `dartisan_cli`'s `McpServer`, `McpTool` and `McpToolSource`, so a file may import both.
- `daravel`: `Response.withBody` is a new public method; a streamed body returned through `Application.handle` now keeps the request's scope until it is read, so scope `onDispose` callbacks of such requests run after the body ends instead of before it is read. Code that calls `Application.handle` itself must read such a body to its end or cancel it (the test client does): until then the scope stays open.
- Daravel now needs Dart 3.14 or later (Flutter 3.50 or later). On an older SDK `dart pub get` refuses the packages ("requires SDK version ^3.14.0"): upgrade the SDK first, and with it any pinned version (`.fvmrc`, a `dart:<version>` image tag in a `Dockerfile`, the `sdk:` of a CI job). The `environment: sdk` of an existing application may stay as it is.
- `dartisan` (C3): new public names `Nudges`, `nudgeLines`, `nudgeFor`, `nudgeCommands`, `ciVariables` and `DartisanConsole` in `package:dartisan_cli`; a project command file that declares one of them and imports the barrel gets an ambiguous-import error (`hide` them or rename yours). `security:audit` without `--output` no longer colours when stdout is a pipe on a terminal that supports ANSI escapes, and honours `--no-color` and `NO_COLOR`; with `--format=json`, `sarif` or `--output` nothing changes.
- Pulse (published since 1.16): a dashboard opened outside `APP_ENV=local` by middleware alone (`withPulse(middleware: ['throttle:60'])`, or `['auth']` without `can:viewPulse`) answers 403 until the `viewPulse` gate or `Pulse.auth` allows the request. The snippet earlier installers wrote, `withPulse(middleware: ['auth', 'can:viewPulse'])`, works as before: the application defines the gate, which now decides a second time. Without `middleware:` it was 403 outside local and stays so unless the gate or callback allows; `APP_ENV=local` stays open.
- Pulse, Reverb dashboard and log viewer: tests that opened a dashboard under `APP_ENV=testing` get 403; set the callback (`Pulse.auth((request) => true)`, reset to null in `tearDown`) or define the gate in the test.
- Log viewer: unlike opcodesio/log-viewer, an environment other than local (staging) without the gate or callback is closed, not open. The gate is `viewLogViewer` (the earlier guide's `view-logs` was an example name: rename it, or keep it and call `Gate.allows('view-logs')` from `LogViewer.auth`).
- New public names `DashboardGate` in `package:daravel`, `Pulse.auth`, `ReverbDashboard.auth`, `LogViewer.auth` and `HorizonDashboard.maxOffset`; an application class named `DashboardGate` and the barrel import give an ambiguous-import error (`hide` it or rename yours).
- A validation message that showed a value from the request longer than 255 characters now shows its first 255 characters and `...`. The rules are `required_if`, `accepted_if`, `declined_if`, `prohibited_if`, `missing_if` and `present_if`, whose `:value` is the input of the other field, and `array_keys`, whose `:unexpected` (in a custom message) lists the keys of the request. That holds whatever the origin of the value: an input that matches a rule value of more than 255 characters is shown cut as well. A value of 255 characters or fewer is shown exactly as before, and so are `empty`, `array`, a number and a boolean; everything else written in a rule (`:values`, `:min`, the `:value` of `missing_unless` and `present_unless`, field names) is shown whole; which attributes fail, and their keys in `errors`, do not change. The limit is not configurable: to show a longer value whole, write a custom message that does not use `:value`, or show the value in the application.
- A request can now validate differently where the other field equals a rule value by PHP's loose `==` and its text is not the same (`1.0`, `"1.0"`, `"01"` and `" 1"` equal `1`; `"1e1"` equals `10`). For `accepted_if`, `declined_if`, `prohibited_if`, `missing_if`, `present_if` the rule now applies, so a request that passed can fail; for `prohibited_unless`, `missing_unless` and `present_unless` it no longer applies, so a request that failed can pass. `exclude_if` now drops such a field from the validated data and `exclude_unless` now keeps it. With a `boolean` rule on the other field, the values `true` and `false` are compared by PHP's truth, as Laravel does: an empty string there now applies `accepted_if:field,false`, and a string such as `"on"` or `"yes"` applies `accepted_if:field,true` (that input also fails the field's own `boolean` rule). The string `"false"` keeps matching `false` and `"true"` matches `true`. To compare text only, write the condition in code (`Rules.when` or `Rules.custom`).
- `required_if`, `required_unless` and the ten rules above no longer take two different integers beyond 64 bits for equal (`"99999999999999999998"` and `"99999999999999999999"`), nor such an integer for one that fits.
- New public names `runDetached`, `runDetachedAsync`, `Detached`, `DetachedTasks` and `DetachedErrorHandler` in `package:daravel` (an application class of one of these names and the barrel import give an ambiguous-import error; `hide` it or rename yours). The database connection log text changed (above).
- Requests under `distinct:ignore_case` can validate differently (rules unchanged), as Laravel 13.44.1 decided it in the golden: a value next to the same value followed by one line feed now fails where it passed (the one without the line feed is reported). Two strings that differ only in case are decided as in 1.27.8. No public name is added.
- Under plain `distinct`, two different objects with the same text (`toString()`) are no longer duplicates (1.27.8 compared the text); the same instance listed twice, which data built in code can do, is reported as before, and `in_array` accepts an object that is, by instance, one of the others.
- `dartisan_cli`: `guidePages` is a new public name in `package:dartisan_cli/dartisan_cli.dart`; in a file that also imports another library's `guidePages`, the two imports clash where the name is used.
- A client of the MCP tool `docs_search` that reads an empty list as "the guide has nothing on any of these words" now gets sections for a query of which some words are found: read `missing` in a hit as the words that were not found. The text of a hit can start with the line `[...]`.
- New public function `buildBundleRoot` in `package:dartisan_cli` (an application function of that name and the barrel import give an ambiguous-import error; `hide` it or rename yours).
- Upgrading can change what `prefer_sql_identifier` reports: a project that enables it can get new findings on `Model.where(variable)` and the other column methods called on a model class (`Region.orderBy(sort)`). Write the column as a literal, a `cols` token or a `SqlIdentifier`, as for any other query.
- New public names in `package:daravel/daravel.dart`: `Response.downloadBytes` and `Response.streamDownload`.
- `model:sync` in a project without `bootstrap/database.dart` still runs: `sqlite` and `pgsql` are built in, and `daravel_mysql` is used when `pubspec.yaml` depends on it. A project with another driver, or with a connection made in code, adds `bootstrap/database.dart` (as `dartisan new` writes it) or runs `model:sync --boot`. `dartisan upgrade` does not write the file.
- `dart run bin/dartisan.dart model:sync` still compiles the application before it starts; run the global `dartisan model:sync`, or `dart run dartisan_cli:dartisan model:sync`, to sync a project that does not compile.
- New public names: `ApplicationBuilder.withDatabaseDrivers` in `package:daravel/daravel.dart`; `spawnModelSync`, `runModelSyncEntry`, `modelSyncEntrySource`, `modelSyncEntryPath`, `projectDrivers`, `resetModelRegions`, `resettableRegions`, `errorsInGeneratedRegions`, `bootFailureHints`, `registerDriverEntries` and `ModelSyncCommand.inEntryFlag` in `package:dartisan_cli`.
- New public names in `package:daravel/daravel.dart`: `ForeignKeyInfo`, `Schema.getForeignKeys`, `SchemaBuilder.getForeignKeys`, and on `SchemaGrammar` the members `compileForeignKeys`, `foreignKeyBindings`, `foreignKeyInfo` and `foreignKeyAction`. A `SchemaGrammar` written outside Daravel still compiles: `compileForeignKeys` throws `UnsupportedError` there until it implements it, and `getForeignKeys` then fails with that message.
- `model:sync` without `--typed-ids` no longer removes typed ids from models that have a `<dartisan:ids>` region; to go back to untyped ids, delete the region (and any `idType:`) and sync. A project that uses typed ids sees its foreign keys typed on the next sync: code that passes a plain `int` where a foreign key now takes an `AssessmentId` needs `AssessmentId(n)`, and code that passed a cast (`AssessmentId(session.assessmentId)`) still compiles.
- New public names in `package:dartisan_cli` (`foreignIdTypes`, `addModelImports`, `untypeStatics`, `hasTypedIds`, `TypedModel`): a project command file that declares one of them and imports the barrel gets an ambiguous-import error.
- Upgrading can change which model a URL binds: on MySQL, `{post:number}` with `abc` or `7abc` bound the row whose number is 0 or 7 (as Laravel does, MySQL coercing the text), and `7.0` the row 7; these are now a `404`. On PostgreSQL the same values were a `500` and are now a `404`. A column changed by raw SQL or by another process while the application runs is read with its old type until a restart. New public name `DataExceptionErrors` in `package:daravel` (an application class of that name and the barrel import give an ambiguous-import error; `hide` it or rename yours).
- Upgrading can change cache behaviour: `Cache.lock` on the `file` store now excludes other processes sharing the directory and costs milliseconds; `increment`/`decrement` on the `database` store throw a `StateError` for a value that is not a number instead of overwriting it; on MySQL, a data exception during route model binding now answers `404` as it does on PostgreSQL. New public names: `FileStore.isolateLocks`, and `MySqlDriver` implements `DataExceptionErrors`.
- Upgrading can change cache and scheduler behaviour: a database cache key longer than 255 characters now throws an `ArgumentError` from `acquireLock`, `add` and `increment` instead of answering `false` (or, on MySQL, being cut); an error other than an existing row is thrown instead of answering `false`; a cron expression with `?` in the minute, hour or month field, in both day fields, or with a step or list (`?/2`), is now refused with `CronFormatException`.
- Upgrading can change which rows the database queue takes and when a failed job is removed: a job name registered in the application is popped even when its data has a string `command` field; an unregistered Daravel-shaped job with such a field is skipped as foreign, as before; a stale worker's `delete`/`release` does nothing and logs a warning, and its failure of a job another worker runs is not recorded (the guard holds once every worker runs 1.28.0); a failed job is written to `failed_jobs` before it is removed; `tries: 0` ends at 255 attempts on the database queue; `reclaim` moves a job's `available_at` to now; a job whose payload does not decode stays in the queue until it is recorded. New public names: `OwnershipQueueDriver`, `CorruptPayloadException.remove`, `QueuedJob.attemptsExhausted`, `DatabaseQueue.isKnownJob`, `DatabaseQueue.logger`, and the `isKnownJob` parameter of `DatabaseQueue.isForeignPayload`.
- Upgrading can stop the boot: a PostgreSQL default connection whose `DB_SSLMODE` is not one of the six libpq modes (for example `required`) now fails with a `ConfigException` instead of connecting without TLS; `DB_SSLMODE=require` with `DB_SSLROOTCERT` (common in a `.env` from Laravel) now stops the boot: use `verify-full`, or remove `DB_SSLROOTCERT`. On MySQL, a row-lock wait now ends after `DB_QUERY_TIMEOUT` instead of 50 s. New public names: `PostgresDriver.securityContext`, `PostgresDriver.securityContextOf`, `PostgresDriver.sslModeFor`, `MySqlDriver.lockWaitStatement`.
- Upgrading can change the error a malformed `REDIS_URL` throws: a `ConfigException` (as other bad Redis settings already did) instead of a `FormatException` or `ArgumentError`; a malformed `UPSTREAM_URL` throws a `ConfigException` too. New public name: `redactUrlPassword`.
- Requests that `distinct` or `in_array` passed can now fail (rules unchanged): a repeated tag under `items.*.tags.*`, with `strict` and `ignore_case` too; `distinct` over values equal as PHP compares them, such as `[1, 1.0]`, `['1', '1.0']`, `[true, 1]` or `[null, '']`; `distinct:ignore_case` over items that are not strings and equal as PHP compares them, such as `[0, false]` or `[null, 0]`, which 1.27.8 compared as PHP writes them; `in_array` where the value equals one of the others only as a number (`1` against `1.0`). Where a list must accept equal numbers in different forms, validate with `distinct:strict`; where `in_array` must accept `1.0` for `1`, cast the input before validating.
- Where a list or map is among the values of `distinct:ignore_case`, Laravel 13 throws (PHP's array-to-string warning, a 500); Daravel validates the request. A list or map item under `items.*` that is not empty is not compared by `distinct` in 1.28.0, with `strict` and `ignore_case` too: 1.27.8 compared such items by their text, and with `strict` or `ignore_case` by their content, so two equal lists or maps were duplicates and now pass. With `distinct:strict,ignore_case`, an item that is not a string is compared by `===` (`[1, 1.0]` passes), where `ignore_case` won over `strict` in 1.27.8.
- New in `package:daravel/daravel.dart`: the parameters `strict` and `ignoreCase` of `RuleBuilder.distinct` and `RuleChain.distinct` (`Rules.distinct` has them, and `DistinctRule` its fields `strict` and `ignoreCase`, since 1.27.8). `DistinctRule.distinctKeyDepth`, a public name new in 1.27.8, is deprecated in 1.28.0, where `distinct` reads nothing below its pattern's last part: nothing reads the constant any more, it keeps its value (512), and code that names it compiles with a deprecation notice.
- Upgrading can change what an application accepts: without `BodyLimitsMiddleware`, a JSON or form body above 1 MiB, accepted up to `HTTP_MAX_BODY` (50 MiB) before, is now refused with `413` when the application reads it. Raise the limit with `HTTP_MAX_JSON_BODY` / `HTTP_MAX_FORM_BODY`, for one route with `.bodyLimit(bytes)`, or set `0` to read them up to `HTTP_MAX_BODY` as before (one large body then makes a worker parse and validate all of it). Applications that use `BodyLimitsMiddleware` keep its limits. New public name `BodyLimits` in `package:daravel` (an application class of that name and the barrel import give an ambiguous-import error; `hide` it or rename yours).
- `active_url` can fail URLs it passed: a host ending in a dot, a percent escape in the host (`ex%41mple.com`), or a port above 65535. It can pass URLs it failed: `example.com:80` with no scheme. An internationalized host (`https://bücher.de/`) fails as before, now without a lookup. `email:dns` is unchanged: it converts an internationalized domain to punycode, as Laravel's egulias validation does.
- Upgrading can change what `starts_with` and `ends_with` decide (rules unchanged): a number now passes when its PHP text has the affix (`123` with `starts_with:1`), and an empty parameter (`starts_with:,a`) no longer lets every string pass.
- A `same`, `confirmed` or `different` rule that relied on the text comparison changes meaning: `confirmed` now fails for a JSON `1234` confirmed by the string `'1234'`. Send both as the same type, or compare them yourself.
- A string `unique:` with more than four arguments, or `exists:` with more than two, is now an `ArgumentError` when a request first validates with it (a 500) or a test does, where it used to drop its conditions. `dartisan lint` (`invalid_validation_rule`) finds these strings before any request. Write the conditions with the object form: `Rules.exists('users', 'id').where(...)`.
- A client that matches the text of these 422 messages sees `a / b` where it saw `a, b`, and `items.0.o` where it saw `items.*.o`.
- New public names `Rules.differentFrom`, `Rules.excludeWithoutAny` and the `SameRule.differentFrom` constructor.
- `RequiredIfRule.expected` and `RequiredUnlessRule.expected` are now the first of the new `values`. The `parameters` map of `required_unless` holds every value joined with `, `.
- A rule that relied on the old text comparison changes meaning: `required_if:qty,5` now requires the field for `'05'` or `5.0`, and `required_if:role,admin` no longer requires it when `role` is absent.
- New public names `Rules.requiredIfIn`, `Rules.requiredUnlessIn` and the `RequiredIfRule.oneOf` / `RequiredUnlessRule.oneOf` constructors.
- Upgrading can change what a request reads: a JSON body nested 512 levels deep or deeper, which was read (or answered 500), is now no input at all, so its validation fails as Laravel's does (`required` gives 422). Set `HTTP_JSON_MAX_DEPTH` higher (at most 1 024, which `doctor` accepts) where deeper bodies are expected, or `0` for no limit.
- New public names in `package:daravel/daravel.dart`: `Request.jsonMaxDepth`, `Request.defaultJsonMaxDepth`, `Request.jsonMaxDepthFromEnv` and the `jsonMaxDepth` parameter of `HttpKernel`.
- Upgrading can change what a request reads: a JSON list body, which reached validation as no input (so `required` failed), now gives its elements as fields `'0'`, `'1'`, ....
- The keys of `request.all()` come in a different order (body first, then the query); the values are unchanged. A test comparing `all()` as an ordered JSON string may need its expected text reordered.
- New public names `LintConfig`, `lintConfig` and `registryRuleName` in `package:daravel_lints`. If an application declares one of these names, importing `package:daravel_lints` makes the reference ambiguous; `hide` the package's name or rename yours.
- `expectLintClean()` now applies the `diagnostics:` of `analysis_options.yaml`. A project whose file already has a `plugins: daravel_lints_plugin: diagnostics:` block now runs those settings in its architecture test too. Without such a block, nothing changes.
- Upgrading can refuse JWTs: a token without `exp`, or with an `exp`, `nbf` or `iat` that is not a finite NumericDate within `DateTime`'s range, no longer signs anyone in (401). Tokens Daravel issued always carry `exp`; tokens from elsewhere without one are refused unless `JWT_REQUIRED_CLAIMS` is set empty (which the boot warns about in production). Requiring claims the guard does not write (anything but `exp`, `iat`, `sub`, `jti`, `nbf`, `iss`, and `aud` with `JWT_AUDIENCE` or `prv` with `JWT_SUBJECT_CLASS`) refuses the guard's own tokens unless the application passes them to `issue(claims:)`. LiveKit: an empty or blank `LIVEKIT_API_KEY` or `LIVEKIT_API_SECRET` now throws when a token is signed or verified or a webhook received; a webhook without an id or `created_at` is refused while `maxAge` is set (pass `maxAge: null` to check the token only). New public names: `JwtCodec.requiredClaims`, `AuthConfig.jwtRequiredClaims`, `AuthConfig.jwtIssuedClaims`, `AuthConfig.check`, `LivekitToken.requireKey`, `LivekitWebhookReceiver.acceptance`.
- Upgrading can change logs and boot checks: console lines escape control characters, and JSON lines escape DEL, C1 and U+2028/U+2029; an empty `METRICS_TOKEN` stops the boot.
- Upgrading can change which forms are accepted: a form over a matched route's `bodyLimit` is now refused with `413` although its handler reads it parsed, and a form `POST` to a path with `PUT`, `PATCH` or `DELETE` routes is parsed within the largest `bodyLimit` of that path's routes, now also when it declares no `Content-Length` or when no global `BodyLimitsMiddleware` runs (1.27.8: only when its declared length is over that middleware's limit).
- The next `model:sync` rewrites the layout of the accessors region once in models with long names (lines that `dart format` would split are now written split); run it once and commit the result. Nothing changes in models that were already format-clean.
- `MySqlDriver(secure: true)` built directly now verifies the server certificate by default (`verifyServerCertificate: true`, as `mysql_dart` 4). Pass `verifyServerCertificate: false` for a server with the certificate MySQL or MariaDB generates on first start, or give its CA through `securityContext`/`sslCa`. `DB_SSLMODE=require` through `fromConfig` keeps its old behaviour (encrypted, not checked); prefer `verify-full` with `DB_SSLROOTCERT` in production.
- MySQL and MariaDB: a `MYSQL_ATTR_SSL_CA` or `DB_SSLROOTCERT` already in a shared `.env` now turns verified TLS on, even with `DB_SSLMODE` empty, and `DB_SSLMODE=require` with one of them verifies against that CA too (as PDO MySQL, libpq and the MySQL client do). Symptom: the connection fails at boot with a `HandshakeException` when the server certificate does not chain to that CA or does not name `DB_HOST` (for example a connection by IP address to a certificate issued for a host name). Fix: connect through a host name the certificate names, or point the variable at the right CA; to keep the old unverified TLS, set `DB_SSLMODE=require` and remove the CA variable.
- `config('database.connections.mysql.sslmode')` is `null` when `DB_SSLMODE` is unset (it was `'disable'`); the connection still has no TLS.
- Upgrading can break a migration or seeder that runs several statements in one `DB.statement` (SQLite, MySQL, MariaDB): run such a script with `DB.unprepared`. SQL holding a NUL character is refused on SQLite, MySQL and MariaDB. New public names: `DB.unprepared`, `DatabaseManager.unprepared`, `UnpreparedExecutor`, `SqlTextException`, `MultipleStatementsException`, `NoStatementException`, `NulInSqlException`, `MySqlDriver.unprepared`, `MySqlDriver.singleStatementCacheSize`, `MySqlDriver.singleStatementMaxLength`, `MySqlDriver.changesSplitting`, `SqliteDriver.unprepared`, `PostgresDriver.unprepared`.
- PostgreSQL with `DB_SSLMODE=verify-ca`: the connection was not encrypted before; it is now encrypted and verified, so it fails at boot when the server certificate does not chain to a trusted root or does not name `DB_HOST`. Set `DB_SSLMODE=require` for encryption without checks, or fix the certificate.
- `DB_SSLMODE=REQUIRE` (upper case) and `verify_full` were read as `disable`; they now mean what they say.
- Upgrading can change how the Redis queue treats a stale worker: a `delete` or `release` from a worker whose reservation another worker has taken over does nothing and logs a warning, where it used to act. The guard holds once every worker runs 1.28.0; an older worker sharing the queue still acts as before. When the warning appears, raise `retry_after` above the longest job.
- After upgrading, `model:sync` adds a `// <dartisan:relation-path>` region at the end of each model file with relations, so `model:sync --check` reports models as out of date until it runs once.
- New public names: `relationTokenMembers` in `package:daravel/daravel.dart`; `ModelsBarrel`, `ProjectPaths.modelsBarrel`, `relationPathPlan`, `hasRelationPath`, `replaceRelationPath` and `unreadRelations` in `package:dartisan_cli`.
- New public names in `package:dartisan_cli`: `GlobalDartisanRunner.runsFromSource`, `GlobalDartisanRunner.inProjectPackage`, and the `environment` and `directory` parameters of `GlobalDartisanRunner.execute`.
- `QueueManager.retryAllFailed()` returns a `RetryAllResult` instead of the list of failed jobs (`result.retried` holds their uuids), and Horizon's retry-all answers a count with `remaining` instead of the list of uuids: code calling either reads the new shape. New public names `FailedJobPages`, `RetryAllResult`, `SkippedFailedJob` and `RetryAllRunningException` in `package:daravel` (an application class of one of these names and the barrel import give an ambiguous-import error; `hide` it or rename yours).
- Upgrading can change when expired file sessions disappear: the `file` driver's sweep runs after the winning request instead of before it, and a large backlog goes over several sweeps rather than one. Upgrading can also change file-session expiry in tests: it follows `Clock.now()` (`travel()`, `freezeTime()`) instead of the wall clock; a clock moved back expires nothing. New public names in `package:daravel_session`: `SweepsInRounds`, `SessionGarbageCollector`, `SessionManager.garbageCollector`, `FileSessionHandler.gcBatch`, `gcBudget` and `gcPosition`.
- Upgrading can change `FileSessionHandler`: a `gcBatch` below 1 now throws an `ArgumentError`. The `database` driver keeps Laravel's boundary: a session is still read at exactly its lifetime (`<`) and swept at it (`<=`), as Laravel 13's `DatabaseSessionHandler` does.
- A string `unique:` or `exists:` with an odd number of condition arguments (a column without its value) is an `ArgumentError` when a request first validates with it or a test does. `dartisan lint` (`invalid_validation_rule`) finds these strings before any request.
- A string `unique:table,column,[field]` now skips the row whose key is the value of the input field `field`, as in Laravel. Before, it skipped a row whose key was the literal text `[field]`.
- New public names `UniqueRule.ignoreFrom`, `UniqueRule.skippedKey` and `ExistsRule.maxListValues`.
- An `exists` list of more than 10 000 distinct values now fails the rule; validate such lists in chunks yourself if you need them.
- New public names in `package:daravel_test/daravel_test.dart`: `bootTestApp`, `testEnv` and `TestAppFactory`. A project that declares any of these names itself and imports `daravel_test` without a prefix now gets an ambiguous name; rename its own or hide them (`import 'package:daravel_test/daravel_test.dart' hide testEnv;`).
- New package `daravel_lints_plugin` (exports `DaravelLintsPlugin` and `DaravelAnalysisRule`). Nothing changes for an application until it lists the plugin in `analysis_options.yaml`; `dartisan new` does not add that line.
- New public names `StringValidationRule` and `ruleChainSource` in `package:daravel_lints`. If an application declares either name, importing `package:daravel_lints` makes the reference ambiguous; `hide` the package's name or rename yours. The rule is opt-in, so an existing project is unaffected until it enables it.
- New public names `StringColumnName` and `ModelColumnIndex` in `package:daravel_lints`. If an application declares either name, importing `package:daravel_lints` makes the reference ambiguous; `hide` the package's name or rename yours. The rule is opt-in.
- `package:daravel` exports `ColumnPredicate` and the extensions `NullableColumnConditions`, `ComparableColumnConditions`, `TextColumnConditions`; `BasicWhere` has a new named parameter `escaped` (default false). An application type of one of these names now needs a prefix or `hide`.
- `email` (and `email:rfc`) now accepts, as Laravel does, addresses the old pattern refused: before, `user@localhost`, `"first last"@example.com`, `user@[127.0.0.1]` and `user(comment)@example.com` were refused; now they are accepted. `a..b@example.com` and `not-an-email` are still refused. For the stricter check use `email:strict` (no RFC warning: it refuses those four) or `email:filter` (PHP's `FILTER_VALIDATE_EMAIL`, which needs a dot in the domain).
- The pattern `client:flutter` writes into Flutter form validators for `email` is now a loose shape (`something@domain`), so the client never refuses an address the server accepts.
- `package:daravel` (and `package:daravel/http.dart`) exports `Mw` and `MiddlewareToken` (from `src/http/middleware_tokens.dart`).
- New public names in `package:daravel/daravel.dart`: `Ability`, `routeUrl`, `Application.bootForInspection`, `Application.inspecting`, `DatabaseManager.refuseConnections`, `AuthorizationGate.abilities`, `AuthorizationGate.hasPolicies` and `RateLimiter.names`.
- New public names in `package:dartisan_cli`: `NamesSyncCommand`, `DaravelCommand.withAppForInspection`, `routeParams`, `RouteParam`, `namesRegion` and `syncNamesSource`.
- `package:dartisan_cli` exports `RequestSyncCommand`, `RequestSource`, `RequestField`, `RequestSync`, `syncRequestSource` and `inputRegion` (from `src/request_sync.dart`).
- `package:daravel_test` exports `expectFormRequestTyped` (from `src/form_request.dart`).
- `package:daravel` exports the typedef `ValidatedHandler`. An application type of that name now needs a prefix or `hide`.
- `package:daravel` exports `CurrentPasswordVerifier`, `AbilityChecker`, `CurrentPasswordRule` and `CanRule` (from `src/validation/auth_rules.dart`).
- `package:daravel` exports eight new rule classes: `ArrayValuesRule`, `DoesntAffixRule`, `InArrayRule`, `ArrayKeysRule`, `HexColorRule`, `MacAddressRule`, `EncodingRule`, `Base64Rule`. An application class of the same name now needs a prefix or `hide`.
- `package:daravel` exports `DnsResolver` and `SystemDnsResolver`; `package:daravel_test` exports `FakeDnsResolver`.
- `email:dns`, `email:filter` and the other modes were accepted and ignored before (every `email` was the same check); they now apply. A rule `email:dns` now looks up the domain.
- `package:daravel` exports `ConditionalRule`, `ForEachRule`, `AnyOfRule`, `ExpandingRule` and the `ForEachItem` record type (from `src/validation/object_rules.dart`).
- `package:daravel` exports four new rule classes: `MissingRule`, `PresenceWithRule`, `AcceptanceConditionRule`, `RequiredArrayKeysRule`. An application class of the same name now needs a prefix or `hide`.
- `package:daravel` (and `package:daravel/validation.dart`) export `Field` and `ModelRules`. An application type of either name now needs a prefix or `hide`.
- `package:daravel` exports `ModelColumn`. An application type of that name now needs a prefix or `hide`.
- Run `dartisan model:sync` to add `cols` to existing models; until then they work as before.
- `package:daravel` exports `Patch`. An application type of that name now needs a prefix or `hide`.
- After `dartisan model:sync`, a model with fillable columns gets `createWith`, `makeWith`, `fillWith` and `updateWith`; a member of the model with one of those names now clashes: rename it.
- `package:daravel` exports `RelationToken` and `RelationColumns`. An application type of either name now needs a prefix or `hide`.
- After `dartisan model:sync`, a model gets a getter and a `load…()` per relation; a member of the model's own class with the same name (outside the generated region) now clashes and does not compile: rename one of them.
- `daravel_lints`: `LintConfig.rules` still leaves out `string_column_name` (it needs the project); code that runs the configured rules itself should call `LintConfig.rulesIn(root)`. New public names `projectRuleNames` and `ModelIndexCache` (in `daravel_lints_plugin`); a file that declares one of them and imports the barrel gets an ambiguous-import error.
- `daravel_lints`: new public names `LintFix`, `LintEdit`, `LintFixMerger`, `daravelName` and `leaveConstantContext`; a file that declares one of them and imports the barrel gets an ambiguous-import error (`hide` them or rename yours). A `LintRule` subclass written outside Daravel needs no change (`fixFor` returns null by default), unless it declares its own `fixFor` or `fixesIn` with another signature.
- `daravel_lints_plugin`: new public name `DaravelFix`, and a new dependency on `analyzer_plugin` (`>=0.14.19 <0.15.0`, already a dependency of `analysis_server_plugin`).
- New public names `fixSource` and `lintDirectories` in `package:daravel_lints`, and `planLintFixes`, `lintFixDiff`, `lineEdits`, `uncommittedFiles`, `analyzeErrors`, `countAnalyzeErrors`, `machineFields`, `libraryFiles`, `writeFileAtomically`, `removeStaleLintFixFiles` and `LintFileFix` in `package:dartisan_cli`: a file that declares one of them and imports the barrel gets an ambiguous-import error.
- A query written `where(column, '!=', null)` or `where(column, '<>', null)` returned rows where the column equals the text `!=` (or `<>`), in practice none; it now returns the rows where the column is not null. `where(column, '>', null)` (or another operator with null as third argument) now throws instead of comparing with the operator text.
- A model's generated `where` static (`static ModelQuery<User> where(Object column, [Object? op, Object? value]) => query().where(column, op, value)`) passes `null` on for a left-out argument. Through it, `User.where('a', 1)` and `User.where('a', null)` are unchanged, `User.where('a', '!=', null)` is now `IS NOT NULL`, and the two-argument `User.where('a', '<>')` (rare) is read as `IS NOT NULL` instead of `a = '<>'`; call `User.query().where(...)` for the exact two-argument meaning. `dartisan model:sync` now warns once per model whose `where` static still passes `null` on, and prints the lines to paste instead; `make:model`, `dartisan new` and the starter write the new form, whose optional arguments default to `QueryBuilder.absent`.
- New public name `TimeoutExceededException` in `package:daravel` (an application class of that name and the barrel import give an ambiguous-import error; `hide` it or rename yours). A `failed_jobs` query or alert matching the old `TimeoutException` text of a timed-out job needs the new one.
- A server that does not set `HASH_CONCURRENCY` no longer runs one hash per processor in each HTTP isolate but `HashConfig.defaultConcurrency` (with the default VM flags and four `Concurrency` workers: 11 for one HTTP isolate, 2 each for two, 1 each for three or more; never more than one per processor). That is fewer, on more than one processor, wherever one per processor did not fit in what the VM runs at a time (with the default flags and no embedded isolate: one HTTP isolate on twelve processors or more, two on four or more, three on three or more, four or more on two or more), where a burst of logins is now answered more slowly while the rest of the server keeps answering, and the same number everywhere else. To keep the old number, set it to the number of processors (`HASH_CONCURRENCY=<processors>`, the number `Platform.numberOfProcessors` gives), which brings back the warning of `serve` and the stalls it names; to hash more at once without them, raise the number with `DART_VM_OPTIONS=--new_gen_semi_max_size=<megabytes>` or run more processes (`APP_PROCESSES`). Every other command (a queue worker, `dartisan`) counts the `APP_ISOLATES` and `SERVER_EMBED_*` of its environment too.
- The environment of the application of the main isolate and of every HTTP isolate of `serve` holds `APP_ISOLATES`, `SERVER_EMBED_QUEUE`, `SERVER_EMBED_SCHEDULER` and `SERVER_EMBED_WORKERS` as the server runs them, also when `serve` flags set them: an application or package that reads them now sees the flags' values.
- New public members in `package:daravel`: `HashConfig.defaultConcurrency`, `HashConfig.effectiveConcurrencyFor`, `HashConfig.serverIsolates` and `HashConfig.embeddedIsolates` (with the `serverIsolates` and `embeddedIsolates` parameters of the `HashConfig` constructor); members of an existing declaration, so no top-level name is added.
- `daravel_horizon` (H4a): new public names `HorizonDashboard` and `HorizonSnapshotCommand` (`hide` or rename yours); `withHorizon()` now registers the dashboard API under `HORIZON_PATH` (`/horizon`), so an application route of the same path or name clashes with it. `HorizonService` keeps silenced jobs apart (`stats()` gains `silenced`).
- `daravel_horizon` (H4b): new public names `HorizonRoutes`, `horizonPage` and `horizonTabs`; `withHorizon()` also serves `HORIZON_PATH` and `HORIZON_PATH/{tab}` (an application route there clashes). `daravel_pulse`: `/pulse/api/stats` gains `horizon_path` (null without Horizon).
- `daravel_horizon`: new public names `CreateHorizonTables`, `DatabaseHorizonStore`, `HorizonStoreDrop` and `HorizonPruneCommand` in `package:daravel_horizon` (an application class of one of these names and the barrel import give an ambiguous-import error; `hide` it or rename yours).
- `daravel_horizon`: the dashboard is closed outside `APP_ENV=local` until the `viewHorizon` gate or `HorizonDashboard.auth` allows a request; middleware such as `['auth']` alone no longer opens it, and tests that relied on `APP_ENV=testing` need `HorizonDashboard.auth((request) => true)` (reset with `HorizonDashboard.auth(null)`) or the gate. New public name `HorizonDashboard.auth`.
- `HORIZON_HEARTBEAT_MS` below 50 now stops the boot (`config:check` error); 50 to 249 still only warns outside `APP_ENV=testing`. New public names: `HorizonConfig.leastHeartbeat`, `HorizonConfig.minimumLateness`, `HorizonConfig.lateness`, `HorizonConfig.maxSqliteLease`, and `SqliteDriver.appliedBusyTimeout`.
- `daravel_horizon`: new public name `horizonWorkerLines` in `package:daravel_horizon/commands.dart` (what `horizon:list` prints). `HorizonMaster.status()` gains `silentMs` on busy workers and a `timedOut` list; the `Heartbeat` message gains `jobTimeoutMs`, `jobName` and `attempt`.
- `daravel_redis` now depends on `daravel_horizon`. A `daravel_redis` release therefore needs `daravel_horizon` on pub.dev at the same version first; the publish job publishes `daravel_redis` after it.
- New public names: `RedisHorizonStore` in `package:daravel_redis`; `HorizonStoreDrivers` and `BufferedHorizonStore` in `package:daravel_horizon` (an application class of the same name and the barrel import give an ambiguous-import error; `hide` it or rename yours). `HorizonConfig` gains `storeMaxPerStatus` (`HORIZON_STORE_MAX_PER_STATUS`; below 1 is a config error).
- `daravel_horizon`: `Heartbeat.jobStartedAtMs` is renamed `jobReservedAtMs` (the reservation time), for code reading the master's messages directly.
- A queue driver of your own that implements `ReservingQueueDriver` keeps working; give its `QueuedJob`s a `reservedUntil` so Horizon kills exactly before it (without one, Horizon assumes whole seconds and may kill up to a second early).
- A queue driver of your own that reserves can implement `ExtendingQueueDriver` so Horizon follows its extensions; without it, its jobs are still killed by the end of their first reservation.
- `daravel_horizon`: new public names `HorizonStore`, `ProcessHorizonStore` and `horizonStoreOf` in `package:daravel_horizon` (an application class of one of these names and the barrel import give an ambiguous-import error; `hide` it or rename yours).
- A production server whose configuration lets more isolates be busy at once than the VM runs at a time logs a warning it did not log before, once at the start of each server process (with the defaults, among them that of `HASH_CONCURRENCY` under Changed: three HTTP isolates or more from four cores on, four or more on two or three cores, six or more on one). It names the count and what to change; a deployment that treats any warning in the log as a failure sees it until the count is within the number (a lower `HASH_CONCURRENCY`, fewer HTTP isolates in each process (`APP_ISOLATES`, with `APP_PROCESSES` for the same number in all), or `DART_VM_OPTIONS`).
- New public names in `package:daravel`: `isolateBudgetAdvice`, `isolateRunBudget`, `defaultIsolateRunBudget`, `vmOptions`. A library that gets one of these names from another package too, with both imported without a prefix, must hide one of the two to use the name.
- With `BodyLimitsMiddleware` as global middleware, the `413` for a declared `Content-Length` over the limit comes after the route lookup, as since 1.27.8. One case differs from 1.27.8: when `MethodOverrideMiddleware` itself refuses a form whose declared length is over the limit it reads the form under, the `413` goes through the exception handler, so `report` and `render` callbacks for `PayloadTooLargeHttpException` see it (1.27.8 answered that form directly, without those callbacks). The `413` goes through the exception handler too when a body without `Content-Length` turns out over the route's limit after routing; when a form was read under another route's larger `bodyLimit` and the matched route then refuses its declared length, the kernel answers directly and those callbacks do not run. On a route or a route group the middleware answers at once, as before.
- During the rolling deploy of this release, both key formats are taken (the previous `unique:<jobName>:<id>`, `overlap:[<jobName>:]<key>` and `debounced_job:<jobName>:<id>` first, then Laravel's) and released, so instances of the previous and of this release refuse each other's duplicate dispatches; a worker releases both from the payload. The old keys this release takes live at most `QueueLockKeys.legacyWindow` (1 hour): a job this release dispatched but a worker of the previous release finished leaves its old key behind, so that id can be refused for up to an hour after the deploy. While both releases dispatch the same debounce id in one burst, one extra or one dropped run of that burst is possible. The old keys stop being taken and written in the minor release after 1.28.0 (`QueueLockKeys.legacyKeys`). Code that read these cache keys itself must use `QueueLockKeys`. New public name `QueueLockKeys` in `package:daravel` (`hide` it or rename an application class of that name).
- `dartisan lint` can report fewer findings than before, and `dartisan lint --fix` can rewrite less, because a finding silenced this way is not fixed: a `// daravel-lint-ignore: <rule>` comment on a line of its own directly above a statement now silences every finding of that rule in that statement, where it silenced only a finding on the statement's first line. The statements of a block inside it stay reported: the body of an `if`, a `for`, a `try` or a `switch`, and the body of a closure written with braces. The same comment above a declaration silences what is in no statement of it: the initializer of a field or a top-level variable, the initializer list and the default values of a constructor, the expression body of a method, getter or function, the arguments of an enum constant. Above a method, getter, constructor or function with a block body the statements of the body stay reported, and above a class, mixin, extension or enum its members stay reported. No finding that was silenced is reported again. The editor plugin (`daravel_lints_plugin`) is unchanged: it reads the comment on the finding's own line only.
- `run_command` refuses commands outside its list that it used to run (the project's own commands, `db:backup`, `pub:add`, `build`, ...): open each with `mcp:serve --allow-write --allow-command=<name>` in `.mcp.json`. `McpServer(runner:)` is now needed for `run_command`; without it every command is refused (`mcp:serve` passes its runner). `mcpRefusedCommands` and `mcpProductionRefused` are deprecated (`mcpNeverOffered`, `mcpProductionOnlyInTerminal`). New public names `mcpOfferedCommands`, `mcpOfferedOutsideProduction`, `mcpNeverOffered`, `mcpProductionOnlyInTerminal`, `mcpRunCommandVariable`, `mcpProductionRefusal`, `DartisanRunner(environment:)`, `TestCommand.testEnvironment`, `McpArgumentUse`, `mcpArgumentUses`, `mcpArgumentUsesOf`, `mcpPositional` and `mcpProjectPath` in `package:dartisan_cli`. Through `run_command`, `--output` no longer writes over a file that exists (pick a new name, or run the command in a terminal), and positional arguments are handed on after `--`.
- A script running `queue:clear` in production needs `--force`; one passing `queue:flush --hours` a value such as `24h` or `0` now fails instead of deleting every failed job.
- Upgrading can leave images without conversions: an image whose header declares more than 40 million pixels counted as 8-bit RGBA (a 45 MP camera's full-size photo, a phone's 48 MP mode; an animation counts every frame, a TIFF every page, and a pixel that decodes to more than 4 bytes counts as its bytes over 4: a 16-bit RGBA PNG twice, a 32-bit RGBA TIFF four times, a 64-bit float RGBA TIFF 32 times) or more than 1 000 frames, a TIFF whose strip or tile buffer counts as more than that, a conversion that would make an image counted as more than that (a width of 100 for an image 1 pixel wide and 40 000 high: 100 x 4 000 000), an image whose ICC profile, EXIF and PNG text come to more than 16 MiB counted once for each frame, a TIFF whose directories and tag values come to more than 16 MiB (a rational value counted as 64 bytes, as in a WebP's EXIF) or share their values, an EXIF block whose directories share their values, metadata of more than 65 536 directory entries (a WebP's EXIF counted once for each frame), and image content other than JPEG, PNG, GIF, WebP, BMP and TIFF whatever the file is named. The original stays stored; a `nonQueued()` conversion makes `toMediaCollection` throw (`ImageTooLargeException` for a size the header declares, an image a conversion would make, or metadata past those limits, an `ImageConversionException` otherwise), a queued one fails its job. Raise `MEDIA_MAX_IMAGE_PIXELS` or `MEDIA_MAX_IMAGE_FRAMES` if such images are expected. An `ImageException` that `package:image` throws for a file is now thrown as an `ImageConversionException`. At most two conversions run at once in an isolate by default (`MEDIA_MAX_CONCURRENT_CONVERSIONS`), on the framework's `Concurrency` workers instead of an isolate of their own, so they share `Concurrency.maxWorkers` with the application's tasks and `Concurrency.maxQueue` applies to them. Callers of `convertImage` and `convertImageSync` get the same defaults (40 000 000 pixels, 1 000 frames, two conversions at once in an isolate) unless they pass `maxPixels`, `maxFrames` or `maxConcurrent`. A size below 1 in `width()`, `height()`, `fit()` or `crop()`, which made `package:image` keep the aspect ratio (an 8000 x 8000 image for `fit(Fit.stretch, 0, 8000)`), or threw its `RangeError` or `ImageException`, now fails the conversion with an `ImageConversionException`, and so does an `ImageException` while encoding. New public names: `ImageTooLargeException`, `activeImageConversions`, `MediaLibraryConfig.maxImagePixels`, `MediaLibraryConfig.maxImageFrames`, `MediaLibraryConfig.maxConcurrentConversions`, `MediaLibraryConfig.defaultMaxImagePixels`, `MediaLibraryConfig.defaultMaxImageFrames`, `MediaLibraryConfig.defaultMaxConcurrentConversions`.
- A placeholder of a validation message is found in the text of the template only, so a message can read differently from before, and from Laravel's, in two cases. An attribute name, a custom attribute name (`attributes`) or a value that itself holds the text of a placeholder is shown as it is, where that text used to be replaced: with `attributes: {'range': 'Range (min:max)'}` and `between:1,5` the message was `The Range (min5) field must be between 1 and 5.`, which Laravel still writes, and is now `The Range (min:max) field must be between 1 and 5.` (deliberate: ADR-030, section 5). And text that only reads as a placeholder once values are put in (a value next to text of the template, an empty value between two pieces of that text, or two values next to each other) is shown as written, as `::attribute` in a custom message for an attribute named `other`. A message is unchanged when no name or value put into it holds a colon and its template has no placeholder directly after a colon, or after a colon and text without a space (`::attribute`, `:val:attribute`; for placeholder names without a space, as all built-in ones are). No built-in template has one, so with the built-in messages only a name or a value that holds a colon can read differently. Rules, the templates and where they come from, and the order of the placeholders are as before. No public name is added.
- A response that used `makeVisible` on a model without a `visible` list now holds every attribute the model normally shows, plus the ones named; it held only the ones named. Code that relied on that to return a short list of fields must name what to leave out (`makeHidden`) or build the map itself. With `daravel_teorion`, a request's `visibles[]=name` likewise adds the attribute to what is shown instead of replacing it, as `laravel-teorion` does (it calls Eloquent's `makeVisible`).
- The next `dartisan model:sync` on a MySQL or MariaDB database rewrites the accessor and the `cols` entry of three kinds of columns. An `enum` or `set` column with a value that misled it: `int get kind` (or `double`, `Object?`, `List<int>`) becomes `String get kind`, with its setter, and the warning that asked for a cast on it is gone; a value of the enum had decided the type. A `year` column: `String` becomes `int`. A `bit` or spatial column: `String` (`int` for `point` and `multipoint`) becomes `List<int>`; for these two kinds the type did not match what the driver returns. An accessor whose type did not fit the value threw on every read, so working code changes only where it read an `Object?` accessor of such an enum (now a `String`: a cast such as `as String` on it is no longer needed) or went around the accessor; a `casts:` entry added for this can stay or go. Until the models are synced, `model:sync --check` reports them as out of date.
- A negative `HTTP_MULTIPART_*` value is an error at boot. `dartisan doctor` gives one more warning in production for each group of limits set to `0`.
- MySQL and MariaDB on a server whose time zone is not UTC, with `DB_TIMEZONE` not set: the `TIMESTAMP` values written so far are stored off by the server's offset, and from this release new ones hold the real instant, so the old rows read back shifted, and a Laravel application on the same database whose connection has no `'timezone'` key reads the new rows shifted. Before upgrading, either set `DB_TIMEZONE` to what `SELECT @@session.time_zone` answers on a connection that sets no time zone (often `SYSTEM`), which keeps everything as it was, or correct the rows as "Session time zone" in the database guide describes. With `DB_TIMEZONE` set, or on a server at UTC, nothing changes.
- A paginator's `per_page` is the page size that was used: 1 for a `perPage` below 1 and `Pagination.maxPerPage` for a larger one. A model's `paginate()`, `simplePaginate()` and `cursorPaginate()` use the model's own page size for a `perPage` of 0, as Laravel does. A `page` of 0 passed in code reads the request's `?page=` (Laravel's `$page ?: Paginator::resolveCurrentPage()`), and a negative one is page 1.
- A request's `?page=` is read by the rule Laravel 13's paginator applies to it, PHP's `FILTER_VALIDATE_INT`: a whole number in digits without a leading zero, with an optional sign, and with spaces, tabs and line ends around it dropped. `010`, `0x10` and other ways of writing a number are page 1; they were read as pages 10 and 16. Daravel reads the page and the cursor from the query string only; Laravel reads them from the request's input, which also holds the body, after the application's middleware.
- A `?cursor=` without `_pointsToNextItems` is no cursor (the first page), and its direction is that entry's truth as PHP reads it (`0`, `""`, `"0"`, `null` and an empty list or object point to the previous items), both as Laravel's `Cursor::fromEncoded` reads a cursor. Its base64 is read more strictly than PHP reads it: a character outside the alphabet makes the value no cursor.
- The conditions of a cursor page are grouped as Laravel groups them, `(a > ? OR (a = ? AND (b > ?)))`; they select the same rows. `cursorPaginate()` over an `orderBy` of a raw expression is a `StateError`, as it is over `orderByRaw`.
- `cursorPaginate()` needs each ordered column in the rows under its own name. A query that orders by a column it does not select, selects it under an alias, writes it in another case than the database returns it, or orders by a path into a JSON column is a `StateError` that names the column, on every page that holds rows, whether or not it would issue a cursor; a result without rows is a page. What the ordered columns hold is not looked at there: a page whose first or last row holds bytes, a list, a map, an object of the driver or a number that is not finite in an ordered column is read, and its cursors hold that value and can be passed on in code. Writing such a cursor (`Cursor.encode()`, and so the page's `toJson()`, its URLs and its response) is a `StateError` that names the column; before, a page whose cursor held bytes, a list or a map was written, with a cursor no later request could read.
- New public names in `package:daravel`: `Pagination.maxOffset` and `Pagination.maxPerPage` (constants of an existing class), the interface `RefusedValueErrors` (a top-level name: an application that declares the same name must hide one of them), `DatabaseManager.isRefusedValue`, `DatabaseManager.reportRefusedCursorValue`, `PostgresDriver.refusedValueCodes`, `PostgresDriver.isRefusedValue` and `PostgresDriver.errorCode`; in `package:daravel_mysql`, `MySqlDriver.isRefusedValue` and `MySqlDriver.errorCode`. A driver of another package that wants `cursorPaginate()` to read a refused cursor value as no cursor implements `RefusedValueErrors` (`isRefusedValue` and `errorCode`); without it such a failure is thrown.
- For a float that is an integer of 15 digits ending in 5 with an even 14th digit (JSON `100000000000005.0`; the JSON integer `100000000000005` is an int and was always written in full), the outcomes that read its text change to PHP's: `starts_with:1.00` now passes for it and `doesnt_end_with:00E+14` now fails; a message shows `1.0000000000000E+14` for it; `unique` with it as the ignored id skips the key `1.0000000000000E+14`; and `exists` on a list counts it apart from `100000000000000.0`. Under `distinct:ignore_case` the string `"1.0000000000000E+14"` beside it is a duplicate, as in 1.27.8.
- New public constant `phpSerializeMaxDepth` in `package:daravel` and `package:daravel/foundation.dart` (a library that gets another `phpSerializeMaxDepth` from a second import needs `hide` on one of them).
- A value whose lists, maps and objects nest deeper than 1024 levels is not written by `phpSerialize` or `Crypt.encrypt` (`ArgumentError`) and not read by `phpUnserialize` or `Crypt.decrypt` (`DecryptException`). The attributes of a session are one level themselves, so a value put into a session may nest 1023 levels: request input (511 levels of JSON by default) can sit inside 512 levels of the application's own. A stored session nested deeper starts empty; a session whose attributes nest deeper is not saved (`ArgumentError`, a 500 from the session middleware).
- `sum()` without rows is now `0`, not `null`: code that checked `sum(...) == null` for "no rows" should use `count()` or `exists()`.
- `DaragicExportCommand`, `buildDam`, `damLock`, `damSections`, `damUnsupported` and `damVersion` in `package:dartisan_cli` are deprecated, to be removed in 2.0.0. A script that calls `dartisan daragic:export` keeps working and now gets a warning on standard error; to migrate from Laravel, see "Migrating from Laravel" in the guide.
- `daravel_reverb_client` is a new package, so nothing changes for an application that does not add it. Its public names are `Echo`, `EchoAuth`, `EchoAuthException`, `EchoConnectionState`, `EchoConnector`, `EchoListener`, `EchoMemberListener`, `EchoChannel`, `EchoPrivateChannel`, `EchoEncryptedChannel` and `EchoPresenceChannel` (an application class of one of these names and this package's import give an ambiguous-import error; `hide` it or rename yours).
- `daravel_reverb` (R3b): new public names `ReverbDashboard`, `reverbPage`, `reverbTabs`, and `ReverbReport` now in `package:daravel_reverb/daravel_reverb.dart` (an application class of one of these names and the barrel import give an ambiguous-import error; `hide` it or rename yours). `withReverb(dashboard:)` is the dashboard's path (`/reverb`, `''` for none) and `middleware:` guards it, in place of R3's `dashboard:` middleware list and `dashboardPath:` (neither released). `daravel_pulse`: `/pulse/api/stats` gains `reverb_path` (null without the dashboard).
- Reverb hooks (R3): new public names `PusherFrameLog` and `WorkerRestarting` in `package:daravel` (an application class of one of these names and the barrel import give an ambiguous-import error; `hide` it or rename yours); new members `Application.serveBroadcastingOnly`, `servesBroadcastingOnly`, `restart`, `restartRequested` and `configChecks`, `ApplicationBuilder.withBroadcastApps` and `PusherObserver.frame` (an extension of yours declaring one of these names is shadowed by the member; a `PusherObserver` subclass with a `frame` of another signature no longer compiles). `dartisan doctor` also runs the queue's checks and those packages register, so it can list warnings it did not before.
- Supervisor (rolling restart): new public names `RollingRestart`, `WorkerRestartOutcome`, `WorkerRestartStatus`, `WorkersRestarted` and `SupervisorHook` in `package:daravel` (an application class of one of these names and the barrel import give an ambiguous-import error; `hide` it or rename yours). `daravel_reverb` with several isolates: `reverb:restart` no longer restarts every worker at about the same moment; the main isolate keeps one signal store connection while `reverb:start` serves.
- A request whose headers go past the new limits now gets `431` instead of reaching the application: one header above 16 KiB, more than 32 KiB of request line and headers, or more than 100 headers. A request that passes nginx's defaults (8 KiB per header line) passes here. An application behind a proxy that already limits headers, or one that needs larger cookies, raises the limits or sets them to `0`.
- A multipart part with more than 16 KiB of headers, or more than 100 header lines, is refused with `400`. The part count limit (`MultipartLimits.maxParts`, 1 000) is unchanged and still refuses with `400`, where PHP (`max_multipart_body_parts`, 1 020 by default) stops reading and keeps the parts read so far.
- `daravel_test`: new public name `runDartScript` in `package:daravel_test` (a test helper of that name and the barrel import give an ambiguous-import error; `hide` it or rename yours).
- Rate limit counters are stored under the SHA-1 of their key: the counters of every store (memory, coordinator, `CACHE_LIMITER=database`, `redis`) counted before the upgrade are not read again, so every limit starts over once at the upgrade, and the old entries of a cache table or Redis expire with their window. During a rolling deploy in which old and new versions share a `CACHE_LIMITER=database` or `redis` store, each version counts under its own key, so a client can get up to twice the limit until every machine runs the new version. A `RateLimitStore` is given the hash, never the key: code that reads `limiter.store` directly with a key must pass `RateLimiter.storeKey(key)`. `RateLimiter.storeKey` is a new public name in `package:daravel` (a static member of an existing class, so no import can clash).
- An application made from the starter or with `dartisan new` before this release keeps its `login` limiter as it was; to lowercase the email, write it as the starter does: `final email = (await request.string('email')).toLowerCase();`.
- Behind a trusted proxy, `url` (and with it the session's previous URL) can change: a port the proxy forwards in `X-Forwarded-Port` replaces the port of `Host`, and `host` no longer carries a port. Code that took the port out of `host` should read `port`.
- Inside a transaction, dispatching a unique job whose id is held by another pending dispatch is now refused at dispatch (it was dropped at commit before). New public name `JobPushFailedAfterCommit` in `package:daravel` (an application class of that name and the barrel import give an ambiguous-import error; `hide` it or rename yours).
- New public names `PublishedVersion` and `pubDevHasVersion` in `package:dartisan_cli`, and `UpgradeCommand(checkDeadline:)` (30 s) with `UpgradeCommand.checkBatch` (8 requests at once): a project command file that declares one of them and imports the barrel gets an ambiguous-import error (`hide` them or rename yours). `dartisan upgrade` now needs pub.dev to answer for each package; offline it changes nothing and says so.
- An application that already registers `validation.attributes` lines, for example copied from a Laravel `lang` directory, now sees those names in its validation messages (the `errors` and `message` of a 422 body) wherever no `attributes:` argument names the field; a test or a client that compares the message text with the field's raw name needs the new text. An application without such lines sees no change, except for the two cases of the next note.
- Two messages change without any translation line. `attributes: {'items.*.name': 'Item name', 'items.0.name': 'First item'}` now shows `First item` for item 0 (it showed `Item name`), and `attributes: {'x': ''}` now shows `x` (it showed an empty name: `The  field is required.`).
- WebSocket compression is off unless a route asks for it. Clients keep working without a change, since compression is negotiated, not required; they connect uncompressed. A route that sends large text messages to clients over slow links sends more bytes now: add `compress: true` to it if its clients are known.
- A WebSocket destroyed by the server for a client that reads too slowly (its PONGs over `maxBufferedBytes`), with no close frame either way, reports `socket.closeCode` 1006 (abnormal closure, RFC 6455 section 7.1.5) where it reported null.
- New public name `Xxh128` in `package:daravel` (an application class of that name and the barrel import give an ambiguous-import error; `hide` it or rename yours).

### Fixed

- On a Linux host, `dartisan build --with-cli` put only the launcher `bin/dartisan` into `build/server/bundle`, without `lib/libdartaotdartisan.so`, the compiled program that `dart build cli` puts beside it, so `bin/dartisan migrate` and every other command run from the bundle failed (`... is not an AOT snapshot, it cannot be run with 'dartaotruntime'`) and `--version` printed the Dart SDK's version. The build now also copies the files of dartisan's `lib/` that the server's bundle lacks; the files the server's bundle already has, such as the SQLite library, stay as they are. Builds on macOS and Windows were not affected: there `bin/dartisan` is the whole program. Rebuild a bundle made on Linux by an earlier `--with-cli` build.
- `Application.handle` (the in-process test client) disposed the request's scope as soon as the handler returned, before a streamed body (`Response.sse`, `Response.stream`) was read, so a stream that used `Gate`, `App.make` or `Request.current` after the handler returned failed in tests (`Scope "request" is already disposed`, a guest for `Gate`) while it worked over a socket. The scope now lives until the body is read, fails or its reader cancels, and the body is listened to in the request's zone, as the server engine does. A response whose call a stray asynchronous error already failed does not hold its scope; a source that refuses its listener gives the reader that error; what a source throws after its reader cancelled is reported as an uncaught error of the request's scope; and the in-process test client reads the guards (`assertAuthenticated`, `assertGuest`) once the scope of a streamed response has ended.
- `accepted_if`, `declined_if`, `prohibited_if`, `prohibited_unless`, `missing_if`, `missing_unless`, `present_if`, `present_unless`, `exclude_if` and `exclude_unless` compare the other field with the rule's values as Laravel 13 does, the way `required_if` and `required_unless` already did (`parseDependentRuleParameters`, then `in_array` with PHP's loose `==`, strict for a boolean or null input). They compared the input's text with each value, so `accepted_if:plan,1` did not apply when `plan` was `1.0`, `"1.0"`, `"01"`, `" 1"` or `"1 "`, `:plan,10` did not apply for `"1e1"`, `:plan,0` not for `0.0`, and `:plan,100000000000005` not for the float `100000000000005.0`; Laravel applies the rule in each of these. The comparison is held by a golden of 3 438 rows recorded from Laravel 13.44.1 on PHP 8.4.28 (`tool/validation/laravel_dependent_others.php` writes it; the test reads the file and needs no PHP): 3 317 rows give Laravel's errors and validated keys, and 121 are the inputs Daravel's `boolean` rule passes and Laravel's rejects (`"true"`, `"false"`, `1.0`, `0.0`), which are compared with Laravel's answer for the value Daravel reads them as.
- Two integers written as strings that do not both fit 64 bits are compared as PHP compares them, in these ten rules and in `required_if` and `required_unless`: an integer beyond 64 bits equals no integer that fits, and two such integers are equal only as the same text; for PHP a number with twenty or more integer digits is such an integer whatever follows the digits, so `"10000000000000000000.0"` is not `10000000000000000000`. They were compared as floats, so `required_if:id,99999999999999999998` applied for the input `"99999999999999999999"` (both are `1e20` as floats) and Laravel does not apply it. Against a float with fewer integer digits the float values still decide, as in PHP: `1e20` matches `"99999999999999999999"`.
- A long string in the other field is read as a number once for a validation run, not once for each rule value and each attribute that depends on it (4 000 attributes depending on a field of a million digits took 18 s without this, 0.1 s with it).
- Work that a request started lazily no longer lives on in that request's zone (Review #149): the broadcast relay a WebSocket connection starts (`REVERB_SCALING_ENABLED`, database or Redis), the isolate's broadcast receiver its first subscriber opens, the Pusher metrics flush, the rate limiter's lease reaper, database connections and `daravel_redis` connections opened inside a request, and `daravel_redis`'s tiered cache invalidation loop. Their logs no longer carry the first request's `request_id`, their queries no longer count towards that request (`DB.whenQueryingForLongerThan`), a job's cancellation token no longer reaches their transactions, and their errors are logged instead of reaching a handler that finished long ago.
- `distinct:ignore_case` takes two strings for the same text as 1.27.8 does, by Unicode simple case folding from the table generated from Unicode 15.0's `CaseFolding.txt` (`tool/validation/generate_case_folding.dart`), and is now held to Laravel in a golden of 2 247 rows, recorded with Laravel 13.44.1 on PHP 8.4.28 with its bundled PCRE2 10.44: 1 560 rows for every entry of that file, 32 named cases, 600 lists of two to six items, and 55 rows with values that are not strings, other line ends and longer strings. That release decides an item that is a string with `return empty(preg_grep('/^'.preg_quote($value, '/').'$/iu', $data));`, which for letters is Unicode simple case folding. A test holds the table to the file for every code point; pairs that only Unicode 15.1 or 16 folds are no duplicates, as with PCRE2 10.44, and a PHP built with a newer PCRE2 could answer differently. The folding with Dart's `toUpperCase` and `toLowerCase`, which differs from it at 421 code points, was on `main` only and is in no release.
- With `distinct:ignore_case`, a value is now also a duplicate when another one is the same text followed by one line feed, as in Laravel, whose expression ends in `$`, which in PCRE also matches before a last line feed: of `['a', "a\n"]` the first item fails and the second passes, also among more items (`['a', 'b', "A\n"]` fails on the first); Daravel passed all of them. Two line feeds, a carriage return, a space or another line end (NEL, U+2028, U+2029, a vertical tab, a form feed) after the text make no duplicate, in Laravel and here.
- Two known differences from Laravel remain under `distinct:ignore_case`, as before this change. A list or a map among the values: PHP casts it to the text `Array` with a warning (an exception, so a 500, in a Laravel application); Daravel never takes it for equal. A value longer than about 32 000 characters: PHP warns that the regular expression is too large and does not compile it (measured at 33 000 letters, not at 30 000), so a validator that goes on reports no duplicate; Daravel compares such a value like any other.
- Plain `distinct` no longer overflows the stack, a 500, on a value nested thousands of levels deep, wherever the rule runs on input that the JSON depth limit did not stop (a `Validator` on data built in code, or `HTTP_JSON_MAX_DEPTH` raised or off); 1.27.8 fixed this for `distinct:strict` and `distinct:ignore_case` only. With or without them, the rule now stops below the pattern's last part (`items.*` reads two levels), since nothing deeper can match, so the depth of the walk and the length of a key follow the pattern and not the input. `in_array`, whose `*` crosses dots, still walks the whole input.
- Plain `distinct` takes an object (an `UploadedFile`) for a duplicate only of itself, the same instance listed twice (in data built in code), as `distinct:strict` and `distinct:ignore_case` do since 1.27.8 and as PHP's `==` and `===` take one instance for equal to itself; 1.27.8 compared objects by their text under plain `distinct`, so two instances with the same text were duplicates. `in_array` finds the same instance likewise. Two instances are never equal (PHP's `==` compares the properties of two objects of one class; that is not imitated).
- `distinct` and `in_array` over many objects took time growing with the square of their number (20 000 objects under `distinct`: 6.8 s); objects are now counted by instance, in linear time. Dart records among the values (in data built in code) cost the same way; a record equals nothing, itself included, as before, and now costs constant time. The quadratic cost came with the comparison on `main` and is not in 1.27.8.
- `dartisan doctor` run inside a deployed `dartisan build --with-cli` bundle (#456) reported a *Project root* error, because a bundle has no `pubspec.yaml` on purpose, so a deploy gate on its exit status failed for a healthy release. A directory with a compiled server (`bin/server` or `bin/server.exe`, not empty) and without `bin/server.dart` is now reported as *Build bundle at …* and checked like the release it is: its `.env`, that its `storage/` is writable (a release whose `storage` is not a writable directory fails) and, in production, the note about a plain `.env`. The bundle is the working directory, also when that lies inside the tree of the project it was built from (`build/server/bundle`) or holds a `pubspec.yaml`; a project with a compiled server left in `bin/` stays a project. Skipped in a bundle, and named once in the output, are only the checks of the source tree: `package_config.json` (with `--fix-tooling`, which now says that it applies to a project only) and the pubspec's sqlite3 hook. When the bundle is found beside the executable while the working directory is another one, `doctor` warns that the application reads `.env`, `storage/` and `public/` from the working directory and must be started in the bundle directory; with `--production` that warning fails the gate.
- A WebSocket handshake that reached a server while it stopped (accepted just before it stopped accepting, as during a rolling restart of `serve` or `reverb:start`) got `426 Upgrade Required`, which tells a client asking for an upgrade that it must upgrade; Pusher clients took it as a failure. It is now upgraded and closed `goingAway` (1001) like the WebSockets already open, once its handler has greeted the client (or after `ServerEngine.drainGreeting`, 100 ms) and within its route's drain spread, so the client reconnects to another worker. Its 101 response no longer carries `Connection: close`. A plain request to a WebSocket route still gets 426.
- `Cache.lock` on the `file` store held only within one process: the store's locks went to the `process` store, so two processes sharing `CACHE_PATH` (a `dartisan` command and the server, two servers) both took the same lock, the queue's `queue:retry-all` lock in a `file` signal store included. It now takes the coordinator layer (between the process's isolates; the OS lock of a lock file is the process's on POSIX) and then the lock file (between processes), held only when both took it and released together (`flushLocks` frees both: each lock file now names its lock); a process killed while holding the lock keeps it until its time to live. It costs about 2.5 ms per acquire and release on Linux and 5.5 ms on Windows, where it cost microseconds while it did not hold across processes.
- Database cache store: `increment` and `decrement` of a value that is not a whole number (a string, `null`, `3.7`, `NaN`, a value Laravel serialized) replaced it with the increment; they now leave it alone and throw a `StateError`, where Laravel's `DatabaseStore` answers `false`. Only decimal digits or a whole number that fits in an int count. The `memory` and `file` stores still count such a value as 0, as Laravel's array and file stores do.
- Rate limiting on the `database` cache store: a counter the database cannot convert to a number (PostgreSQL `22P02`, MySQL `1292`: another value stored under the key) failed open on every request and reported each one; it now fails open as before and is reported once per key until the key counts again or is cleared. Other store errors, a key too long for the column among them, are reported every time, as before.
- A request body that goes over its limit while it is read (sent `chunked`, or longer than its `Content-Length`), whether `HTTP_MAX_BODY`, `BodyLimitsMiddleware` or a route's `bodyLimit`, is answered with the same `413` as a declared one, and the connection is closed after it. Before, the read cancelled the body and the connection closed with no response, so the client could not tell why (since 1.0.0). The rest of such a body is thrown away up to 256 KiB before the answer (`Request.refusedBodyDiscardBytes`), then paused, and read off for at most a second after it; a client that keeps sending is cut off then (`Request.bodyRefusedWhileReading`).
- Database cache store: `acquireLock` and `add` read any failed insert as "already there". Inside a transaction on PostgreSQL the failed insert aborted the caller's transaction (`Queue.push` of a `ShouldBeUnique` job with `afterCommit` then failed on the next statement), and an error that had nothing to do with an existing row, such as a key longer than the 255-character column, became `false`: a `ShouldBeUnique` job was dropped without an error, `WithoutOverlapping` failed its job three times without running it, and a scheduled task with `withoutOverlapping()` was skipped for ever (PostgreSQL and MySQL). Only a unique violation now means "taken", the insert runs in a savepoint inside a transaction, and a key longer than 255 characters throws an `ArgumentError`, also in `increment`, where MySQL's `INSERT IGNORE` cut it to 255 characters and stored the value under another key.
- Database cache store: reading an expired entry deleted the key without checking it was still expired, so a value another writer had just stored under it was deleted too.
- Scheduler: a cron expression with `?` in one day field (`0 0 ? * 1`, `0 0 15 * ?`) matched either day field, so `0 0 ? * 1` ran every day and `0 0 15 * ?` on the 15th and 16th. `?` now leaves its field unrestricted, as `*` does, and is refused outside the day-of-month and day-of-week fields or in both, as Laravel's `dragonmantank/cron-expression` 3.x does.
- Database queue: a worker whose reservation ran out while its job ran (a handler that blocked its isolate past `retry_after`) no longer deletes or releases the job another worker has taken since. Its `delete` removed that worker's job, and its `release` let a third worker run it at the same time. `delete` now acts only while the row's `attempts` (raised by every reservation) are still the job's, and `release` only while the row is also still reserved, as `extend` already did; otherwise they do nothing and warn once per job ("ran past retry_after"). Stricter than Laravel, whose `deleteReserved` checks only that the row exists.
- A worker that lost its job that way and then failed it no longer records it in `failed_jobs`, runs its `failed()` hook, announces `JobFailed` or releases its unique lock while another worker still runs it (database and Redis queues): in the failed-job transaction the removal decides and rolls the record back, otherwise the queue is asked first. The worker that runs it fails it once. A record refused because `failed_jobs` holds the job's uuid already is treated the same way only when the queue says the job is no longer this worker's (another worker failed it: two reservations at 255 attempts, or a failure between asking and recording); otherwise (a retry whose old row is still there, a restored row, the `sync` connection) the error is thrown as before.
- Database queue: a registered Daravel job whose data holds a string `command` field was taken for a Laravel job and never popped. A job name registered in the application is now always Daravel's.
- Database queue: more than 1,000 foreign rows (jobs a Laravel app pushed onto the same queue) ahead of a Daravel job hid it: with 10,000 the job was not reached in 1,050 pops on SQLite, PostgreSQL and MySQL. `pop` now reads past foreign rows with a cursor per queue, in growing batches, and finds rows below it that become available later (a delayed job falling due, a release, a reclaim, a stale reservation) with a narrow query read a page at a time; with 100,000 foreign rows the job is reached in 19 pops. The cursor needs integer ids, as in Laravel's `jobs` table; with other ids `pop` reads from the start as before, without an id filter. `reclaim` now sets `available_at` to the moment the job is available again, as a release without delay does, so `daravel_horizon` counts the wait of a job it took back from a crashed worker from the take-back. The narrow query allows 5 s between the workers' clocks.
- A job that fails for good is written to `failed_jobs` before it is removed from its queue, in one transaction when the database queue and `failed_jobs` are on the same connection. Before, a write that failed lost the job without a record. Laravel removes it first. A job whose payload does not decode (database and Redis queues) is recorded first too, and stays in the queue when the record fails.
- Database queue: a job at 255 attempts (`TINYINT UNSIGNED` in Laravel's `jobs` table) failed every `pop` on MySQL with an out-of-range error and held every job behind it. It is now failed with `MaxAttemptsExceededException` without running, also with `tries: 0`. A row that cannot be reserved (an error on its claim) no longer holds the queue: it is passed over and logged once, and a second such error in one `pop` is thrown.
- MySQL: inside a transaction, a write waiting for a row lock ignored `DB_QUERY_TIMEOUT` and waited for the server's `innodb_lock_wait_timeout` (50 s by default), since `max_execution_time` bounds only `SELECT` and the client backstop is off in a transaction. Each connection now sets `innodb_lock_wait_timeout` to `DB_QUERY_TIMEOUT` (whole seconds, at least 1); the wait ends with error 1205, which `transaction(attempts:)` retries after rolling the whole attempt back. An `initCommands` entry that sets the variable wins.
- With two or more wildcards (`items.*.tags.*`), `distinct` now compares values across different parents too, as Laravel's `getDistinctValues` does (1.27.x compared within one parent).
- A numeric string beyond the 64-bit integer range (30 digits, say) compared by `required_if` and the other rules that compare another field's value gave a 500 (`FormatException`); it is now read as a float, as PHP reads it. The fault came with a change on `main` and reached no release.
- `in_array` with two or more `*` matched a key in time growing with the square of the key's length (the cube with three `*`), on keys the client writes; keys are now matched in one pass. `in_array` is new in 1.28.0, so the fault reached no release.
- A queued job whose payload does not decode is recorded in `failed_jobs` whatever the payload is: not JSON, empty, JSON that is not an object, or an object without a text `uuid` (a new uuid is given then). Before, a payload that was not JSON or was empty made the failed job provider (`DatabaseFailedJobProvider`, `MemoryFailedJobProvider`) throw after the Redis queue had already removed the job, so it was gone without a trace. The database queue was not affected: it leaves a payload that is not a Daravel job to the Laravel workers that may share the table.
- `active_url` read the host through Dart's `Uri`, which percent-encodes and normalizes it, so it asked DNS for names Laravel never asks for: `b%c3%bccher.de` for `https://bücher.de/`, and `example.com` for `https://example.com./`, `https://ex%41mple.com/` or `http://example.com:65536/`, which then passed where Laravel fails. It now takes the host PHP's `parse_url` gives (checked against Laravel 13.40 on 91 URLs) and asks for it as Laravel does. A host DNS cannot answer as written (non-ASCII, a percent escape, a space, an empty label such as the one `example.com.` gives) fails without a lookup, as it never has an address in Laravel either. Hosts that `parse_url` reads and `Uri` did not are now looked up: `example.com:80` and `localhost:8080` without a scheme, and `1http://example.com`.
- `starts_with` and `ends_with` failed every number, where Laravel 13 casts a number to text as PHP does: `123` starts with `1`, `1.0` ends with `1`, `-5` starts with `-`. An empty parameter (`starts_with:,a`, or one left by a trailing comma) matched every string, so any string passed; `Str::startsWith` skips it, as `doesnt_start_with` and `doesnt_end_with` already did. The four rules now share one reading, checked against a golden of 1 344 cases from Laravel 13.40.
- Supervisor mode: a worker's metrics publish that the coordinator did not take (a timeout on a busy machine, a full bulk buffer, a refusal) is sent again on the next tick. Before, the worker counted it as published before the answer came, so an idle worker stayed out of the merged `/metrics` until its next heartbeat (15 ticks by default).
- `different:a,b` read only its first field. It now fails when the value is identical to any of the fields that is present; an absent field is skipped.
- `exclude_without:a,b` read only its first field. It now leaves the field out when any of them is absent or empty, as Laravel's `anyFailingRequired`.
- `in_array` walked the whole input for each item: 8 000 numbers against 8 000 took 52 s. It now gathers the other values once per validation run and decides exactly as before. This came in after 1.27.1 and was never released. (The same fix for `distinct` was released in 1.27.2.)
- `email:dns` (and any host read through `toAsciiHost`) refuses a domain that cannot fit before encoding it as punycode, which takes time quadratic in the distinct code points of a label: a label of 16 000 distinct characters took 4 s, and 100 000 minutes. A non-ASCII label of more than 59 code points, or a name of more than 253, cannot be a DNS name, as punycode keeps every code point; the result is the same as before for every name. This came in after 1.27.1 and was never released.
- `required_if` and `required_unless` read only their first value: `required_if:role,admin,owner` did not require the field when `role` was `owner`. They now read every value and compare as Laravel 13's `parseDependentRuleParameters` does.
- In that comparison, `'true'`/`'false'` are booleans for a boolean input or a field with a `boolean` rule (`'1'` then matches `true`), and `'null'` (any case) is null for a null input.
- The comparison is strict for a bool or null input and PHP's loose `==` otherwise: `'05'` and `5.0` match `5`, `'1e1'` matches `10`, and `'0x1A'` matches nothing.
- `required_if` no longer requires the field when the other field is missing, as Laravel's `Arr::has` check.
- The messages follow Laravel: `required_if`'s `:value` is the other field's input (the value that matched, not the rule's first value), and `required_unless`'s `:values` lists every value.
- `dartisan model:sync` decides which columns get `createWith`/`fillWith` parameters by the rule of `ModelDefinition.isFillable` (as in 1.27.5), so it no longer writes a parameter that `fill` discards (a column starting with `_`, or one guarded in another letter case).
- Horizon: a negative `starting_at` on the dashboard's job lists (`/horizon/api/jobs/completed?starting_at=-10`) lists from the start. Before, the `process` store (the default) answered an empty list; the `database` store already read it as 0.
- Horizon: `horizon:status`, `horizon:list`, `horizon:supervisors` and `horizon:terminate --wait` report Horizon inactive when the status they read from the signal store is not a state Horizon wrote (not JSON, or fields of other types), instead of failing with a `FormatException` or a type error (`HorizonSignals.status`).
- Horizon's `database` store: a job name, queue, tag or uuid longer than its 255-character column is cut to fit (`DatabaseHorizonStore.fit`, the last character replaced by `…`); the job's record keeps the whole value, and looking a job up by it (`job`, `tagged`, `monitor`, `unmonitor`, `rates`) still finds it. Before, PostgreSQL and MySQL (strict mode, when the job's row was updated) refused such a value and the whole batch, up to 100 other jobs' records, was dropped. A batch the database refuses is now written again one record at a time, so a record it still refuses costs only itself; after three refused in a row the rest of that batch is dropped as before (the store itself failing), each counted in `horizon_store_dropped_total{reason="error"}`.
- Treat malformed maintenance bypass cookies (bad percent encoding or bytes that are not UTF-8) as invalid cookies; a valid bypass cookie of the same name after one of them still counts.
- Remove line breaks from server-sent event names.
- Finish a graceful server socket even when its connection stream was never listened to; a second `finish()` (or `stopAccepting()`) called while one is under way completes only when it is all done.
- Read `If-None-Match` by RFC 9110 for conditional file requests and `CacheHeadersMiddleware`: weak comparison, a comma or `*` inside quotes is part of the tag, `*` matches only as the whole value, all lines of the field are read, and a value that does not parse matches nothing (`200`, not `304`).
- A JSON body nested a few thousand levels deep answered 500 (a stack overflow): from 2 345 levels in `distinct`, from 3 433 in a response echoing the input. The nesting is now counted on the bytes in one pass before decoding, so such a body never reaches code that walks the input recursively.
- `BodyLimitsMiddleware`'s `jsonDepth` check (a 400 above 64 levels) measured the nesting by walking the decoded body recursively, so a body nested a few thousand levels deep overflowed the stack in the check itself (a 500). It now counts on the bytes the same way: 400 at 65, 600 or 200 000 levels.
- A JSON body that is a list at the top (`[{"email": ...}, ...]`, a bulk import) was left out of `request.all()`, `input()` and validation, as if it were empty. Its elements are now the fields `'0'`, `'1'`, ..., as Laravel 13 reads them: `input('0.email')`, `has('0')` and rules on `*.email` reach them, checked against a golden run through Laravel 13.40. `body()` still gives the decoded list.
- Revoking a JWT whose `exp` lies at the end of what a date holds (logout) works: its denylist entry is held to that end instead of failing with a `RangeError`.
- `daravel_livekit`: a participant whose `tracks` is not a list in a room service answer is a `LivekitException` (502) when it is answered, as a webhook's already is, not a `FormatException` when it is read; a `LIVEKIT_API_KEY` or `LIVEKIT_API_SECRET` that holds only whitespace stops the boot, as an empty secret beside a key does.
- The console log handler wrote a message's and an error's control characters as they were: a `\r\n` carried in a route parameter or a header forged a log line, and an ESC reached the terminal. C0 (tab kept), DEL and C1 characters and the Unicode line and paragraph separators are written as escapes (`\n`, `\r`, `\x1b`, `\x9b`, …); a stack trace keeps its lines. The JSON handlers, and the console's context, also escape DEL, C1 and the separators, which `jsonEncode` writes as they are.
- `METRICS_TOKEN` set but empty made `/metrics` look protected while a bare `Authorization: Bearer ` matched it; it now stops the boot with a `ConfigException`.
- A Prometheus label value with `\r` is escaped.
- On SQLite, SQL holding a NUL character made `select` loop for ever inside `package:sqlite3`, and `DB.unprepared` silently ran only what came before the NUL; it is now refused before it reaches SQLite (`NulInSqlException`).
- PostgreSQL: `DB_SSLMODE=verify-ca` (and any other value starting with `verify`, such as a misspelt `verify-full`) turned TLS off without a word; it now verifies the certificate and the host name, as `verify-full` (the `postgres` package has no chain-only check), with a warning at boot. `prefer`, `allow` and other unknown values still connect without TLS, now with a warning at boot that names the value and suggests `require` or `verify-full`. Modes are read in any case, with `-` or `_` (`REQUIRE`, `verify_full`).
- `dartisan adopt` no longer forces `disable` when `DB_SSLMODE` is unset, and passes `DB_SSLROOTCERT` (or Laravel's `MYSQL_ATTR_SSL_CA`) on, so it connects to the Laravel database as the application will.
- `distinct` and `in_array` (through `phpNumeric`), and `digits`, `digits_between`, `min_digits` and `max_digits`, read their value one code unit at a time instead of with a regular expression. Dart's regular expressions keep a backtracking entry for each repeat of `\d+`, so a value of about 4 200 000 digits or more threw a `StackOverflowError`, which the client saw as a 500 and the log as an unhandled exception; `min_digits` and `max_digits` also took 10 s on 50 000 000 characters. The results are the same as before (checked against the old expressions on random input). Reachable only with bodies above the 1 MiB JSON and form limits that new projects set (`BodyLimitsMiddleware`).
- `withUpstream` with `preserveHost`: a client's `Connection: host` no longer drops its `Host` (the upstream got its own host while `x-forwarded-host` stayed the client's), and an `X-Forwarded-For` that `Connection` names is not passed on as the chain. The upstream request is aborted on any failure before its answer, not only a timeout or a network error.
- Shadow parity (`withUpstream(shadowSampleRate:)`): `except` paths are matched as the router matches them, whole segments: `//secret` is excluded by `except: ['/secret']` (it reached the `/secret` route and was replayed), and `/secret_public` no longer is.
- `CorsMiddleware` adds `Origin` to the response's `Vary` instead of replacing it (a handler's `Vary: Accept-Encoding` was lost), as Laravel's `HandleCors` does.
- `daravel_redis` queue: deleting a job that waits (one `daravel_horizon` quarantines after taking it back from a crashed worker, a delayed job, a released one) removed only its hash: its id stayed in the list, the stream or the delayed set and was counted by `size` (and Horizon's queue sizes) until a pop skipped it. `delete` now removes it from wherever it is; a reserved job, the usual case, costs what it did, and the list is scanned (`LREM`) only for a job that waits there. Every `XADD` now records the stream entry in the job's hash, so an entry not read yet can be deleted.
- `daravel_redis` queue (list and stream engines): a worker whose reservation ran out while its job ran (a handler that blocked its isolate past `retry_after`) no longer deletes or releases the job another worker has taken since. Its `delete` removed that worker's job, and its `release` queued a second copy that a third worker ran at once. The job's `attempts`, raised by every reservation, now acts as the owner token checked inside the Lua scripts, a release of a job already deleted no longer recreates a hash without a payload, releasing twice queues one copy, and the worker logs one warning per job ("ran past retry_after"). A job hash without its payload is now removed as a `CorruptPayloadException` instead of failing with a type error after every `retry_after`.
- `dartisan queue:retry all` with a failed job provider that does not read in pages (`FailedJobPages`; a third party's) reads it once, in one pass without a budget, as before 1.28.0: each 30-second pass read it all again, and on `sync` a job failing again at once could keep the passes going. The passes are `QueueRetryCommand.retryAll` (returning `RetryAllTotals`). `queue:retry all --queue=name` retries that queue only (Laravel's `all` takes every queue), now written in its help and in parity.
- A form that fails validation with an uploaded file below its top level (`files[0]`, `user[avatar]`) is redirected back with its input flashed, files left out at any depth as Laravel's `RedirectResponse::removeFilesFromInput` does, instead of a `500` (the session could not serialize the file). A list that loses a file keeps the other indices, as a PHP array does.
- `daravel_session` file driver: `read` and `destroy` raced a sweep in another isolate or process (or Laravel's): a session file deleted between the check and the read or the delete threw `PathNotFoundException` or, on Windows while the deletion was pending, `PathAccessException`, and the request failed with a 500. A file that is gone, or going within a few milliseconds, now reads as no session and destroys quietly, as Laravel's `Filesystem::delete`; access refused on a file that stays is still an error.
- `daravel_session` file driver: the sweep deleted dotfiles (`.gitignore`, `.gitkeep`) in the sessions directory once they were older than the lifetime; it leaves names starting with `.` alone, as Laravel's `ignoreDotFiles(true)`.
- `FileSessionHandler` refuses a `gcBatch` below 1, with which a sweep never moved on.
- Mail: `SmtpTransport` no longer lets socket and TLS errors out as they are. A refused or failed connection, a failed STARTTLS handshake (or its timeout) and a connection the server resets are an `SmtpException` whose new `cause` holds the original `SocketException`, `TlsException` or `TimeoutException`; a write to a connection the server reset, which failed on the socket's unobserved done future and escaped to the caller's zone as a bare `SocketException` (seen on macOS in CI), now fails the next reply instead.
- Copying or moving a file onto itself (the same path once normalised) does nothing, on every disk: `LocalDisk.copy(a, a)` emptied the file on Linux, `MemoryDisk.move(a, a)` and `S3Disk.move(a, a)` (on a store that allows a self-copy) deleted it, and `ReadThroughDisk.move(a, a)` deleted it from the fallback. A missing file is still "not found", as Flysystem.
- A path that names the disk root (an empty one, `.`, `dir/..`) is no file on any disk (`LocalDisk`, `MemoryDisk`, `ReadThroughDisk`, `S3Disk`): `exists` is false, reads are "not found", and writes, copies, moves and URLs throw a `StorageException`. Before, `S3Disk` with an empty root signed and fetched the bucket itself (`temporaryUrl('.')` listed it), `MemoryDisk` stored a file named `''`, and `LocalDisk.put('.')` left `<root>.<µs>.tmp` beside the root. `LocalDisk.put` also removes its `.tmp` when the write or the rename fails, as `putStream` did.
- `unique:table,column,[id]` read the key to skip from the input field `id` in Laravel and as the literal text `[id]` here, so updating a row with its own unchanged value failed. The ignore now follows Laravel's `prepareUniqueId`: `[field]` (also `[user.id]`) is read from the input when the rule runs; `null` in any case skips nothing; an integer with surrounding whitespace or a sign is that integer (`' 1'` is `1`; `'01'` stays text); backslashes are stripped.
- `exists` on a list of values (`exists:users,id` for `ids: [1, 3]`) failed with a database error, a 500: the list was bound as one value. It now counts the distinct values found with `whereIn`, as Laravel's `getMultiCount`, also with where conditions.
- `exists` and `unique` with a list or a map sent by the client made a database error, a 500: a list holding a list or a map, or `unique` with any list, was bound as one value, and a list longer than a query's placeholders (SQLite 32 766) failed in the driver. Now, as Laravel 13 reads them: a map is its values; `unique` checks the first value of a list (Laravel's `flattenValue`), and an empty one passes; `true` is 1 and `false` matches nothing; `exists` counts distinct values as PHP's `array_unique` does (`1`, `1.0`, `"1"` and `true` are one). Unlike Laravel, an `exists` list holding a list or a map fails the rule (Laravel accepts one such element by accident and throws for more), and a list of more than `ExistsRule.maxListValues` (10 000) distinct values fails it without a query (Laravel gets a database error).
- `prefer_sql_identifier` reported the column names `string_column_name` recommends: a typed column (`User.cols.id`, or `cols.id` in the model) and a condition on one (`User.cols.age.gte(18)`). It also reported the `where` static `make:model` writes, which only forwards its argument. Each is now accepted, so the two opt-in lints no longer contradict each other.
- `exclude_if` and `exclude_with` read a `*` in the other field as the attribute's own item (`items.*.note` with `exclude_if:items.*.on,true`), as Laravel replaces the asterisks of these dependent rules. Before, the other field was looked up with the `*` and never found, so nothing was excluded.
- Validation: a `*` in the other field of a dependent rule (`required_with:items.*.b` on `items.*.a`) now means the same item, as Laravel's `getExplicitKeys`/`replaceAsterisksInParameters` do for `$dependentRules`, in the check and in the message (`:other`, `:values`); before, such a field was never found.
- The `string_validation_rule` fix (`daravelName`) put the import it adds after the last directive, which could be a `part` (an import after a part does not compile); it now goes after the last import or export, before the parts, and in a `part of` file, which cannot import, no fix is offered.
- Query builder: `where('deleted_at', '!=', null)` and `where('deleted_at', '<>', null)` meant `deleted_at = '!='` (and `<>`), a query that silently matched the wrong rows; they are now `IS NOT NULL`, and `where(col, '=', null)` is `IS NULL`, as in Laravel. `where` and its relatives count their arguments as Laravel's `func_num_args()` does, through a default marker: two arguments still mean `col = second` (`where('a', '>')` is `a = '>'`, `where('a', null)` is `IS NULL`); three arguments with a null value and another operator (`'>'`, `'like'`) are an `ArgumentError`, Laravel's "Illegal operator and value combination". Applies to `where`, `orWhere`, `whereDate`, `whereYear`, `whereMonth`, `whereDay`, `whereJsonLength` on `QueryBuilder`, and their `ModelQuery` forms. A map given to `where` is `key = value` for each entry, as `addArrayOfWheres`.
- `daravel_reverb_client`: an authorization is checked before the channel subscribes, by the built-in authorizers (with the HTTP status they got) and again for an `EchoAuth` of the application's (status 0): a JSON object with a string `auth`, `channel_data` a string when given, and for an encrypted channel a `shared_secret` that is the base64 of a 32-byte key. A 2xx answer that is not JSON (a login page, an empty body) used to throw a raw `FormatException` reported as status 0; it is now `EchoAuthException(channel, <status>, 'invalid json')`. A key of another length used to subscribe, and every event then failed to open; it is now refused before subscribing (`shared_secret is 16 bytes, not 32`). `Secretbox.poly1305` refuses a key that is not 32 bytes with an `ArgumentError`.
- `daravel_reverb_client`: the secretbox test vectors now run in a browser too (`dart test -p chrome`, a CI step on Linux), and a test checks the whole library compiles and works there; the tests that need `dart:io` are `@TestOn('vm')`.
- `daravel_reverb_client`: `connect()` while a reconnect was waiting opened a second socket next to the first, so every event arrived twice; a listener of `onConnectionStateChange` that called `connect()` on `unavailable` threw ("Cannot fire new event"), and the waiting reconnect later replaced the connection it opened. One connection at a time now: opening one cancels the waiting reconnect and closes the previous socket, whose late callbacks are ignored, and the states follow in order.
- `daravel_reverb_client`: an event of an encrypted channel that did not open (not base64, a nonce or key of the wrong length, not UTF-8) threw out of the socket's listener; it is dropped and reported on `onError` as `{type: 'DecryptionError', channel, event}`, as pusher-js logs and drops it. A server `activity_timeout` that is zero, negative or not finite is ignored, and a positive one is at least one second (zero pinged without a pause, `1e400` threw).
- `daravel_reverb_client`: a channel left while its subscription was on its way stayed subscribed on the server; it is now left once the server confirms the subscription, as pusher-js does, and joining it again before that keeps it. Errors of the WebSocket reach `onError` as `{type: 'WebSocketError', error}` (pusher-js), instead of being swallowed.
- A graceful drain (shutdown, a restart, a rolling deploy) no longer closes connections that were accepted just before it but whose request had not been read yet: `HttpServer.close` counted them as idle and closed them, and the client saw `Connection closed before full header was received` instead of an answer. The engine now listens through `GracefulServerSocket`, which stops accepting new connections first while the server keeps those already accepted, waits `ServeOptions.drainGrace` (250 ms, bounded by the shutdown timeout; zero closes the idle ones at once, as before) for their requests, then closes the idle ones. During the drain every response carries `Connection: close`, so a keep-alive client opens its next connection elsewhere instead of sending on one about to close. `/up` already answers 503 before the drain starts; a connection still in the kernel's accept queue when the drain begins is refused, as before, which is why a load balancer should stop routing on readiness first. `ServerEngine.acceptedConnections` counts the connections accepted.
- The file `dartisan make:command` writes imports `dart:io` again (it was missing in 1.28.0-rc.1 to rc.3): without it, its `stdout.writeln` did not compile, and neither did the project's `bin/dartisan.dart` once the command was registered.
- `daravel_horizon` ignored `failOnTimeout`, `maxExceptions` and the timeout of a job's last try when it killed a worker blocked past the job's timeout: a `failOnTimeout` job ran again, and a job out of tries failed only on its next pop, with another error.
- `daravel_horizon`: the timeout mark of a job whose worker the master killed is removed only once the job has failed (`JobFailed`, after its `failed_jobs` row), not when failing it threw. Before, a failure to record it (`failed_jobs` not writable, a delete that failed) removed the mark, and the job ran again at its next reservation instead of failing. The master also judges the `retry_after` window once for the mark and the reclaim, so a window passing between the two no longer leaves a job that should fail unmarked.
- Horizon's failed job page and its forget command look a failed job up through `DatabaseFailedJobProvider.find` and `forget`, as `queue:retry` and `queue:forget` do, so the fix published in 1.27.8 holds for them too: a value is compared with the integer `id` column only when it is a row id (an `int`, or text an `int` writes back exactly: `'123'`, not `'0123'` or `'+123'`), and with `uuid` always, as Laravel's `DatabaseUuidFailedJobProvider` does, so a UUID starting with digits (`123abc00-…`) neither fails with a database error on PostgreSQL nor, on MySQL and MariaDB, finds or deletes the failed job whose id is its leading digits.
- `FileStore` on Windows: a process waiting for a key's lock (`increment`, `decrement`, `add`, `touch`) no longer starves while other processes take the key over and over, which failed it with `PathAccessException: lock failed` (errno 33) after 30 s. A Windows timer fires on the 15.6 ms system tick at the earliest, so a waiter polled the lock that often while a holder took it back at once. A caller now joins the processes already waiting (a shared lock on a second byte of the lock file) instead of overtaking them, and they take the lock in turn. Exclusivity still rests on the same OS lock, nothing blocks an I/O thread, and Linux and macOS lock as before.
- `daravel_horizon`: the process of `dartisan horizon` ends once Horizon has stopped. It printed `Horizon stopped.` and stayed, on `SIGTERM`, `SIGINT` and `horizon:terminate` alike, because the command left open the port its workers reach the coordinator through: a process manager then waited out its own stop timeout before killing it, and the exit code 75 that asks for a restart after a kill on SQLite was never delivered.
- `daravel_horizon`: `horizon:terminate --wait` ends for the supervisor embedded in a server (`serve --embed-worker=horizon`). The status written at the stop still listed the workers and was not written again, so the command waited its full ten minutes for workers that were gone; the master now writes the status once more when every worker has exited.
- Horizon: a worker that crashed, was killed, ended on its own or was recycled for `HORIZON_MEMORY_LIMIT` is not replaced when its pool already has `maxProcesses` live workers. Before, the delayed replacement of a crashed or killed worker of an `auto` supervisor was started even when an evaluation had already filled the pool to `maxProcesses`, and the pool went past it until the next evaluation stopped the extra worker.
- `daravel_horizon` and `daravel_redis` Horizon stores: an error in `monitor`, `unmonitor`, `snapshot` or `horizon:prune` (a missing table, an unreachable Redis) is raised in the caller's zone. It used to escape into the root zone, where the work runs outside the caller's transaction, which ended the process and left the request waiting. The dashboard answers a store that cannot monitor or unmonitor a tag with a 500, logged, instead of a 204.
- `daravel_horizon`: with `HORIZON_PATH=/` the dashboard's links and API calls started with `//`, which a browser reads as another host; they are now `/failed`, `/api/stats` and so on.
- `daravel_horizon` dashboard: `/api/workload` counts the workers of each queue from the master's status (it read a list where the master writes the comma-separated queues of each worker, so `processes` was 0 and `wait` null), and `/api/jobs/pending` pages with `starting_at` and `limit` over the jobs of all the plan queues together (`starting_at` was ignored and `limit` applied to each queue).
- `daravel_redis` Horizon store: a page of more than 1 024 jobs (`recent`, `tagged`) failed with `RedisConnectionException` (too many commands waiting on the connection); the job records are now read 256 at a time.
- `daravel_horizon`: a job that crashed its workers was quarantined only when it was among the first 1 000 pending jobs of its queue; it is now looked for page by page through the whole queue (pages overlap, as workers pop from the head meanwhile), up to 100 000 jobs, and a job not found within that is logged and stays queued.
- `daravel_horizon` dashboard: the payloads of `/api/jobs/pending` and `/api/jobs/failed/{uuid}` came back as stored, hidden Context (`Context.addHidden`) included, and the page showed them. They now leave without the hidden Context (Daravel's `context` and Laravel's `illuminate:log:context` alike), the rest redacted as a log context is (`LOG_REDACT`). Laravel Horizon's API returns the hidden Context; this one does not. Retrying a job still pushes its stored payload.
- Horizon: an idle worker on a SQLite file queue is given its `busy_timeout` plus two heartbeats before it counts as gone, when that is longer than four heartbeats (7 s at the defaults), and at most 10 minutes. A worker waiting for the SQLite write lock sends no heartbeat, and killing it forced a restart of the process. The `busy_timeout` used is the one the connection really has: none on a `file:` URI, and none for a value SQLite does not take. `dartisan horizon` says the lease in its SQLite warning, and the embedded supervisor logs the same note.
- Horizon: a master that runs late (its process busy) does not judge idle workers on that round, at most three rounds in a row, and logs a warning, so a worker whose heartbeats the master has not read yet is not killed for it; a worker that is really gone is still killed at most three lease rounds later, which for a master that stays late is more than three heartbeats. A round counts as late past half a heartbeat and never under 50 ms.
- `daravel_horizon` (Blueprint #134): a job doing synchronous work that blocks its isolate for longer than four heartbeats (about 4 s by default) is no longer killed for its lease on every attempt and then quarantined without ever finishing. The master now judges a worker that runs a job by that job's timeout (the plan's `timeout`, otherwise the job's own) plus `HORIZON_KILL_GRACE`, at the latest one heartbeat (at least 1 s) before `QUEUE_RETRY_AFTER` (a job killed that close is left to `retry_after`, not reclaimed, so the master never releases a reservation another worker may hold already), also from its own timer, so a silent worker is judged too; only an idle worker that stops answering is killed for its lease. A worker killed past its job's timeout is not a crash: the attempt counts once, the job is available again at once, and a job with no tries left fails on its next pop with `MaxAttemptsExceededException` (with `JobFailed`), not quarantined. The master logs each such kill with the job's uuid, name and attempt, and `horizon:list` shows a busy worker that does not report as "not reporting for N s" and lists the attempts killed past their timeout (`horizon:status` counts them). `HorizonConfig.check` warns when a plan's `timeout` plus `killGrace` exceeds `QUEUE_RETRY_AFTER`. Known limits, in the guide: a killed attempt dispatches no `JobExceptionOccurred`, `failOnTimeout` does not apply to it, and a worker blocked in a job's `fromJson` (before the job is reported) has its job back only after `QUEUE_RETRY_AFTER`.
- Horizon: a job blocked in its worker could run a second time beside itself. The master killed it 1 s before `retry_after`, counted in milliseconds from the reservation, while the database queue hands a job out again up to a second before `retry_after` (it stores whole seconds), and the master noticed a blocked worker only on its periodic check, up to a heartbeat later. It now kills a heartbeat (at least a second) before the moment the driver states, with a timer per job. Boot refuses a `QUEUE_RETRY_AFTER` that would leave a job less than a second. Master and workers must use the same `QUEUE_RETRY_AFTER`; when they do not, the master kills by the earlier and warns once per supervisor. Not covered: a worker in another process or host whose clock runs ahead (the margin covers it while the difference stays below it), a process suspended past a reservation, and the Redis stream engine on a server clock that runs fast or jumps ahead.
- The worker extended a running job's reservation from a periodic timer without waiting for the previous extension: on a slow database the writes piled up. A tick while one is still on its way is now skipped.
- Horizon: a job that kept running (awaiting) past `retry_after` was killed by the end of its first reservation, although its worker kept extending it. Workers now tell the master each extension and the master moves its limit along; under Horizon they extend every half of what the master leaves a job (0.5 s for a `QUEUE_RETRY_AFTER` of 3 s on the database queue, two writes a second per running job). An extension the master does not hear of in time makes it kill early, never run the job twice.
- `daravel_horizon` dashboard: when the snapshot behind `stats`, `workload` and `stream` failed, the requests that had joined it while it ran (as the last one expired) never got an answer. Each request runs in its own error zone, and a future failing in one never hands its error to a request waiting on it from another. The shared snapshot now settles to its result or its error, raised again in each waiting request, so all of them answer.
- `daravel_horizon`: a worker whose isolate failed to spawn no longer stays in its supervisor's pool. It was added before the spawn, so it counted as running for ever and no resize replaced it.
- `daravel_horizon`: the master's periodic work no longer overlaps itself when it takes longer than its period. A supervisor's evaluation slower than its `balanceCooldown` (a slow queue size) started the next one beside it (a test saw eight at once), and two evaluations resizing together spawned past the target (six workers for `maxProcesses: 4`): evaluations of a plan now run one at a time, and a resize counts the live workers again before each spawn. A signal read slower than the one-second poll let two polls run the same command (`horizon:snapshot`, `horizon:terminate`) twice (a test saw three reads at once): polls and status publishes now run one at a time.
- A response whose status has no body (1xx, 204, 304) is sent as its status and headers only, whatever body the response object holds and whatever the source of a streamed one does: no body, no `Content-Length` and no `Transfer-Encoding`, for a `GET` and for a `HEAD`. The source is let go of (listened to and cancelled at once, not waited for), so a file to delete once sent is deleted and the upstream connection of a proxied `304` is given back; the `Content-Length` an upstream put on its `304` is not passed on.
- A response to a request whose body was not read follows the rules of every other: a status without a body goes out without `Transfer-Encoding`, and a length declared for no content is a failed write.
- A request whose method on the wire is `HEAD` gets no body whatever the application made of the request (`Request.overrideMethod`): the source of a streamed body it was answered with is let go of instead of being read to its end.
- A negative length declared for no content (`Response(contentLengthOverride: …)`) declares none: the response goes out with `Content-Length: 0`, on both ways of writing.
- `same`, `confirmed` and `different` overflowed the stack, a 500, on two values nested a few thousand levels deep (between about 3 000 and 20 000 levels in our runs, depending on the shape of the value, on what the process ran before and on whether it is compiled), wherever the rule ran on input that the JSON depth limit did not stop (a `Validator` on data built in code, or `HTTP_JSON_MAX_DEPTH` raised or off). The comparison, PHP's `===` of two arrays entry by entry, called itself for every level. It now keeps its own stack: 50 000 levels are compared like any other input. What the rules decide is unchanged, checked against the comparison as it was over handwritten values and 4 000 random pairs, most of them equal but for one place. One thing differs where a class of the application's stands in for a list: the comparison ends at the first difference and no longer reads what comes after it, where it used to read every element of two lists first, so an element that throws when read no longer does once a difference came before it. Two values that contain themselves (a list holding itself, in data built in code) are compared to an end as well: a pair of lists or maps met again inside itself is not compared again and decides nothing, so the two are identical unless they differ somewhere else (a request body cannot give such a value, and Laravel defines no answer to follow there).
- `distinct` (with `strict` and `ignore_case` too) still overflowed the stack on one kind of input: a field holding a deeply nested list or map beside a key written with a dot that gives a leaf the same dotted key (`{"a.b": 5, "a": {"b": [[[1]]]}}` under `a.b` or `a.*`). The rule then compares the field's value with itself, and that comparison called itself for every level too (a 500 from a few thousand levels as well: between 2 000 and 4 000 with `strict`, and at 4 000 in one run but not before 8 000 in another without it). PHP's `===` and `==` of two arrays, as `distinct` makes them, now keep their own stack, with the same rule for a value that contains itself; what they decide is unchanged, checked the same way. `===` of two wide arrays there also took time growing with the square of their size (20 000 entries: 1.5 s in a compiled binary, now 7 ms). With `strict` or `ignore_case` the overflow was on `main` only: 1.27.8 compares a list or map by its content down to 512 levels and does not overflow there.
- What the comparisons' own stack costs, as measured; the answers are the same throughout. Time: whether a pair is already being compared is looked up for every list or map opened, and costs by how many are open then. 20 000 lists of one element took 1.65 ms in a compiled binary before; now the same at the top level, 1.8 ms under 2 more lists, 2.4 ms under 10, 2.7 ms under 14, and 3.9 to 4.1 ms once more than 16 are open, which a long chain always is (2 000 lists: 0.1 ms before, 0.5 ms now). So wide input costs about the same only while it is nested less than 16 levels deep, and the nearer to the top the closer (20 000 small maps at the top level: 7.5 ms before, 8.0 ms now; 20 000 numbers: 0.6 ms before, 0.3 ms now). A value that holds one list in many places is compared once for each place, as before and growing as fast as before, and pays that lookup each time: lists of twice the list before took 1.6 to 2 times as long as they did up to 16 levels, and about 3 times beyond (4 times under `dart run`). Memory: the call stack also bounded what a comparison could hold, and that bound is gone. Each list or map being compared holds about 160 to 200 bytes in `same`, `confirmed` and `different`, and 600 to 800 in the comparison `distinct` makes, so a chain of 1 000 000 lists compared with itself takes about 0.2 GiB and 1 s, or 0.6 to 0.75 GiB and 2 s, and two rings of 1 000 and 1 001 lists open about a million pairs at the same cost, where the comparison as it was threw at once. Only data built in code, or a body read with the JSON depth limit off, nests that deep.
- `in_array` overflowed the stack, a 500, on input nested thousands of levels deep (two lists 8 000 levels deep under `dart run`, 20 000 in a compiled binary) or holding a list or map that contains itself, wherever the rule ran on input that the JSON depth limit did not stop (a `Validator` on data built in code, or `HTTP_JSON_MAX_DEPTH` raised or off). Its `*` crosses dots, so it reads every leaf below the field it names, and it called itself for every level. It now keeps its own stack: 50 000 levels are read like any other input. What it decides is unchanged wherever it gave an answer, checked against the walk as it was over handwritten cases and 6 000 random inputs. A list or map met again inside itself is not walked again and gives no value (a PHP array cannot contain itself, so Laravel has no answer there).
- `in_array` wrote a dotted key at every level of the input, so a chain of lists held text growing with the square of its depth while it was read (4 000 levels: 11 ms and 18 MB in a compiled binary; now under 1 ms and under 1 MB). A key is now written only where a leaf needs one. Ordinary wide input costs about the same: reading 20 000 small maps takes about 13 percent longer, 20 000 numbers the same.
- `dartisan doctor` shows the limits of `BodyLimitsMiddleware` as they apply, never above `HTTP_MAX_BODY`.
- The placeholders of a validation message are replaced in one pass over the template; text that a replaced value brings in is not read for placeholders again. `:attribute` is replaced first and then each parameter of the rule in its order, as before, and each is looked for in the text of the template only. Before, every replacement ran over the whole message so far, the values already put in included, so text such as `:other` inside an attribute name, a custom attribute name or a parameter value was replaced as well. Laravel replaces such text; Daravel now does not, on purpose (ADR-030, section 5, in `docs/adr/0030-validation-exception-and-rule-parity.md`): for the custom attribute name `Range (min:max)` under `between:1,5`, Laravel writes `The Range (min5) field must be between 1 and 5.` and Daravel `The Range (min:max) field must be between 1 and 5.`.
- Supervisor mode: a worker sends no new metrics publish while the previous one waits for the coordinator's answer. Since a publish counts only once taken (so a failed one is sent again on the next tick), a coordinator slower than a tick received the same snapshot once per tick, more load exactly when it was slow (a test saw 11 sent while one waited). A publish that fails is still sent again on the next tick.
- `Model.makeVisible` (and `ModelCollection.makeVisible`) on a model without a `visible` list showed only the attributes it named and dropped every other one from `toJson`: `user.makeVisible(['password'])` gave `{password: ...}` alone (#508). As Eloquent's `makeVisible`, the attributes are now only taken out of what is hidden, and join the `visible` list only when the model has one; a model with a `visible` list is unchanged. Held by a golden of 936 rows recorded from Laravel 13.44.1 (Laravel 12.74.0 gives the same rows): the keys of `toArray()` for combinations of `$hidden`, `$visible`, `makeVisible` and `makeHidden`, with an appended accessor and two loaded relations, one with a camelCase name (`tool/conformance/laravel_model_visibility.php` writes it; the test reads the file and needs no PHP). `main` differed in 90 of them, all of this kind.
- `model:sync` types an `enum` or `set` column of MySQL and MariaDB as `String` whatever its values are called: it read the whole column type, `enum('question','technical','integrity')`, for the letters of a type name, so a value holding `int` (`integrity`, `interval`, `print`, `point`, `maintenance`) made the accessor an `int`, one holding `real`, `floa` or `doub` (`real`, `float`, `double`) a `double`, one holding `bool` or `json` an `Object?` with a hint to add a cast, one holding `blob` or `binary` a `List<int>`, and one holding `date` or `time` (`update`) kept `String` but brought a hint to add `Cast.dateTime`. On MySQL and MariaDB the type is now decided by the type's name alone, compared with the names the servers report. SQLite, whose declared types are free text without values, and PostgreSQL are unchanged (#351).
- `model:sync` types three kinds of MySQL and MariaDB columns as `daravel_mysql` hands their values over, where the accessor did not fit the value and threw when it was read: a `year` column is an `int` (it was a `String`), and a `bit` column and the spatial types (`geometry`, `point`, `linestring`, `polygon`, `multipoint`, `multilinestring`, `multipolygon`, `geometrycollection`) are a `List<int>` (they were a `String`, and `point` and `multipoint`, whose names hold the letters of `int`, an `int`). A test that runs with a MySQL and a MariaDB server in CI compares the accessor type of each kind of column with the value a model reads from it (#351).
- `paginate()` and `simplePaginate()` of the query builder and of a model bring a page number and a page size into range before the offset is computed from them: a page below 1 is page 1, and a page beyond the last one is an empty page with the metadata of the request, its offset not above `Pagination.maxOffset`. In the three paginators a page size is read as at least 1 and at most `Pagination.maxPerPage`, so their statement has a positive `LIMIT`. `QueryBuilder.forPage` bounds its offset the same way and takes its page size as it is, and a `LengthAwarePaginator` built with a size below 1 counts its pages as with a size of 1.
- `cursorPaginate()` reads a cursor that is not one of the query as no cursor, the first page: a `?cursor=` that is not base64 of a JSON object with `_pointsToNextItems`, a cursor without a value for a column the query orders by, and a cursor read from text with a list, a map or a number beyond the range of a float as such a value. Other entries of a cursor are ignored. The values of a cursor built in code are bound as they are.
- A cursor whose value is of another type than its column is answered in one of two ways. Where the database refuses the value's text (PostgreSQL for a word and an integer or a date column; MySQL for a text that is no date and a date column) the cursor is read as no cursor: this costs a second statement and is logged as a warning that names the connection, the database's error code and the ordered columns (nothing of the value), and on PostgreSQL inside a transaction each page read from a cursor is read in a savepoint, so the transaction goes on. Where the database compares across types (SQLite; MySQL and MariaDB for most types) the page is the one of its own comparison. Any other failure of the statement is thrown. The codes do not tell who raised them: an expression of the query that raises one of them on a page read from a cursor (PostgreSQL `22P02`, `22003` and `22023`, MySQL 1292) is answered the same way.
- A cursor made from a row whose ordered column holds `NULL` gives the rows the database sorts after that row. A walk by `next_cursor` visits every row only when the ordered columns together are unique and hold no `NULL`: a cursor made from a row with a value is compared with `<` or `>`, which is not true for `NULL`, so the rows that hold `NULL` in an ordered column are left out where the database sorts `NULL` after the values (descending on SQLite, MySQL and MariaDB, ascending on PostgreSQL; going back by `prev_cursor`, the other way round). Such a walk leaves rows out and ends.
- `cursorPaginate()` ordered by a date or timestamp column on PostgreSQL: the cursor holds the date's text as the database writes it, with the fraction of a second and, for a `timestamptz`, the offset. Any other `DateTime` in an ordered column is held as `yyyy-MM-dd HH:mm:ss` in UTC, followed by its fraction of a second when it has one, and a `BigInt` as its digits.
- Where validation writes a float as text the way PHP's `(string)` does, one kind of float was written without zeros that PHP keeps: an integer of 15 digits whose last digit is 5 and whose 14th digit is even, such as `100000000000005.0`, which PHP writes `1.0000000000000E+14` and Daravel wrote `1.0E+14` (`339499579592405.0`: `3.3949957959240E+14`, was `3.394995795924E+14`). PHP rounds such a tie down to 14 digits on a path of `zend_dtoa` that does not drop the zeros it has written. The text is now PHP's for every double: checked against PHP 8.4.28 over 27 001 doubles (`test/validation/php_float_string_rows_test.dart`, the rows written by `tool/validation/php_float_string_rows.php`), of which the code before wrote 2 392 differently, all of this kind. Comparisons of numbers are not affected (`distinct`, `required_if` and the like compare such a float as a number); only where the text itself is read: `starts_with`, `ends_with`, `doesnt_start_with`, `doesnt_end_with`, the `:value` of a message, the key a `unique` ignore skips, and the values `exists` on a list counts once. `distinct:ignore_case` beside a string reads it too, and there 1.27.8 already wrote such a float as PHP does.
- `phpSerialize` and `phpUnserialize` have a nesting limit, `phpSerializeMaxDepth`: 1024 levels, twice the depth of the JSON input the framework accepts by default, so a value built from request input and wrapped by application code is written and read. `phpUnserialize` throws its `FormatException` for a value whose arrays and objects nest deeper, and `phpSerialize` its `ArgumentError`. Their callers answer as they do for a payload whose text is not a value these functions read: a stored session starts empty and is saved as a new one, and `Crypt.decrypt` throws `DecryptException`. `Crypt.encrypt` and a session save throw that `ArgumentError` (the stored session keeps what it held). PHP's own default is 4096 levels (`unserialize_max_depth`): a value a PHP application wrote with 1025 to 4096 levels is not read.
- `phpSerialize` throws `ArgumentError` for a value in which a list, map or `PhpObject` holds itself, and says so (what holds what is told by identity, never by `==`); a value that appears several times without holding itself is written each time.
- `phpUnserialize` throws `FormatException` for a length that is below zero or past the end of the input (of a string, a class name, an array key or a property name), and nothing but `FormatException` whatever the text is: a session with such a payload starts empty, and `Crypt.decrypt` throws `DecryptException`.
- The database queue retries the delete (and the release) of a job a worker ran after a transient error, such as SQLite busy or locked or a MySQL deadlock, with jittered backoff, for as long as the reservation is safely the worker's (half of `retry_after`). Before, one such error after the job's handler had run left its row reserved, and the job ran a second time once `retry_after` passed, with no worker killed. An error a retry cannot clear is not retried, and past the bound the job may still run again: the queue's at-least-once guarantee, as in Laravel.
- `daravel_redis`: a connection the server closed (a restart, a failover, a proxy's idle timeout) is closed on this side too. Its socket stayed open after the client had reconnected and kept the process alive after `Application.shutdown()`: a `dartisan` command or a worker that had lived through a reconnect did not exit on `SIGTERM` until its process manager killed it (#622).
- `daravel_reverb_client`: a channel authorization `POST` of `EchoAuth.bearer` or `EchoAuth.endpoint` that fails before any answer began (a `ClientException`, as on a keep-alive socket a draining server closed during a rolling restart) is sent once more, so private and presence channels no longer stay unsubscribed after the reconnect. The second request goes out on an HTTP client made for it alone and only when the package made the client itself (a `client` the application gives is asked once), never after an answer started arriving, and both requests share the one `timeout`. The package's own client is now also closed when the WebSocket connection is lost, not only by `Echo.disconnect()`. An authorization for a connection that is gone sends nothing more and reports no error (neither on `Echo.onError` nor to the channel's `error` callbacks): only a failure on the connection still in use is one of the channel. `Echo.disconnect()` leaves no channel marked subscribed or subscribing, and one authorizer may be shared by several `Echo` instances: a connection one of them loses does not fail the authorizations of the others.
- `serve --port=N --processes=M` (and `Application.serveWith(port: N, processes: M)`, also with `APP_PROCESSES`): every child now serves on its own port, `N`, `N + 1`, ..., on the host of the supervisor. Before, each child was also given `--port=N` (and `--host`), which won over the port its supervisor gave it: all children but one failed with "Address already in use" and were restarted in a loop, and the supervisor gave up after waiting 30 seconds for them with an unhandled `TimeoutException` (a stack trace and exit code 255). `APP_PORT=N` instead of `--port` was not affected. A `serve --processes` child that does not listen in time now ends the command with one line, `Error: Process 1 did not listen on port … within 30s.`, and exit code 1.
- `serve --processes=N` (`APP_PROCESSES`): after `SIGINT` or `SIGTERM`, each child process now exits as soon as it has stopped serving, and the supervisor with it: in about a second where it took 32 seconds with the default `SHUTDOWN_TIMEOUT` of 30 seconds. Before, a child closed its port at once but stayed running, held by the pipe through which it notices that its supervisor is gone, until the supervisor killed it after `SHUTDOWN_TIMEOUT` and two more seconds ("Process … did not stop in time; killing."). A child still exits when its supervisor is killed outright. `watchSupervisorParent` now returns a function that stops watching.
- `dartisan serve --watch`: after `SIGTERM` or `SIGINT` (Ctrl+C), the command now ends once it has stopped the application's server, in about a second. Before, it stopped the server and freed the port but kept running, held by its own signal handlers (there since 1.0.0), until it was killed.
- Rate limits on a `process` store with several isolates: when the coordinator did not answer a lease in time, the other requests waiting on the same lease no longer hang until their request timeout. They fail open (or closed, with `failClosed`) at the coordinator's timeout, as the request that asked for the lease does.
- Requests waiting on the same result no longer hang when that result fails: concurrent `Cache::remember` misses of one key whose loader fails, logins with no matching user while the hashing pool is saturated (all get the same `HashingSaturatedException`, the timing equalisation unchanged), and subscribers of a broadcast channel whose registration with the coordinator fails. Each got its own error only if it was the one that started the work; the others waited until a timeout further out. They now all get the error at once.
- `daravel_horizon` (dashboard snapshot) and `daravel_reverb` (dashboard `/metrics` sample) share their reads through `SharedResult` instead of their own copies of the pattern; behaviour unchanged.
- The Pusher server's relay start (`REVERB_SCALING_ENABLED`, Review #147): when the relay failed to start (Redis or the database down), only the first WebSocket connection waiting on it was refused with 4100, and the others that arrived meanwhile waited for ever. Each is now refused, and a client after a pause of one second (`PusherServer.relayRetryPause`) starts the relay again; clients during the pause are refused without a new try, so a flood of connections does not hammer a Redis or a database that is down.
- `daravel_redis`: a connection that fails to open, and a cluster slot map that cannot be read, now reach every command waiting on them instead of leaving all but one waiting (Review #147).
- `daravel_google`: a user token refresh, and a service account token fetch, that fail now reach every request waiting on them instead of leaving all but one waiting (Review #147).
- `daravel_redis` queue: the blocking wait shared by the workers waiting on a slot no longer fails on an unexpected error (only connection and command errors were caught); it pauses and opens another connection, as on a command error, and logs the error type at most once a second (`RedisQueue(logger:)`, given by `withRedis()`).
- Load shedding: a request refused with `503` that has no body keeps its keep-alive connection, as the guide said. A `GET` sent without `Content-Length` (as clients send one) was taken for a body of unknown length, so its connection was closed after the `503`: the clients reconnected instead of waiting, the worker's queue never looked full, and `HTTP_MAX_QUEUE_DELAY` refused few requests. A request with neither `Content-Length` nor `Transfer-Encoding` has no body (RFC 9112 §6.3).
- HTTP: a request sent with `Content-Length: 0` followed by a `Transfer-Encoding` other than exactly `chunked` (such as `Chunked`), which `dart:io` reads as a chunked body, held its response and its in-flight slot until the client had sent the whole body. It is now refused at once under load shedding, otherwise answered once its body has arrived or after at most 1 s, and its connection is closed if the body has not all arrived by then.
- The `Dockerfile` that `dartisan new` and `dartisan build --docker` write (also with `--distroless` and for a database other than SQLite), and `apps/daravel_starter/Dockerfile`, copied `bin/dartisan` into the image without `lib/libdartaotdartisan.so`, the compiled program that `dart build cli` puts beside it, so `/app/bin/dartisan migrate` and every other command in the container failed (`... is not an AOT snapshot, it cannot be run with 'dartaotruntime'`) and `--version` printed the Dart SDK's version. The runtime stage now copies that library into `lib/`, as `apps/docs_mcp/Dockerfile` already did.
- The daravel.dev landing page no longer scrolls sideways on a 320-pixel phone: the docs MCP banner took 353 pixels, because its one-column grid grew to the widest unbreakable piece of the `claude mcp add` command; the column may now shrink, and the URL of the command breaks inside its box on the narrowest screens (Copy still copies it whole).
- `serve --processes=N` (`APP_PROCESSES`): a child whose start was still under way when the supervisor began to stop (`SIGINT` or `SIGTERM` during startup, or during the restart of a crashed child) now gets `SIGTERM` like the others (a kill on Windows, or once the shutdown timeout has passed), and the supervisor waits for its exit; startup starts no further child. When startup fails or is stopped (a child not ready within the ready timeout, a child that cannot be started, a signal), the supervisor now stops the children it started, as any stop does, before it reports the error. Before, a child started during the stop got no graceful stop: it was killed after the shutdown timeout and two more seconds, or, when the other children had already exited, it was not stopped at all; startup went on starting the remaining children; a failed startup reported its error and left its children running, and a stopped one reported it without waiting for them to exit.
- The `login` limiter of the starter and of the `api` template of `dartisan new` lowercases the email (`User@x.com` and `user@x.com` share one allowance, as in Breeze's `LoginRequest`) and reads it with `request.string('email')`: an array or an object sent as the email counts as `''`, so it shares the allowance of its address instead of getting a new one for each value.
- `TrustProxiesMiddleware` listed `X-Forwarded-Port` but never applied it: behind a proxy that ends TLS on 443 in front of an application on another port, `url` kept that port (`https://app.test:8000/…`). The trusted port is now applied, and `url` writes a port only when it is not the scheme's default (#327).
- `Request.host` carried the port of a trusted `X-Forwarded-Host` (`example.com:8443`); it is now the host alone, as Symfony's `getHost()`, and the port goes to `Request.port`.
- `Request.url` wrote an IPv6 host without brackets (`http://::1:8080/…`); it now writes `http://[::1]:8080/…`.
- A worker frees the unique lock of a job dispatched with a hashed key together with the previous release's key (it freed only the hashed one, leaving the other until `QueueLockKeys.legacyWindow`); a key of the previous release frees both current forms.
- `dartisan upgrade` during a release that is not on pub.dev for every package yet (as 1.27.1 was for about an hour) rewrote `pubspec.yaml` to the new version and then failed in `dart pub upgrade`, leaving a project that could not resolve. It now asks pub.dev, before it writes anything, for each package it would move and for `dartisan_cli` (unless `--no-global`) at the target version; when one is missing it names it and changes nothing. When `dart pub upgrade` fails, `pubspec.yaml` and `pubspec.lock` are restored. `UpgradeCommand(published:)` takes the check for tests.
- A WebSocket whose handler cancelled its subscription and kept the socket open stayed open until the server stopped: the client's close and its going away were no longer read. The client is read on and what it sends dropped, its frames still checked (limits, deadline, PING rate): its close or its going away ends the session at once, with its code. Its close is answered with that code before the connection ends, also when its end of stream comes with it. What the handler sends is not affected.
- On a WebSocket route with `compress: true`, a client's permessage-deflate offer naming a window size RFC 7692 does not allow (`server_max_window_bits` or `client_max_window_bits` outside 8 to 15, not a number, or with a leading zero) was agreed to, and the connection ended at its first frame. Such an offer is declined now, read the way the handshake reads it to agree (`HeaderValue.parse` with `,` between values, its first value and parameters), and so is any offer holding a quote or a backslash, which clients do not send: the connection is agreed to without compression and works.
- Load-shed responses during shutdown close their HTTP connections.
- A WebSocket whose handler waits on `socket.done` without listening, or writes in a loop while `socket.readyState` is open, now learns that its client closed or went away: while nothing reads the socket, the server goes on reading the client and holds what it sends, in order, for a listener to come (up to 64 KiB, or the route's `maxPayloadBytes` if smaller, plus one message, each held piece counted with a fixed cost and small frames held together; then TCP holds the client back). When the client's close or its going away has waited 5 s unread, the session ends with the client's code (1006 when it left without a close). When what is held is full and nothing has listened for 5 s, the server ends the session with 1008 and logs a warning with the path. Once the application listens, nothing is dropped: a listener that pauses gets every message and then the close. A `listen` after the server ended the session gets just the end.
- The server checks every frame a client sends as it arrives, whether the handler reads or not: an unmasked frame, a reserved opcode, RSV2 or RSV3, RSV1 without permessage-deflate or on a control or continuation frame, a fragmented control frame or one over 125 bytes, a close payload of one byte, a length not in its shortest form or with the top bit set, a continuation with no message, and a close code a client may not send (only 1000-1003, 1007-1014 and 3000-4999 are allowed) close the connection with 1002; a close reason that is not UTF-8 with 1007. The close the server answers with stays within 125 bytes, and `socket.closeCode` reports the client's code when its close was read, else the code the server closed with.
- A WebSocket closed as a slow client (its send buffer over `maxBufferedBytes`) ended its session up to 5 s after the connection was gone; now within 1 s.

## 1.27.15

A patch: three fixes, and one new public name in `daravel_redis`. Upgrade
an application that keeps locks in Redis or Valkey, whether it takes them
itself (`Cache.lock`) or through `Cache.remember`, `Cache.flexible`, the
scheduler's `withoutOverlapping()` and `onOneServer()`, unique jobs or
the `WithoutOverlapping` job middleware: a lock whose `SET` a server that
hangs had not run yet when the command timeout came is no longer left
taken, with no owner, until its TTL. The other two fixes are for the
imports `dartisan make:*`, `pub:add` and `redis:install` write to a
registry: they are laid out as `dart format` lays them out and, in the
imports region, kept in the order the `directives_ordering` lint asks
for. Each of the three entries under Fixed says what it does not cover.
See Changed for what closing a Redis connection now waits for.

### Fixed

- `daravel_redis`: a lock whose `SET NX` a Redis or Valkey server that hangs (as a stopped process does) had not run yet when the command timeout came is no longer left taken (#564). The command had been sent, so the server ran it when it went on, for a caller that had been told `RedisConnectionException`: nobody held the lock, and nobody else got it until its TTL. `RedisStore.acquireLock` now sends a release for its owner behind the `SET` on the same connection before the connection is given up, so the server runs the release after the `SET`. The release cannot see what the `SET` answered and goes by what it would have left: it removes the lock only when it is held for that owner and the time it has left lies between the TTL asked for (in whole milliseconds, one at least, as the `SET` has it) and that TTL less the time the `SET` waited (and 51 ms). In every other state it does nothing: a lock of someone else stays, and so does one without a time to live, one with more time left than the TTL asked for and one with less than that span. This also covers an acquire that was waiting when the timeout of another command closed the shared connection (it fails with `Connection closed.`). The caller gets the same exception as before.
- `dartisan make:*`, `pub:add` and `redis:install` write the imports of a registry (`bootstrap/models.dart`, `bootstrap/migrations.dart` and the others) as `dart format` lays them out, so a registry the formatter had laid out is still so after a command that adds an import to it (#569): a blank line before `// </dartisan:imports>`, which they removed; a blank line between imports of different kinds (`dart:`, `package:`, relative), which a migrations registry with the migrations of a package needs from Dart 3.13 on; and a blank line between the directive above and `// <dartisan:imports>`, which the registries of `dartisan new` and a registry file `make:*` creates now start with, and which a registry of an older `dartisan new` gets the next time an import is added to it. `pub:add` writes its entries indented, so its registries are formatted with `--no-get` too. Not covered: a registry with Windows line endings; an entry longer than a line, which the formatter wraps; a comment a person put between the import above and `// <dartisan:imports>`, or behind that import on its line; an import a person wrote over several lines inside the markers.
- `dartisan make:*`, `pub:add` and `redis:install` keep the imports in the imports region of a registry (`bootstrap/commands.dart`, `bootstrap/migrations.dart` and the others) in the order the `directives_ordering` lint asks for, where they sorted the lines as text (#575): the imports of `dart:`, then of `package:`, then the relative ones, then the exports in the same three sections, each section by URI and a blank line between two sections. A relative import an application keeps in the region was put above the `package:` imports when its name sorts before `package:` as text (`import 'job_sources.dart';`), so an application with the lint on failed `dart analyze --fatal-infos` after each command. A comment or `// ignore:` line stays above the import it stood above (it was sorted to the top, away from its import, and one that stood there twice was kept once), a directive wrapped over several lines stays whole (its second line was sorted as a line of its own), and lines after the last directive stay last. A registry an earlier command sorted as text is put in order by the next command that adds an import to it. The import a registry has above the region (`import 'package:dartisan_cli/dartisan_cli.dart';` in `bootstrap/commands.dart`) is not part of the region and is not moved: the lint, which reads the whole file, still reports an import of the region that sorts before it.

### Added

- `daravel_redis`: `RedisClient.command` and `RedisConnection.send` take `undo:`, a function (`RedisUndo`) that is given how long the command has waited and returns a command the server is to run after the one sent, behind the commands written before the close, when a timeout or `close()` closes the connection before its reply has come. It is not sent for a command that was not written yet, nor when the connection ended another way (the server closed it, the socket failed, a reply could not be read) or the function throws, and a blocking command, a command a cluster splits over several nodes and one a cluster node answers with `ASK` take none. `RedisConnection.undoCloseTimeout` (1 s) is how long such a close waits for the server to close its side.

### Changed

- `daravel_redis`: closing a connection on which a command sent with `undo:` still waits for its reply (only `RedisStore.acquireLock` sends one) ends the writing side first and reads what the server still sends until the server closes its side, for at most one second, where it destroyed the socket at once; a connection without such a command is closed as before.

**Upgrading can change what an application sees:**

- New public name in `package:daravel_redis`: `RedisUndo`. A library that gets a `RedisUndo` from another package too, with both imported without a prefix, must hide one of the two to use the name.

## 1.27.14

A patch: fixes for three things any client can send, and one new exception
class. Upgrade an application that is reachable from the internet: a
client that disconnects in the middle of its request body, a number such
as `NaN` in a query string and bytes that are not UTF-8 no longer end as
unhandled exceptions answered with a 500. See the notes under Changed for
what code that caught the `dart:io` error of a body read receives instead.

### Fixed

- A client that disconnects in the middle of its request body is no longer reported as an unhandled exception and logged as an error: the exception handler logs `ClientDisconnectedException` once at info level (without the query string), and a reporter that skips an `HttpException` below 500 skips it too (#561).
- `request.queryInt()`, `integer()` and `input<int>()` give the fallback for `NaN`, `Infinity` and a number that overflows to one (`1e999`), as for any other text that is not a number, instead of answering 500 (#562).
- Bytes that are not UTF-8 in a query string (`?q=%FF`), a form body or a text body are read with U+FFFD in their place, as a multipart field already was, instead of answering 500 (#563); `request.query` and `queryMulti` read them the same way. In a route parameter the segment is kept as it was sent, a multipart `filename*` that is not UTF-8 is left out (the part is then a file under its `filename`, or a field when it has none), and a signed URL with such a query is not valid: none of them answers 500 any more.
- A form body whose value holds a character that is not percent-encoded (`name=café`, as `curl -d` sends it) keeps the pair; it was dropped.

### Added

- `ClientDisconnectedException` (an `HttpException`, status 499): what reading a request body throws when the client closes its connection, or the connection fails, before the body has arrived; its `cause` is what `dart:io` reported.

### Changed

- Reading a request body no longer throws the `HttpException` of `dart:io`, wherever the body is read (`request.all()`, `validate()`, `bytes()`, `bodyStream()`, a multipart upload, `UpstreamProxy.forward`). For a client that went away it throws `ClientDisconnectedException` (499); for a chunked body that cannot be parsed (a chunk size that is not hexadecimal, a chunk longer than its size) it throws `BadRequestHttpException` (400, "Malformed request body."). The exception handler, the reporters and the access log see that 499 or 400. Until now they saw an unhandled exception, logged as an error, and a 500; for a multipart upload a 400 ("Unexpected end of multipart body."); in `UpstreamProxy.forward` a 502 with an error log. In both cases the client receives no response, as before: it is gone, or `dart:io` has closed its connection.
- `request.query` and `request.queryMulti` decode the query string as `queryInput` does; for a well-formed query they give what `Uri.queryParameters` and `Uri.queryParametersAll` give.

**Upgrading can change what an application sees:**

- New public name: `ClientDisconnectedException`. Code that caught the `HttpException` or another `IOException` of `dart:io` around `request.bytes()`, `bodyStream()` or a body parser, and a reporter that looked for it, no longer receive it: for a client that disconnected they receive `ClientDisconnectedException`, with the `dart:io` error as its `cause`; for a chunked body that cannot be parsed they receive `BadRequestHttpException`, without the `dart:io` error.

## 1.27.13

A patch: two fixes, no new API. Upgrade an application that sets model
attributes from JSON or request input on MySQL or MariaDB: a date cast now
stores an ISO-8601 date string in the column's format instead of handing
it to the database as it was given. See the note under Changed for what an
upgrade can change in stored values.

### Fixed

- `Cast.dateTime` and `Cast.date` write a date string in the column's format, as Laravel's `setAttribute` does for a date attribute, where they wrote the string as it was given: the ISO-8601 string `Model.toJson` gives (`2024-01-03T17:15:24.000000Z`), which MySQL and MariaDB in strict mode refuse (error 1292) and SQLite stored as text, is stored as `2024-01-03 17:15:24`, and `Cast.date` stores `2024-01-03` (Laravel stores the time of the string with it, and `00:00:00` for a string that is a date alone). `Cast.dateTimeFormat` stores as `Cast.dateTime` does (Laravel's `datetime:<format>` cast writes a string as given). A string with an offset is converted to UTC and a fraction of a second is dropped, as for a `DateTime`. Read are a date, or a date and a time, in ISO-8601 or SQL form, with a fraction of up to nine digits and, after a time, `Z` or an offset of up to fourteen hours (`+07:00`, `+0700`), in the years 1 to 9999.
- A `QueryException`, or `UniqueConstraintViolationException`, for a statement the driver failed without a stack trace is thrown with the stack trace of the call that ran the query and the callers awaiting it, where it was thrown with an empty one. The MySQL and MariaDB driver fails a statement the server refuses that way, so an error report said which SQL failed but not which code ran it. A stack trace the driver does give is kept as before. As in any asynchronous trace, a caller that hands the future on without awaiting it is not listed, and in a zone that wraps callbacks the trace ends at the framework's call.

### Changed

**Upgrading can change what an application sees:**

- A model attribute with a date cast that is given a date string now stores `Y-m-d H:i:s` (or `Y-m-d`) in UTC, without a fraction of a second: a row that holds one loses it when the same string is set again. A string that is not such a date, or names no real date (`tomorrow`, `2024-02-30`, `20240103`, a Unix timestamp as text, an offset such as `+99:99`), is written as before, as it is: the database refuses or stores it. Laravel keeps the time of a string with an offset as written; Daravel converts it to UTC. `ModelQuery.update(values)` does not apply casts, as in Laravel: validate the request, or update the model instance.

## 1.27.12

A patch: one fix and one warning. Upgrade every application that registers
more than one guard: each token and JWT guard now answers only from the
token it authenticated itself, and a guard given another user no longer
keeps the token of the user before. A guard registered under another name,
or under a name already taken, is warned about here and refused in Daravel
1.28.0. See the upgrade notes.

### Security

- In an application with several guards, a token guard or a JWT guard asked on a request another guard authenticated answered `currentAccessToken()`, `tokenCan`, `revokeCurrent`, `claims()` and `invalidate()` from that other guard's token; each guard now keeps the token it authenticated with under its own name and answers from that token only, and a guard given another user (`setUser`, `Auth.once`, `Auth.onceUsingId`) no longer keeps the token of the user before.

### Fixed

- Each guard keeps the token it authenticated a request with, under the guard's name, and answers only from a token it authenticated itself: `TokenGuard.currentAccessToken()`, `tokenCan` and `revokeCurrent` read the personal access token their own guard authenticated with, and `JwtGuard.claims()` and `invalidate()` the claims of the JWT their own guard verified. Asked on a request, a guard authenticates what the request carries for it, whichever guard authenticated the request: a guard that accepts no credential of the request answers as for a guest (`currentAccessToken()` and `claims()` are `null`, `tokenCan` is `false`, `revokeCurrent` and `invalidate()` revoke nothing), whatever token another guard (a token guard, a JWT guard, the session guard, a guard of the application) authenticated the request with and whichever guard is the request's active one, and guards that accept one each keep their own token. `forgetUser()` of a guard, and so `revokeCurrent`, `invalidate()` and the session guard's `logout()`, forgets that guard's token only.
- A guard's token stays with the user it authenticated: `setUser` of a guard built on `RequestGuard`, and so `Auth.setUser`, `Auth.once`, `Auth.onceUsingId` and the session guard's `login`, forgets that guard's token, and the value assigned to the deprecated `AuthState.token`, when the guard held another user, so `currentAccessToken()` and `claims()` are `null`, `tokenCan` is `false`, and `revokeCurrent` and `invalidate()` revoke nothing for the new user; two users are the same only when they are one object, or are of one runtime type with equal `authIdentifier`s (a model without a primary key is the same user as itself only, and `setUser` does not read its id), the same user again keeps the token, the tokens of other guards stay, and a user set while the guard is still resolving the request's credentials stays, without the token resolved for another user. A guard that asks a guard of its own name inside its resolve (one that wraps another) answers what it decides itself, nobody or another user, also when the guard it asked authenticated the request, and then without the token that guard kept; a token it keeps itself is the token of the user it answers, unless `setUser` replaced a user after it and forgot the token, or a guard it asked and did not wait for kept one of its own afterwards. A user set on the guard (`setUser`) by code running beside the resolve stays in place of the answer, for as long as the guard holds that very object. A guard asked inside such a resolve and not waited for is left behind, and so is a guard that one asks: what they resolve afterwards is not kept, and they answer with what the request holds by then. Code that asks the wrapped guard directly, beside the guard that wraps it, is not held by the wrapper: the two share the user of their name.

### Changed

- `AuthManager.register`, and so `auth.token`, `auth.jwt`, `auth.viaRequest` and `auth.session` in `withAuth`, logs a warning for a guard whose `name` is not the name it is registered as (naming the guard and both names), and for a guard that takes the name of a guard registered already (naming both guards): the request keeps the user and the token of each guard under the guard's name, so two guards of one name that are both used share them, and one guard's `revokeCurrent` could delete a row of the other guard's table. Both registrations are kept as before (the second guard of a name replaces the first), and Daravel 1.28.0 refuses both with a `ConfigException`. Registering the same guard object under the same name again changes nothing, and logs nothing.

**Upgrading can change what an application sees:**

- New public names in `package:daravel`: `AuthState.tokenOf(guard)` and `AuthState.setToken(guard, token)`, and the named parameter `onWarning` of the `AuthManager` constructor, which the application fills with its logger (members of existing classes, so no top-level name is added and no import can clash). A guard of your own that keeps a token calls `AuthScope.state().setToken(name, token)` with its own `name` in `resolveUser`, and reads it with `AuthScope.state().tokenOf(name)`.
- Name the guard in ability checks: `Auth.tokenGuard('api').tokenCan('posts:read')`. Without a name, `Auth.tokenGuard()` and `Auth.jwtGuard()` are the request's active guard (the one the `auth` middleware authenticated with, or else the default guard) when it is of that kind, and otherwise the first registered guard of that kind; on a route a guard of another kind authenticated (behind `auth:web`, say), that first guard answers from whatever bearer token the request carries for it.
- Register a guard under its own `name`, and one guard to a name: an application that calls `register` with a name other than the guard's `name`, or registers a second guard under a name already taken, boots as before and finds a warning naming both in its log, and stops booting on Daravel 1.28.0 (`ConfigException`). `auth.token`, `auth.jwt`, `auth.viaRequest` and `auth.session` give the guard the name they register it as, so only two registrations of one name, or a hand-written `register(key, guard)` whose `key` is not `guard.name`, are warned about: give each guard a name of its own, and register it under that name. Until then, a guard registered under another name keeps its user and its token under its own `name`: ask the guard for its token (`currentAccessToken()`, `claims()`), because the deprecated `AuthState.token` reads the token of the active guard by the name it is registered as, and is `null` while such a guard is the request's active guard.
- `AuthState.token` is deprecated: one value cannot serve several guards. Reading it answers what was assigned to it, or else the token of the request's active guard, or, while no guard is active, the token of the only guard that holds one (`null` when several do). Assigning a value keeps it apart from every guard's token: `TokenGuard` and `JwtGuard` do not read it, so code that assigns a token there for a guard to answer from calls `setToken(name, token)` with the guard's name instead; `forgetUser()` of a guard built on `RequestGuard` (every guard of the framework and of its packages) drops the value, and that of a guard implementing `Guard` directly does not. Assigning `null` forgets the token of every guard as well: for the rest of the request a guard that has authenticated it keeps its user but answers as without a token (`tokenCan` is `false`, `revokeCurrent` and `invalidate()` revoke nothing), until its `forgetUser()` makes it authenticate again; a guard asked for the first time after the assignment authenticates with what the request carries for it, and keeps that token. To drop the token of one guard for the rest of the request, call `AuthScope.state().setToken(name, null)`; that guard's `forgetUser()` drops it too, but the guard authenticates again when it is asked next.

## 1.27.11

A patch: one fix and one warning. Upgrade every application that leaves
middleware out with `withoutMiddleware`: given an alias with parameters, it
now leaves out that entry, not every middleware of its class. A MySQL or
MariaDB session that follows the server and is not at UTC is warned about
here, and changes in Daravel 1.28.0. See the upgrade notes.

### Security

- `withoutMiddleware` with an alias that has parameters (`'can:read'`, `'auth:web'`, `'throttle:60,1'`) left out every middleware of that class, also those registered with other parameters (`'can:write'`, `'auth:api'`); it now leaves out the entries it names.

### Added

- `daravel_mysql` warns about a MySQL or MariaDB session that follows the server and is not at UTC. Daravel writes and reads every date as UTC, and the server converts a `TIMESTAMP` from the session time zone to UTC when storing it, so in a session at UTC+07:00 (a server whose `time_zone` is not UTC, with `DB_TIMEZONE` not set) each `TIMESTAMP` Daravel writes is stored seven hours before the real instant; Daravel reads its own rows back unchanged, and a client in another session time zone does not. When the pool opens and `DB_TIMEZONE` is not set, the driver reads the session's offset (`TIMESTAMPDIFF(SECOND, UTC_TIMESTAMP(), NOW())`, one statement per pool, which never fails the connection) and writes one warning to standard error when it is not zero, or to `MySqlDriver(onWarning: ...)`; with `DB_TIMEZONE` set, nothing is asked and nothing is written. `dartisan doctor` shows the offset as the notice "Database session time zone", which does not fail `doctor --production`. Nothing else changes: the session time zone is still the server's unless `DB_TIMEZONE` is set.

### Changed

- `RouteEntry.withoutMiddleware` leaves out the entries it names, as Laravel's `Router::resolveMiddleware` compares them. An alias with parameters (`'throttle:60,1'`, `'can:read'`) names the middleware of that class with those parameters, so every other parameterisation on the route or its groups (`'throttle:1,1'`, `'throttle:api'`, `'can:write'`) runs. An alias without parameters (`'throttle'`), the type argument (`.withoutMiddleware<ThrottleMiddleware>()`) or a `Type` in the list names every middleware of that class, whatever its parameters, as in Laravel 13.x (Laravel 12.x leaves out only the parameterless entry for a bare alias or a class name; Laravel 13.x and Daravel leave out the whole class). An instance names that instance, or one of its class equal to it (`==`). A group name names what each of its entries names. An alias names the class it builds, as in Laravel when two names map to one class: two aliases of one class name each other's entries (`'throttle.strict:2,1'` leaves out `'throttle:2,1'` when both build a `ThrottleMiddleware`), and a bare alias names its whole class even when it was registered as one configured instance (an `'auth.admin'` alias of `AuthenticateMiddleware(['admin'])` leaves out `'auth'` too). Parameters are compared as the alias gets them, split at the commas and trimmed (`'throttle:60, 1'` is `'throttle:60,1'`, where Laravel compares the spelling); a type names its own class, not the classes that extend it (Laravel's class name names those too); a closure (`FunctionalMiddleware`) is named by itself, by its alias only when the alias hands out that same closure object, and every closure by `.withoutMiddleware<FunctionalMiddleware>()`; an entry left out stays out whenever `.middleware([...])` adds it. An alias or group that is not registered, and an alias whose factory builds nothing from what it is given (`'can'` without an ability), are refused when the routes compile. When the factory of an alias refuses with an `ArgumentError`, the error names the route, the alias and the forms that work (`.withoutMiddleware<AuthorizeMiddleware>()` for every `can`, `'can:ability'` for one); any other error, and an error from a member of a group name, passes through as the factory threw it.
- `dartisan route:list` (the table and `--json`), the routes of `dartisan mcp:serve` and `dartisan daragic:export` list the middleware that run on a route (`RouteEntry.activeMiddlewareEntries`): what `withoutMiddleware` leaves out is not listed, and a middleware group that loses an entry is written out as the entries it keeps. A route that leaves nothing out is listed as it is registered, and `RouteEntry.middlewareEntries` stays the list as registered.
- The OpenAPI document (`dartisan openapi:generate`, `/docs/api`) and `dartisan client:flutter` read `auth`, `can:` and `throttle` from `RouteEntry.runningMiddlewareEntries`: one entry for each middleware that runs, with every middleware group written out, also a group inside a group, recorded when the routes compile. A route whose group brings in `auth` is documented with bearer security and a 401, and its client operation as needing a token, whether it keeps the whole group or leaves part of it out; building the documents calls no middleware factory. The middleware are recognised by their alias as written (`auth`, `auth:<guard>`, `can:<ability>`, an alias that starts with `throttle`): a middleware instance, an alias registered under another name and a closure add nothing.

**Upgrading can change what an application sees:**

- New public names in `package:daravel_mysql`, all members of `MySqlDriver`: the constructor parameter `onWarning`, and the static `sessionOffsetQuery`, `sessionOffsetOf`, `offsetText`, `sessionOffsetWarning` and `warnOfSessionOffset`; in `package:dartisan_cli`, the function `mysqlSessionTimeZoneCheck`.
- An application on MySQL or MariaDB that sees the warning (on standard error, each time a pool opens: every isolate and every `dartisan` command): read "Session time zone" in the database guide. A new database takes `DB_TIMEZONE=+00:00`; a database that already holds rows needs its `TIMESTAMP` columns corrected once before that setting, because the rows written so far keep their shift; and a Laravel application sharing the database needs the matching `'timezone'` on its connection. Daravel 1.28.0 sets the session to `+00:00` when `DB_TIMEZONE` is not set, so decide before that upgrade: correct the rows, or set `DB_TIMEZONE` to the time zone the session has now (what `SELECT @@session.time_zone` answers the application's database user) to keep today's behaviour, which also ends the warning.
- An alias with parameters names only the entries with those parameters, and a group name's entries with parameters each name themselves only. Before, naming one of them (`'auth:web'`, `'throttle:60,1'`, `'can:read'`), an instance or a group took every middleware of the same class off the route; those now run, so a route that relied on that can start answering 401, 403 or 429. To leave out every parameterisation, name the alias without parameters (`'throttle'`) or the type (`.withoutMiddleware<AuthorizeMiddleware>()`, the form for `can`, whose alias needs an ability). An instance names itself and its equals (`==`), not every middleware of its class. `dartisan route:list` shows what runs on each route.
- The OpenAPI document (`/docs/api`, `dartisan openapi:generate`) and the client of `dartisan client:flutter` describe an `auth`, `can:` or `throttle` that a middleware group brings in: such routes get bearer security and their error responses, and their client operations say they need a token.
- New public names, all members of existing classes (no top-level name is added and no import can clash): `RouteEntry.activeMiddlewareEntries`, `RouteEntry.runningMiddlewareEntries` and `MiddlewareRegistry.expand`.

## 1.27.10

A patch: fixes only. Upgrade every application whose models use global
scopes or soft deletes: a model's global scopes and its soft delete
constraint now hold for every condition of its queries, also for
conditions joined with `OR`, and the trash flags apply to the whole query.
The SQL of such queries changes; see the upgrade notes.

### Security

- A model's global scopes and soft delete constraint now hold for queries whose conditions use `OR`, and the trash flags (`onlyTrashed()`, `withoutTrashed()`, `withTrashed()`) apply to the whole query.

### Fixed

- Global scopes, named global scopes and the soft delete constraint hold for every condition of a model query, except an `OR` written inside raw SQL (`whereRaw`), which the query cannot see: write it in parentheses. Each scope is applied as Laravel's `Builder::applyScopes` applies it, through `callScope`: the query's own conditions are put in parentheses when they hold an `OR` and the scope is `AND`-ed to all of them (`where(a).orWhere(b)` on a model with a global scope `s` and soft deletes reads `(a OR b) AND s AND deleted_at IS NULL`). This holds for every read (`get`, `first`, `count`, `paginate`, `chunk`, `chunkById`, `lazy`, `cursorPaginate`, eager loads, `relatedQuery`) and every write through the query (`update`, `delete`, `forceDelete`, `restore`, `increment`, `decrement`). A global scope that holds an `OR` itself is put in parentheses too.
- Local scopes (`scope('name')`) and the constraints of `whereHas`, `orWhereHas`, `whereDoesntHave`, `orWhereDoesntHave`, nested `whereHas('a.b')`, `whereHasMorph` and `withCount` / `withSum` / `withAvg` / `withMin` / `withMax` / `withExists` are grouped the same way, so the correlation with the parent row and the related model's scopes hold for every branch of the constraint, except an `OR` inside raw SQL in the constraint (write it in parentheses): `whereHas('posts', (q) => q.where(a).orWhere(b))` reads `EXISTS (... WHERE posts.user_id = users.id AND (a OR b) AND <scopes of Post>)`. A constraint or a global scope that starts with `orWhere` is joined with `AND` all the same.
- A scope that calls another scope (a global scope ending in a local scope, a `whereHas` constraint calling `scope(...)`) is grouped as a whole: each scope runs on an empty condition list, and its conditions are added as one group after the query's. A scope that adds no condition leaves the query's conditions as they are, and when a local scope throws, the query gets back the where conditions, the global scope and trash settings, the eager loads and the aggregates it had before; anything else the scope did to it (an order, a join, a limit) stays.
- The trash flags have Laravel's effect: `onlyTrashed()` adds `deleted_at IS NOT NULL` and `withoutTrashed()` adds `deleted_at IS NULL`, and neither is dropped by a later `withTrashed()`, `withoutGlobalScopes()` or `forceDelete()`, which drop only the default `deleted_at IS NULL`. `onlyTrashed().forceDelete()` and `onlyTrashed().withTrashed()` reach soft deleted rows only, `withoutGlobalScopes().withoutTrashed()` live rows only, and `onlyTrashed().withoutTrashed()` no row. `restore()` writes only soft deleted rows.
- Running a model query no longer adds its scopes to it: they are applied to a copy, so a query extended after it ran gives the SQL of a fresh query with the same calls, and `forceDelete()` and `restore()` leave the query's trash flags as they were. The conditions of `onlyTrashed()` and `withoutTrashed()` hold for the whole query whatever the call order.
- `chunkById()` and `cursorPaginate()` put the query's conditions in parentheses when they hold an `OR` before adding the key or cursor bound, so every page continues after the previous one: `(a OR b) AND id > ?`. An `OR` inside `whereRaw` text is not seen there either.

### Changed

**Upgrading can change what an application sees:**

- The SQL of a model query whose conditions hold an `OR` changes when the model has a global scope or soft deletes, or when the `OR` is in a local scope or in a `whereHas` / `withCount` constraint: Daravel now writes the parentheses Laravel writes, except the differences below. A test that compares `toSql()` text or the rows of such a query needs updating.
- Global scopes now run on every execution of a query, each time against a fresh copy of it: a scope with side effects runs once per run, and what it adds (`with_`, `withCount`, `orderBy`) applies to that run only, not to the query object it was given. A scope runs on an empty condition list, so it can no longer read or remove the conditions written before it: one that removes a condition (`wheres.removeLast()`) now throws.
- A query that combines trash flags reads and writes what Laravel's does: after `onlyTrashed()`, a later `withTrashed()` no longer brings back live rows; after `withoutTrashed()`, `withoutGlobalScopes()` no longer brings back soft deleted rows; `onlyTrashed().withoutTrashed()` matches no row.
- Differences from Laravel that are kept: `forceDelete()` on a query still applies the model's global scopes (Laravel's builder `forceDelete` leaves them out); `restore()` writes only soft deleted rows (Laravel's is `withTrashed()` and an update of every matching row); the conditions of `onlyTrashed()` and `withoutTrashed()` constrain the whole query whatever the call order (Laravel adds them where they are called); a scope called inside another scope is grouped as a whole, and a global scope or a `whereHas` / `withCount` / `whereHasMorph` constraint that starts with `orWhere` is joined with `AND` (Laravel joins it with `OR`). A local scope that starts with `orWhere` is joined with `OR`, as in Laravel. `chunkById()` and `cursorPaginate()` also put conditions holding an `OR` in parentheses on a query without scopes, where Laravel adds the bound after them as they are.

## 1.27.9

A patch: one fix, with the API it needs. Upgrade every application
served by Daravel's HTTP server: the server now keeps serving when a
response cannot be written whole or when an error reaches no request,
and logs and counts both. A request line whose method is `HEAD` in
another spelling (`head`, `Head`) is now a `GET`, answered with its body.

### Security

- The HTTP server keeps serving when a response cannot be written whole or when an error reaches no request: each failed write and each such error is logged and counted (`ServerEngine.writeFailures`, `ServerEngine.uncaughtErrors`).

### Fixed

- A response that cannot be written whole (a stream that does not match its declared length, a source that fails, a response that cannot be ended) is a failed write of its request: logged once as `Failed to write response` with the type of the error and the first line of its text (200 characters at most, without what `dart:io` quotes of the response in it and without a URL), counted in `ServerEngine.writeFailures` and `http_response_write_failures_total{worker}`, its request terminated as any other, and its connection closed.

### Changed

- The method of a request decides whether its response has a body as the socket does: only a request line that says exactly `HEAD` is a `HEAD` request, answered with the headers of the `GET` and no body. Any other spelling of it (`head`, `Head`) is a `GET`: routed and answered as one, with its body, and `Request.method` and `Request.originalMethod` say `GET`; other methods are upper-cased as `get` is. A request that only `Request.overrideMethod` makes a `HEAD` keeps its body.
- An error nothing in the server caught is logged at `error` (`Uncaught error in the server's zone`, with its stack trace; at most one line a second, which says how many more came since the last one), counted in `ServerEngine.uncaughtErrors` and `http_server_uncaught_errors_total{worker}`, and the server goes on serving, in every worker isolate. An `OutOfMemoryError` or a `StackOverflowError` is counted and handed on to the zone around the server's, where it ends the isolate: its text is then on the error output, and its line is in the log when the isolate lives long enough to write it. A request reports its own errors (`Uncaught asynchronous error in request`), and a failure to bind is thrown by `serve()`.

**Upgrading can change what an application sees:**

- New public names: `ServerEngine.writeFailures` and `ServerEngine.uncaughtErrors`, the optional constructor parameters and fields `ServerEngine.onWriteFailure` and `ServerEngine.onUncaughtError`, and, for tests, `ServerEngine.zone`, `ServerEngine.writeFailureText` and `ServerEngine.writeFailureTextLength`.
- New public name: the optional named parameter `sinkZone` of `Response.writeTo`.
- New public names: `AppMetrics.writeFailures`, `AppMetrics.uncaughtErrors`, `AppMetrics.recordWriteFailure` and `AppMetrics.recordUncaughtError`, and the metrics `http_response_write_failures_total{worker}` and `http_server_uncaught_errors_total{worker}`.

## 1.27.8

A patch: fixes only, with the API they need. Upgrade every application
that sets `HTTP_MAX_BODY` or gives a route a `.bodyLimit`, that validates
with `distinct:strict` or `distinct:ignore_case`, that runs scheduled
tasks, that retries or forgets failed jobs by UUID, or that sets
`HTTP_MAX_QUEUE_DELAY`. `BodyLimitsMiddleware` now only lowers the body
limit: a limit of the middleware above `HTTP_MAX_BODY` no longer applies.

### Security

- `BodyLimitsMiddleware` replaced the body limit a request arrived with by its content-type limit, so an `HTTP_MAX_BODY` below 1 MiB was raised to 1 MiB for JSON and form bodies, and one below 50 MiB to 50 MiB for every other body (with `HTTP_MAX_BODY=65536` a JSON body of 150 000 bytes was accepted). The middleware now only lowers the limit.

### Fixed

- `distinct:ignore_case` was read as `distinct`: it ignored its parameter, so `"a"` beside `"A"` passed. It now compares as Laravel 12.x `validateDistinct` does (`preg_grep('/^'.preg_quote($value, '/').'$/iu', $data)`): each value is written as PHP writes it in a string (a float as `(string) $float` with `precision` 14: `0.1 + 0.2` is `"0.3"`, `1e20` is `"1.0E+20"`) and the strings are compared with simple Unicode case folding. Items are grouped as before, and the work stays linear in the size of the input.
- `distinct:strict` was read as `distinct`: it ignored its parameter. It now compares values by PHP's `===`, as Laravel 12.x `validateDistinct` does (`in_array($value, array_values($data), in_array('strict', $parameters))`): `1`, `1.0`, `"1"` and `true` are four different values, `-0.0` equals `0.0`, `NaN` equals nothing, a list equals a map with the same keys in the same order, and any other object equals only itself, however deep it sits in the compared values. Any other parameter is still ignored, and `STRICT` is not `strict`. Items are grouped as before, and the work stays linear in the size of the input.
- With `HTTP_MAX_QUEUE_DELAY` set, each HTTP isolate woke 200 times a second while idle to measure event-loop lag. The timer now runs only while requests are being handled and for one second after the last one.
- `distinct:strict` and `distinct:ignore_case` no longer overflow the stack on a value nested thousands of levels deep or on a list or map that contains itself. A list or map nested deeper than 512 levels, or one that contains itself, equals only itself.
- `DatabaseFailedJobProvider.find` and `forget` (`queue:retry`, `queue:forget`) compared any value with the integer `id` column as well as with `uuid`. A UUID starting with digits (`123abc00-…`) then failed with a database error on PostgreSQL and, on MySQL and MariaDB, found or deleted the failed job whose id is its leading digits. A value is now compared with `id` only when it is a row id (an `int`, or text an `int` writes back exactly: `'123'`, not `'0123'` or `'+123'`), and with `uuid` always, as Laravel's `DatabaseUuidFailedJobProvider` does.
- Scheduled tasks ran in one scope for the life of the scheduler, so what one task left in it (context and hidden context, log context, the locale, the authenticated user and the gate, scoped instances) was still there for the next task and for the jobs it dispatched. Each task execution now runs in its own scope, like a request or a queued job: its starting and finished events, its hooks and its action share that scope. Filters and the overlap and single-server locks still run in the scheduler's scope.
- With `BodyLimitsMiddleware` as global middleware, a route's `.bodyLimit(n)` above the content-type limit did not apply to a body sent with a `Content-Length`: the middleware answered `413` before the route was known. The route's limit now decides: the body is served within it and answered `413` above it. A form on a path where `_method` is read is read for it when a route on that path allows the declared length.

### Changed

**Upgrading can change what an application sees:**

- `distinct:strict` now compares values by `===`, where it was read as plain `distinct` (the values' text). A request that passed `distinct:strict` with values equal only by their text validates differently: `1` beside `"1"` was a duplicate (the text `1` twice) and now passes. `1.0` beside `1` was distinct (the texts `1.0` and `1`) and stays distinct. A file or other object is a duplicate only of itself. `distinct` without a parameter compares the text as before.
- New public name: `Rules.distinct({bool strict})` (the new named parameter `strict`, default `false`) and `DistinctRule.strict` (a field of the rule).
- `distinct:ignore_case` now compares as Laravel 12.x does, where it was read as plain `distinct`. A request that passed `distinct:ignore_case` with values equal only ignoring case now fails: `"a"` beside `"A"`, `"é"` beside `"É"` (simple Unicode case folding, Unicode 15.0.0, as PHP's `/iu`). Values PHP writes as the same string are duplicates too: `1`, `"1"`, `1.0` and `true` are all `"1"`; `false` and `null` are `""`. `"ß"` is not `"SS"` (simple folding). A list or a map is a duplicate only of an equal list or map (a list equals a map with the same keys in the same order), a file only of itself, and none of them of a string. Here Daravel differs from Laravel on purpose: Laravel 12.x raises a `TypeError` when an item is an array (`preg_quote` takes a string), and Daravel compares the item instead. `ignore_case` wins over `strict` whenever both are given, as in Laravel. Known limit: PCRE's `$` also matches before a final newline (`"a"` against `"a\n"`), which is not imitated.
- New public name: `Rules.distinct({bool strict, bool ignoreCase})` (the new named parameter `ignoreCase`, default `false`) and `DistinctRule.ignoreCase` (a field of the rule).
- With `HTTP_MAX_QUEUE_DELAY` set, work that blocks the event loop while no request is in flight and the lag timer is stopped (a scheduled task, a WebSocket handler) is no longer counted as queue delay for the first requests after it: lag is measured again from the first request on.
- New public name: `ServerEngine.lagTimerActive` and `ServerEngine.lagIdleStop`.
- New public name: `DistinctRule.distinctKeyDepth`.
- Each scheduled task execution runs in its own scope (see Fixed). A task that relied on what an earlier task left in the scope (context, log context, the locale, the authenticated user, scoped instances) no longer sees it, and neither does it see what the code that started the scheduler (`app.run`, a test) or a filter (`when`, `skip`) put in theirs. A callback the task registers for the commit of a transaction opened outside the scheduler runs after the task's scope is gone. A disposer of the task's scope (`Scope.onDispose`) that throws is logged and reported as the task's error (`TaskRunResult.error`); the other tasks still run.
- New public name: `Scheduler.container` (and the constructor parameter).
- `BodyLimitsMiddleware` only lowers the body limit a request arrived with (`HTTP_MAX_BODY`, 50 MiB when unset; the test client and `Request.fake` start at 50 MiB too): the smaller of the two applies. An application whose `BodyLimitsMiddleware(other: ...)` (or `json:`, `form:`) is larger than `HTTP_MAX_BODY` is now held to `HTTP_MAX_BODY`: bodies between the two were accepted and are answered `413`. Raise `HTTP_MAX_BODY`, or set `.bodyLimit(n)` on the upload route: a route's `.bodyLimit(n)` replaces both limits and may be larger than `HTTP_MAX_BODY`. An application that set `HTTP_MAX_BODY` below 1 MiB and relied on JSON or form bodies up to 1 MiB passing must raise `HTTP_MAX_BODY`.
- With `BodyLimitsMiddleware` as global middleware, a declared `Content-Length` over the limit is answered `413` after the route is looked up and the global middleware after `BodyLimitsMiddleware` has run, where it was answered before them. The answer is the same, and it still comes before the route's middleware and handler, the 404, the 405, the `OPTIONS` answer and `withUpstream`. A route whose `.bodyLimit(n)` allows the declared length is served. A global middleware of the application's own that reads the body before routing reads it under the lowered limit, so a route's larger `.bodyLimit(n)` does not apply to its read (the same holds, as before, for a form sent without a `Content-Length` to a path where `_method` is read).

## 1.27.7

A patch: fixes only, with the API they need. Upgrade every application
that validates nested input or uses `distinct`, that accepts personal
access tokens or JWTs, that exposes `/up/ready`, or that writes headers or
other secrets into its logs. Query strings and URL-encoded forms are now
limited to 1 000 pairs by default (`HTTP_MAX_INPUT_VARS`).

### Security

- A personal access token whose `abilities` column is `NULL`, empty or not a JSON list of strings has no ability (`PersonalAccessToken.abilitiesOf`), where `NULL` or an empty value read as every ability (`["*"]`); elements that are not strings are left out, and a row with a `NULL` name, owner type or hash reads without an error. Daravel and Sanctum always write a JSON list (`["*"]` for every ability).
- `JwtGuard.invalidate(token)` verifies the token's signature against the key ring before revoking its `jti` (an expired but signed token may still be revoked; `JwtCodec.verify(token, checkTimes: false)`), and throws `JwtException` for a `jti` that is not a string or an `exp` no date holds. Before, it read the `jti` of the token unverified, so a forged token could revoke someone else's.
- `/up/ready` answered anyone with a failing check's error text, also without `APP_DEBUG` (a connection URL with its password, a host); the body now leaves it out unless `APP_DEBUG` is on.
- Log redaction looked only into maps with `String` keys and lists, and matched keys by lower case only: a secret under `X-API-Key`, in a map of another key type, in a set or in a `Headers` object (`authorization`, `cookie`) was written as it was. Every map, iterable and `Loggable` (`Headers` is one) is redacted now, keys matched whatever their case and `-`/`_`. Redaction never throws and always ends: past 32 levels it writes `[DEPTH]`, past 10 000 values per record `[TRUNCATED]` (an endless iterable, a structure that holds itself), and a value whose iteration or key fails `[UNLOGGABLE: <type>]`.
- The number of query and URL-encoded form pairs was not bounded, so one request could build nested input from hundreds of thousands of pairs (a form up to the 50 MiB body limit). They are now bounded (`HTTP_MAX_INPUT_VARS`, 1 000 by default, each source counted on its own) before any nested input is built; a form body is counted on its bytes, before it is decoded, and the query once per request.
- `validated()` read a map key from the client as a list index when it looked like a number. `{"items": {"20000000": "a"}}` (or the form `items[20000000]=a`) against `items.*` built a list of 20 000 001 entries. Each level of `validated()` now has the shape it has in the input: a map stays a map with its keys as sent, a list stays a list, and no key decides the length of a list.
- An empty key was dropped from the paths the validator builds. `{"": {"role": "admin"}}` passed `*.role` against `in:user` without the rule running. An empty key is now an empty segment, as Laravel's `Arr::dot` writes it: the error is reported under `.role`.
- `distinct` compared values only when their parent was a list, found from the attribute's depth. Duplicates in a JSON object (`{"items": {"a": {"id": 1}, "b": {"id": 1}}}`), in a form with sparse or out-of-order indexes (`items[1][id]=7&items[3][id]=7`), under `a.b.*` and under `*.id` passed, and so did duplicates in a list at the third level or under a field after a wildcard (`items.*.tags.*`, `org.*.teams.*.tags.*`, `a.*.b.id`), which were never compared. `distinct` now compares every value its pattern matches, whatever holds them: with one `*`, all of them, as Laravel does; with more, the values that share every `*` but the last (the items of one parent). A value under an empty key is compared with the others, and theirs not with it, as in Laravel.

### Fixed

- A JWT whose `kid`, `jti` or `iss` is not a string, or whose `exp`, `nbf` or `iat` no date holds (`1e308`), is refused with `JwtException` (a `401`) instead of a type error (a `500`); the `JwtClaims` getters return null for such values and never throw.
- A database connection that failed to open while several requests waited for it reached only the request that opened it: the others, waiting on the same open from their own request, never got the error and hung until their request timeout. Every request waiting for that connection now gets the error.
- A list index is read only in its canonical form, in every lookup, in `validated()` and in `exclude`: `items.-1.*` no longer fails with a `500`, and `items.01.name` (or `items.+1.name`) names the key `01`, as in PHP, not the element at index 1.

### Changed

**Upgrading can change what an application sees:**

- A personal access token whose `abilities` column is `NULL` or empty, which only another writer than Daravel or Sanctum could have left, now has no ability instead of every one. Find such tokens with `SELECT id, name FROM personal_access_tokens WHERE abilities IS NULL OR abilities = ''`; give them `["*"]` (`UPDATE personal_access_tokens SET abilities = '["*"]' WHERE abilities IS NULL OR abilities = ''`) if they should keep every ability, or revoke them. Sanctum itself fails on such a row (its `PersonalAccessToken::can` reads the column as a JSON list).
- A JWT whose `kid`, `jti` or `iss` is not a string, or whose time claim no date holds, is now refused with a `401` instead of failing with a `500`.
- New public name: `PersonalAccessToken.abilitiesOf` (a static method; an application extending `PersonalAccessToken` with a member of that name gets a conflict).
- Without `APP_DEBUG`, a failing check of `/up/ready` no longer puts its error text in the body (only its name, `ok` and time); the error is logged as a warning, at most once a second per worker. A monitor that read the error from the body reads the log instead.
- Log redaction matches more keys by default (`passwd`, `pwd`, `bearer`, `apikey`, `jwt`, `session_id`, `private_key`, `credentials`, `dsn`) and matches keys whatever their case and `-`/`_` (`X-Api-Key` matches `api_key`), so more context values are written as `[REDACTED]`.
- New public name: `Loggable` (in `package:daravel` and `package:daravel/foundation.dart`), the interface `Headers` now implements so that the logger redacts it. An application class or import of that name gives an ambiguous-import error; `hide` it or rename yours.
- Query strings and URL-encoded forms with more than 1,000 nonempty pairs now return `400` when read instead of accepting all input. Set `HTTP_MAX_INPUT_VARS` to a limit appropriate for the application, or `0` for none (a negative value is an error at boot); PHP instead warns and truncates excess input. Multipart keeps its own part limit.
- New public names: `Request.maxInputVars` (`int?`, `null` for no limit), `Request.defaultMaxInputVars`, `Request.maxInputVarsFromEnv`, `HttpKernel.maxInputVars`, and an optional `maxInputVars` on `parseQueryString`, which sets no limit unless given (a query string an application builds or parses itself is not limited).
- New public name: `LaravelContract.emptyKeyErrorKey` (in `package:daravel_test`).
- On 1.27.x a query string is bounded only by its number of pairs and by the HTTP server's own request-line limit: one pair with a very long value is still parsed in time proportional to its length.
- `validated()` keeps a JSON object as a map also when its keys are numbers: `{"items": {"0": "a", "1": "b"}}` used to come out as the list `["a", "b"]` and now comes out as that map. JSON lists are unchanged. Form fields keep the shape the form parser gives them: `items[0]`, `items[1]`, ... in order are a list, as before; sparse or out-of-order indexes (`items[1]` alone, `items[]` with `items[3]`) are a map, which `validated()` used to turn into a list padded with `null`s under a wildcard rule (`items.*.name`) and now keeps as that map, so `list()` throws for it: give the field the `list` rule to answer `422`. Under an `array` rule, `ValidatedData.list()` still reads a map keyed `"0"`, `"1"`, ... in order as a list; any other map throws a `StateError` (a `500`), so give the field the `list` rule to answer `422` (it takes only a list).
- `distinct` now answers `422` for duplicates it used to pass without comparing them: values in a JSON object or a sparse form, under a fixed level before the wildcard (`a.b.*`), under a top-level wildcard (`*.id`), and in a list at the third level or under a field after a wildcard (`items.*.tags.*`, `org.*.teams.*.tags.*`, `a.*.b.id`). Only `items.*` and `items.*.id` over a list, and `a.*.items.*.id` within one parent, are compared as before, with one exception: `distinct` no longer counts an item that lacks the field, so `[{}, {"id": null}]` against `items.*.id` passes where it failed (the missing `id` was read as `null`), as in Laravel. With two or more wildcards (`a.*.items.*.id`), the same value under two different parents still passes in 1.27.x.

## 1.27.6

A patch: fixes only, with the API two of them need. Upgrade every
application that reads `.xlsx` files it receives (`daravel_excel`), every
application that takes Midtrans, Stripe or Xendit payments
(`daravel_payments`), and every application that serves WebSockets or
relies on form method overrides. Run applications behind a reverse proxy
that buffers responses (nginx's default, `proxy_buffering on`); a limit on
clients that stop reading comes in Daravel 1.28.0.

### Security

- `daravel_excel` took a cell reference past `XFD`, the last of
  the 16 384 columns a worksheet holds, at its word and padded the row with
  an empty cell for every column before it: a 786-byte `.xlsx` with a cell
  at `ZZZZZ1` became a row of 12 356 630 cells (225 MiB), and one at
  `ZZZZZZ1` did not finish. `columnIndex` now refuses a column past `XFD`
  with a `FormatException`, and so does a row of cells without references
  that runs past it, so reading such a file fails at once in bounded
  memory. A cell is written at its column, as PhpSpreadsheet writes a cell
  by its coordinate: a reference given again, or going back, sets that cell
  again (the last one wins), where 300 000 cells at `A1` used to make a row
  of 300 000 cells and `B1` then `A1` put A1 in column C. A cell reference
  is letters then digits (`""`, `1A1` and `12A34B5` are a
  `FormatException`), and `columnIndex('')` throws instead of answering -1.
  Since 1.15.0.

### Fixed

- Refused WebSocket upgrades use the ordinary response lifecycle, including
  request body handling and request termination.
- `daravel_payments` compares a payment's amount and currency with the
  order, applies status changes transactionally, and records only events
  that move the payment as handled. Gateway keys must be nonempty; Stripe
  and Xendit paid notifications without a readable amount or currency
  receive 400. Unknown orders receive 409 by default, configurable with
  `unknownOrderStatus` on `withPayments` or `Payment.webhookRoutes`.
- Payment order and event identifiers are checked against the 255 Unicode
  character storage limit before database access. Webhooks receive 400,
  and application calls to `Payment.checkout` and `PaymentManager.apply`
  throw `ArgumentError` for longer identifiers before the gateway or the
  database is reached. JSON log payloads larger than 65,535 UTF-8 bytes
  store a size marker while the event retains its raw data, without a
  schema migration.
- A Midtrans status answer with a paid status and no readable
  `gross_amount` is a gateway failure: the webhook receives 5xx and
  `status()`/reconciling throws `PaymentGatewayException`, so a payment is
  never marked paid without its amount compared. A Midtrans notification
  whose `transaction_id` is longer than 255 characters, or whose order or
  transaction id is `.` or `..`, receives 400 before any lookup.
  `MidtransGateway.status(orderId, reference:)` looks the order up by
  `reference` when Midtrans does not know it by its id; a reference that is
  blank, the order id itself, longer than 255 characters, `.` or `..` is
  not looked up.

### Added

- `SharedResult<T>` runs one asynchronous computation and shares its settled
  value or error across callers and zones. `ServerEngine.webSocketUpgradeOverride`
  lets deterministic tests substitute the WebSocket upgrader; restore it in
  test teardown.

### Changed

- Form method overrides read a body only on paths with a matching PUT,
  PATCH or DELETE route, within the longest request timeout of the routes
  that path may reach.
- WebSocket upgrades use one GET/HTTP 1.1 predicate for routes and the
  server: a single `Upgrade: websocket` value and an exact `upgrade` token
  across all `Connection` lines select the upgrade path; other requests
  receive an ordinary response.
- `daravel_payments`: every verified Midtrans notification obtains its
  event from the status API for the authenticated order. A missing order
  lookup permits one transaction-id lookup, whose answer must still match
  that order. Status responses require a transaction id, status and code
  2xx or 407 with `expire`; invalid or unavailable responses receive 5xx
  without applying an event. Per order, one batch of lookups runs and one
  waits for arrivals during it; a batch looks the order up once and, when
  Midtrans does not know it by its id, each distinct transaction id in turn
  (at most four, so at most five outgoing calls), each notification getting
  the answer for its own transaction id. A fifth distinct transaction id
  while the waiting batch is full receives 429 with `Retry-After: 1`.
  Completed responses are not cached.

**Upgrading can change what an application sees:**

- The new public names `SharedResult` and
  `ServerEngine.webSocketUpgradeOverride` can conflict with names an
  application already imports or declares.
- A POST-only path keeps its POST method when `_method` is supplied in the
  form body; header and query overrides still apply. Register the target
  PUT, PATCH or DELETE route on that path to use a body override. Body size
  defaults are unchanged. `MethodOverrideMiddleware` accepts optional
  `router` and `defaultTimeout` callbacks; `Request.abortBodyRead` ends an
  active body read, `Request.bodyRefusedWhileReading` says that the
  response closes its connection, and `Request.releaseRefusedBody` releases
  the source of an interrupted body read (request scopes and the server
  call it after processing). Routes without a `domain` restriction apply to
  all hosts. A malformed multipart body on a POST-only path now reaches the
  POST handler; a handler that reads the body still receives a 400. When a
  custom `middleware.priority` places method override before
  `TrustProxiesMiddleware`, domain matching uses the direct `Host` value
  rather than `X-Forwarded-Host`.
- `isWebSocketUpgrade` accepts repeated `Connection` lines and matches
  complete tokens. HEAD requests receive 426 on WebSocket routes, and
  HTTP/1.0 requests are not upgraded. `Request.protocolVersion` records the
  incoming HTTP version (1.1 for synthetic requests).
- `daravel_excel`: reading an `.xlsx` that references a column past `XFD`
  fails with a `FormatException`, and so does a malformed cell reference;
  no file Excel writes holds either. A repeated cell reference keeps the
  last value. New public name: `maxColumns` (16 384).
- `daravel_payments`: Midtrans webhook handling requires outbound status API
  access for every verified notification, including `pending`,
  `settlement` and `capture`. Fake the status API (`/v2/*/status`) in
  webhook tests, allow outbound HTTPS in production, configure ingress rate
  limits, and handle 5xx responses during gateway outages. A missing order
  lookup is followed once by a transaction-id lookup; two missing answers
  receive 5xx. Direct `status(orderId)` calls continue to return `pending`
  for missing transactions.
- `daravel_payments`: Midtrans event ids use
  `<order>:<transaction>:<status>[:<fraud_status>]` from the API response.
  Retries of events recorded with earlier identifiers can be evaluated
  again against the current payment state. Because the event id holds the
  order id, a Midtrans order id must leave room for the transaction id and
  status within 255 characters (Midtrans allows 50 characters for a Snap
  order id). Unknown orders receive 409 by default; `unknownOrderStatus:
  200` acknowledges them when a gateway account is shared with another
  system.
- `daravel_payments`: Stripe and Xendit notifications in another currency
  than the order are `amountMismatch`, and a Midtrans notification without
  a text `transaction_id` receives 400. Webhook log rows store
  `{"truncated":true,"bytes":N}` above 65,535 UTF-8 bytes; listeners still
  receive the full `raw` payload. An `amountMismatch` notification
  delivered again is checked again and dispatches `PaymentAmountMismatch`
  again (with another status call for Midtrans): make its listeners
  idempotent. On MySQL, event ids that differ only in letter case are one
  event under the default collation; PostgreSQL and SQLite keep them apart.

## 1.27.5

A security patch: fixes only, and three WebSocket route options that come with one of them. Upgrade every application that serves WebSockets (`router.ws`, `Response.webSocket`, the Pusher server for Laravel Echo), every application that uses `EncryptCookiesMiddleware`, every application with models that list `guarded` columns, and every application with `RedisEventStream` (`daravel_redis`).

### Security

- A WebSocket client could make a worker hold more memory than the route's limits allow. The server now reads WebSocket frames itself before handing them on: a message is limited as a whole, all its fragments together (`maxPayloadBytes`, closed with `1009`); a message must arrive within `assembleTimeout` (30 s, `1008`); PING and PONG frames are rate limited per connection (`controlFrameBurst` 20, then `controlFramesPerSecond` 5; `1008`); what waits to be written, control frames included, counts toward `maxBufferedBytes`; and a control frame between fragments is handled apart from the message. A connection closed for a violation is read only a little further, and a connection whose client went away while the server was writing ends. Messages in one frame pass unchanged; permessage-deflate, `pingInterval` and the slow-client close codes behave as before. Since 1.14.0 for fragmented messages (before it, no message limit applied), since 1.6.0 for control frames.
- `Encrypter` refuses a payload whose `mac` or `tag` is not a string with a `DecryptException`, as Laravel's `Encrypter::validPayload` does. Before, such a payload raised a type error (a `500`), and because `EncryptCookiesMiddleware` decrypts every cookie, one cookie of that shape set for the application's domain (for instance by another application on a shared parent domain) made each of that browser's requests to `web` routes fail until the cookie was removed; in `X-XSRF-TOKEN` it gave a `500` instead of a `419`. Since 1.0.0.
- A model that lists `guarded` columns (and no `fillable`) could have them mass assigned through a key spelled differently: with surrounding spaces (`'role '`, trimmed by the query grammar), in another letter case (`'ROLE'`, on SQLite and MySQL), qualified by the table (`'users.role'`, on MySQL) or as a JSON path into a guarded JSON column (`'meta->role'`), through `fill`, `create`, `update`, `firstOrCreate`, `updateOrCreate`, `newInstance` and a relation's `create`. `ModelDefinition.isFillable` now decides as Laravel's `GuardsAttributes::isFillable`: with guarded columns, only a plain identifier (`^[A-Za-z_][A-Za-z0-9_]*$`) that is not guarded in any letter case is fillable, and a key with a `.` or starting with `_` never is. Since 1.0.0.
- Before upgrading, limit WebSocket connections and handshakes per client IP at the proxy in front of the application (nginx `limit_conn` and `limit_req` on the upgrade location); a proxy does not limit WebSocket frames. For the cookie, limit who can write cookies to the parent domain. For mass assignment, list `fillable` instead of `guarded` (a `fillable` list matches keys exactly and was not affected).

### Fixed

- A WebSocket session ended only when the server stopped if its handler neither wrote nor closed, or returned without listening to the socket, even after the client closed or dropped the connection: each such connection kept its scope and its slot in the server's count of open WebSockets. The server now closes the socket when the client goes away, and, when nothing has listened 5 s after a handler returned, listens itself and drops what the client sends, including what arrived before and nobody had read; a handler that listens later takes the reading over. A handler that waits on `socket.done` without listening still never learns that the client left; the guide says to listen. Since 1.6.0.
- A malformed `Last-Event-ID` header (one that is no stream id, such as `abc` or a part over 64 bits) is treated by `RedisEventStream.listen` and `since(request)` as no header; before, that connection received no events and every event logged an error. Stream ids are compared without `int.parse` (`RedisEventStream.isStreamId`, `streamIdAfter`; a full 64-bit id from Redis included), and an event's error goes to its own listener. Since 1.12.0.

### Added

- `router.ws` and `Response.webSocket` take `assembleTimeout` (`Response.defaultWebSocketAssembleTimeout`, 30 s), `controlFrameBurst` (`Response.defaultWebSocketControlFrameBurst`, 20) and `controlFramesPerSecond` (`Response.defaultWebSocketControlFramesPerSecond`, 5); `Response.webSocketAssembleTimeout`, `Response.webSocketControlFrameBurst` and `Response.webSocketControlFramesPerSecond` read them. They come with the WebSocket fix above.

### Changed

**Upgrading can change what an application sees:**

- The Pusher server closes a message above `REVERB_APP_MAX_MESSAGE_SIZE` with `1009`, as Reverb does; it allowed 1 KiB more before.
- A client that sends PING frames faster than 20 at once and then 5 a second is closed with `1008`. Browsers never send PINGs; raise `controlFrameBurst` and `controlFramesPerSecond` on routes whose clients ping often.
- Incoming WebSocket messages cost a few percent more (2 to 10 % for 1 KB messages, 4 to 6 % for 64 KB, in a local benchmark); sending is not affected.
- Mass assignment on a model with `guarded` columns and no `fillable` accepts fewer keys: a key that is not a plain identifier (a JSON path such as `'settings->theme'`, a key with spaces or other characters) is now discarded, or refused with `MassAssignmentException` under `Model.preventSilentlyDiscardingAttributes`, as Laravel refuses a key that is not a column of the table. With `guarded: []`, keys with a `.` or a leading `_` are discarded, as in Laravel. Set such attributes with `setAttr` or `forceFill`, or list them in `fillable`.

## 1.27.4

A security patch: fixes only. Upgrade every application that sends markdown mail or mail to addresses given as strings, and every application that validates input with `gt`, `gte`, `lt`, `lte`, `decimal` or `multiple_of`.

### Security

- Markdown mail and mail addresses were read with regular expressions that scanned to the end of the text from every opening tag, bracket, attribute name or address without its closing part: the plain-text version of a markdown mail (`markdownToText`, made for every markdown `Mailable` without its own text), the `<x-mail::button>` and `<x-mail::panel>` components, the button's attributes and the inline styles of `MailTheme.render`, the footer links of `MailTheme.layout`, and `MailAddress.parse` (`Mail.to('Name <address>')` and the other recipient strings). A 64 KiB body took up to 80 s in `markdownToText`, 128 000 characters up to 84 s in `render`, and a 64 KiB address 57 s, in the queue worker or in the request that sent the mail; an application that put text from its users into a mail (a contact form, a comment notification) was affected. They are now read in one pass, with the same results. Since 1.9.0.
- The validation rules `gt`, `gte`, `lt`, `lte`, `decimal` and `multiple_of` turned the digits of a numeric value into one big integer (`BigInt.parse`), which takes time quadratic in their number: 1 000 000 digits held a request for 35 to 46 s. With the starter's `BodyLimitsMiddleware` a JSON or form body, and a multipart field, is at most 1 MiB, which is that much per request; without it the body limit is 50 MiB, and a query string can carry up to about 1 MiB in any case. Any endpoint validating a field with one of these rules was affected. They now compare the digits in linear time, with the same results as before and as Laravel 13's exact `BigDecimal` comparison (`multiple_of` takes the digits modulo the rule's factor). Since 1.22.0.
- Before upgrading, limit the length of user text that goes into mail (`max:` rules) and validate addresses with the `email` rule; keep request bodies small (`BodyLimitsMiddleware`, `HTTP_MAX_BODY`) and limit the length of the request URL at the proxy in front of the application (for example 8 KiB).

## 1.27.3

A security patch: fixes only. Upgrade every application served by `dartisan serve` or the AOT server, above all those behind a proxy or load balancer and those with domain routes.

### Security

- A request's URI, `scheme`, `host`, `url` and `isSecure` came from `dart:io`'s `HttpRequest.requestedUri`, which reads `X-Forwarded-Proto` and `X-Forwarded-Host` from any client, also without `TrustProxiesMiddleware` and from a peer it does not trust. Domain routes, the host of signed URLs on domain routes, `Response.back`, the session's previous URL, the HSTS header and `UpstreamProxy` followed them. They now come from the request line, the `Host` header and the listener; forwarded values count only when `TrustProxiesMiddleware` trusts the peer, as in Laravel (Symfony's `Request::getHost()` and `isSecure()` read them only from a trusted proxy). Since 1.0.0.
- The request URI was built by joining the `Host` header with the request target, so characters such as `/`, `?`, `#` or `@` in `Host` changed the path or host the application saw. A `Host` (or absolute-form authority, or trusted `X-Forwarded-Host`) that is not a host and an optional port is now refused (400; a forwarded value is ignored), as Symfony refuses it, and the path and query always come from the request line. Since 1.0.0.
- Slashes were trimmed from request paths with a regular expression whose time grew with the square of a run of slashes inside the path, so one request held an isolate for seconds; this affected the 404 and 405 responses, `Request.url`, the paginator's path and `DaravelUri.path`. They are now trimmed in one pass, with the same results. `Str.plural` and `Str.singular` no longer take quadratic time on a long run of letters followed by another character. Since 1.0.0.
- The token of an `Authorization: Bearer` header was read with a regular expression whose time grew with the square of a run of white space inside the token, and the token guard (`TokenGuard`) and the JWT guard (`JwtGuard`) read it on every request before looking anything up, so a request without a valid token held an isolate for seconds to minutes. It is now read in one pass, with the same results. A host longer than 253 characters, which no DNS name is, is now refused (400; a forwarded value is ignored): domain routes with two parameters in one label took time quadratic in its length. Since 1.0.0.
- Before upgrading, take public URLs from `APP_URL` (as `route()`, signed URLs, mail and storage already do), have the edge proxy drop `X-Forwarded-Proto` and `X-Forwarded-Host` from clients and refuse a malformed `Host`, and limit the length of the request URL and of each header line there (for example 8 KiB).

### Added

- `Request.isFromTrustedProxy` (Laravel's `isFromTrustedProxy()`), which the fix needs: whether `TrustProxiesMiddleware` applied a trusted proxy's forwarding headers. The server logs one warning when a request carries `X-Forwarded-Proto` or `X-Forwarded-Host` that no trusted proxy applied; it is said once per isolate and carries no header value. `dartisan doctor`, in production with an `https` `APP_URL`, notes that the server speaks plain HTTP and that requests see `https` and the public host only from a proxy `TrustProxiesMiddleware` trusts.

### Changed

**Upgrading can change what an application sees:**

- Without `TrustProxiesMiddleware`, an application behind a proxy that sends `X-Forwarded-Proto`/`X-Forwarded-Host` used to see the client's scheme and host from those headers; it now sees `http` and the `Host` the proxy connects with (which may be an internal host and port), and `isSecure` is false, until it trusts the proxy: `middleware.use([TrustProxiesMiddleware(proxies: ['10.0.0.0/8']), ...])` (the starter has this line as a comment, and the deployment guide shows it). URLs built from `APP_URL` are not affected.
- A request whose `Host` is not a host and an optional port (letters, digits, `-`, `_` and dots, an IPv4 address or a bracketed IPv6 address; a raw IDN included) is answered 400 before it reaches the application, and so is one whose host is longer than 253 characters.

## 1.27.2

A security patch: fixes only. Upgrade every application that validates lists with `distinct`, authorizes broadcast channels (`routes/channels.dart`) or reads `sum()` or `avg()` on PostgreSQL or MySQL.

### Changed

**Upgrading can change what an application sees:**

- `POST /broadcasting/auth` refuses with `403` a channel name the Pusher protocol does not allow (more than 164 characters with its prefix, or a character other than `A-Z a-z 0-9 _ - = @ , . ;`). No Pusher or Echo client sends one, and the WebSocket server already refused it.

### Security

- Channel patterns took time growing faster than linearly with the channel name: a pattern with two or more placeholders not separated by `.` (`chat-{a}-{b}`, quadratic) or side by side (`{a}{b}{c}`, cubic: 4.6 s for 1 000 characters). `POST /broadcasting/auth` passed a name of any length (up to the form body limit) to them, so one request from any logged-in user could hold a worker for hours in an application with such a pattern. Names are now checked as above, and patterns are matched in time linear in the name with the same matches and values as before. Since 1.10.0.
- The validation rule `distinct` scanned the whole list for each item, so its time grew with the square of the list length: 16 000 numbers took 15 s and 16 000 `items.*.id` 55 s, from a JSON body of under 100 KB, with the default configuration. It now counts the list once per validation run (`ValidationContext.memo`, new and optional) and decides exactly as before. Since 1.0.0.

### Fixed

- `sum()` and `avg()` of the query builder and model queries threw a cast error on PostgreSQL and MySQL whenever the database returned a decimal: on MySQL every `sum()` and `avg()` of an integer or decimal column, on PostgreSQL `avg()` of an integer or decimal column and `sum()` of a `bigInteger` or `decimal` column. The value is now read as Laravel's `numericAggregate` reads it (no `.`: an `int`, otherwise a `double`). `sum()` without rows stays `null` on 1.x. Since 1.0.0.
- The publish workflow publishes every package from one job, one after the other, with a fresh token per package, after a dry-run of all of them, and pins every action to a commit (1.27.1 published only 4 of its 22 packages at first, because a floating action version changed under it). Nothing changes for applications.

## 1.27.1

A security patch: fixes only. Upgrade every application that accepts multipart uploads, validates numbers sent by clients (`decimal`, `multiple_of`, `gt`, `gte`, `lt`, `lte`) or configures WebSocket origins with wildcards.

### Security

- Matching time that grows faster than linearly with the input, reachable from a client, so one request could hold a worker for minutes (a denial of service):
  - the parameters of a multipart part's `Content-Disposition` header: any route that reads multipart input (`request.all()`, `input()`, `file()`), with the default configuration; since 1.0.0;
  - the WebSocket origin check of the Pusher server, when `REVERB_ALLOWED_ORIGINS` (or `BroadcastApp.allowedOrigins`) holds a pattern with two or more `*`; the default `*` is not affected; since 1.10.0;
  - the validation rules `decimal`, `multiple_of`, `gt`, `gte`, `lt` and `lte` on a field a client sends (a JSON or form body within the default size limit is enough); since 1.22.0.

  All are now matched in time linear in the input, with the same results as before. `Http::fake` URL patterns use the same linear matcher. One difference: a `*` in an origin or URL pattern now also spans a line break, which a host or URL cannot hold.

### Fixed

- `Application.shutdown()` after a password was hashed could end the process before it returned, silently and with exit code 0: a command or seeder that hashed (`Hash.make`/`check`) and then shut down as its last step lost everything after the shutdown, its own output and the database connections' close included. Seen every time on Linux; a server is not affected. Since 1.27.0 for password hashing (since 1.23.0 for `Concurrency.run`).

## 1.27.0

For servers under real load, from a robustness audit of the foundations (#170). Every resource that could grow without bound now has a limit with a Laravel- or Pusher-like default: WebSocket and SSE send buffers, Pusher channels and client events per connection, metric series, log buffering, hashing isolates, outbound response bodies, and the JWT denylist, which no longer shares an evictable cache. Queue workers follow Laravel's attempt accounting and stop a timed-out job from committing (`CancellationToken`); SQLite transactions begin `IMMEDIATE`, retry busy errors and store dates as Laravel does; PostgreSQL keeps its pooled connections; the coordinator drops work whose caller already gave up; and unread or truncated request bodies no longer hold a worker. ADR-032 adds `SqlIdentifier`, opt-in typed model ids and `dartisan build --target-os` for cross-compiled bundles. Read Changed before upgrading: several defaults are new.

### Added

- Metrics: `MetricsRegistry(maxSeries:)` (`METRICS_MAX_SERIES`, 10 000 by default, `0` for no limit) keeps at most that many label sets per metric; updates for a new label set beyond it go to the metric's `{overflow="true"}` series (`overflowSeries`) and are counted in `metrics_series_dropped_total{metric}`. `MetricsService(maxSnapshotBytes:)` (16 MiB by default) refuses a larger worker snapshot and keeps the previous one, and the service forgets a worker that exited (`WorkerAwareService`). `AppMetrics.knownMethods`, `AppMetrics.methodLabel` and `AppMetrics.recordRequest` are what `MetricsMiddleware` uses (#149).
- Cache housekeeping (#167): `Cache.flushLocks()` (`CacheRepository.flushLocks`, `LockFlushingCacheStore`) releases every lock of a store, and `dartisan cache:clear --locks` does it after the flush. `Cache.pruneExpired()` (`PrunableCacheStore`, implemented by the `memory`, `process`, `file` and `database` stores) deletes the expired entries and locks a store keeps until they are read, and `dartisan cache:prune-expired [store]` runs it (schedule it hourly). `DatabaseStore(pruneLottery: (2, 100))` deletes the expired rows of `cache` after 2 in 100 writes and those of `cache_locks` after 2 in 100 lock acquisitions, never inside a transaction; `FileStore(pruneInterval: Duration(hours: 1))` starts a background prune from a write at most that often (`null`: never). `CacheRepository(onRefreshError:, refreshBackoff:)` and `CacheManager.onRefreshError` receive the errors of background `flexible()` refreshes (the application logs them). `FileStore.lockGrace`, `FileStore.pruning` and `MemoryStore.lockSweeps` are there for tests.
- JWT denylist (#169): `createStandardCoordinator(jwtDenylistMaxEntries:, onWarning:)` registers a `ProcessCacheService` named `ProcessCacheService.jwtDenylistServiceName` for revoked JWT ids, sized by `JWT_DENYLIST_MAX_ENTRIES` (`CacheConfig.jwtDenylistMaxEntries`, 100 000). `ProcessStore(service:)` talks to such a service, `ProcessCacheService` takes the name it is registered under, and `MemoryStore(onLiveEviction:)`/`liveEvictions` report entries evicted before they expired (also `live_evictions` in the service stats of `coordinator:stats`).
- `Application.readinessCacheTtl` (1 s) and `QueryTally.fingerprintCacheSize` (daravel_pulse, 512): see Changed (#165).
- Bounded send buffers for WebSockets and server-sent events (#150). `Response.webSocket` and `router.ws` take `maxBufferedBytes` (`Response.defaultWebSocketMaxBufferedBytes`, 4 MiB) and `slowClientCode` (`1008`); `Response.sse` and `sseStream` take `maxBufferedBytes` (`Response.defaultSseMaxBufferedBytes`, 1 MiB; `null` keeps pausing the source). `REVERB_MAX_BUFFERED_BYTES` (`BroadcastConfig.maxBufferedBytes`, 1 MiB) sets it for the Pusher server, whose slow clients are closed with `4100` (`PusherServer.slowClientCode`). `SlowClients` counts the clients closed this way and `/metrics` exposes them as `realtime_slow_clients_total` (`transport`, `worker`). `DrainSignal.onDrain(listener)` returns a function that removes the listener, and `DrainSignal.listenerCount` says how many are left. Guide: [Responses](docs/guide/responses.md#server-sent-events-and-websockets), [Broadcasting](docs/guide/broadcasting.md#origins-and-limits).
- Pusher server limits per connection (#152), matching Pusher Channels where it documents one: `REVERB_APP_CLIENT_EVENTS_PER_SECOND` (`BroadcastConfig.clientEventsPerSecond`, 10 as Pusher; `0` for none) drops client events past the rate with `pusher:error` `4301` "Rate limit exceeded" (Reverb's message) and keeps the connection; `REVERB_APP_VALIDATE_CHANNEL_NAMES` (`validateChannelNames`, true) refuses names other than Pusher's (at most 164 characters of `A-Z a-z 0-9 _ - = @ , . ;`) with `pusher:error` `4300`; `REVERB_APP_MAX_CHANNELS_PER_CONNECTION` (`maxChannelsPerConnection`, 100; `0` for none) refuses a subscription past the limit with `pusher:error` `4300`, the connection kept. `PusherServer.isValidChannelName` checks a name. `Broadcast.pipe`'s `onMessage` may be asynchronous: each message is awaited before the next is read. Guide: [Broadcasting](docs/guide/broadcasting.md#origins-and-limits).
- `HTTP_ACCESS_LOG` (`ServeOptions.accessLog`, default `true`): `false` stops the `info` line the server logs for every request, for when a proxy in front already writes an access log, without raising `LOG_LEVEL` past the application's own `info` logs (#162).
- `log_lines_dropped_total` on `/metrics`: log lines dropped because stdout, stderr or the daily log file fell behind or failed (#162). `MetricsRegistry.counter(collect:)` reads a counter kept elsewhere at render time, as `gauge(collect:)` does.
- `Concurrency.maxQueue` (no limit by default): the most tasks waiting for a busy worker isolate; past it a task fails at once with a `StateError` instead of queueing (#163).
- Outbound HTTP (#164): `PendingRequest.maxResponseSize(bytes)` and `HttpClientFactory.maxResponseBytes`, `connectTimeout` (10 s) and `maxConnectionsPerHost`; `ClientResponse.bodyBytes` gives the body as received, for binary responses. `UpstreamProxy(bodyIdleTimeout:, connectTimeout:, maxConnectionsPerHost:)`, and `shadow_replays_dropped_total` and `shadow_replays_failed_total` on `/metrics` for `withUpstream` shadow replays.
- Coordinator saturation is visible and stale work is skipped (part of #148). A `RemoteCoordinatorChannel` sends the call's deadline with an `ExpiringCoordinatorMessage` (a new interface: `RateLimitMessage` for `attempt`, `acquire`, `attempts` and `availableIn`, `LockMessage` for `acquireLock` and `lockOwner`), and the coordinator drops such a request unanswered when it reaches it after the deadline (`CoordinatorRequest.deadline`, counted in `coordinator_expired_total`): a rate-limit attempt or lease the worker already let through uncounted is no longer counted afterwards, and a lock its caller gave up on is no longer granted to nobody. Releases, writes and every other message are handled however late. The coordinator also measures its own event-loop lag every 100 ms (`queue_lag_ms` and `queue_lag_peak_ms` in its stats, `coordinator_queue_lag_seconds` and `coordinator_queue_lag_peak_seconds` on `/metrics`), the backlog of synchronous services that `coordinator_in_flight` never counted, and `dartisan coordinator:stats` prints both with advice. Guide: [Operations](docs/guide/operations.md#what-to-watch).
- `CancellationToken` and `OperationCancelledException` (#158): cooperative cancellation of a unit of work. `token.run(body)` makes it `CancellationToken.current` for everything the body starts, and `DB.transaction` checks the current token before it begins and before it commits (or releases a savepoint), rolling back with `OperationCancelledException` once the token is cancelled. Each job attempt runs with `JobContext.cancellation`, which a timeout cancels.
- `ReservingQueueDriver` (#158): a queue driver that reserves jobs for `retryAfter` and can `touch(job)` a reservation that is still its own. `DatabaseQueue` and `daravel_redis`'s `RedisQueue` implement it, and the worker touches a running job every half `retry_after`, so a job that runs longer than `retry_after` is not reserved again by another worker and run twice at once.
- `MaxAttemptsExceededException` (#158), Laravel's: the failure of a job reserved again after its last try or after its `retryUntil`.
- `queue:work --memory=<MB>` and `WorkerOptions.memory` (#161), Laravel's `--memory`: the worker stops with `QueueWorker.exitMemoryLimit` (12) once the process's resident memory reaches the limit after a job, for the process manager to start a fresh one. No limit by default. `QueueWorker.errorBackoff(sleep, errors)` is the wait between polls during an outage, and `DatabaseQueue(listenRetry:)` how long after a failed or dropped `LISTEN` the next one is tried (30 seconds).
- `EmbeddedWorkers(crashDelay:)`, `EmbeddedWorkers.defaultCrashDelay` and `EmbeddedWorkers.maxCrashesPerMinute` (#159): the wait before an embedded isolate that crashed is started again.
- `dartisan schedule:clear-cache` (`Scheduler.clearCache()`, #160), Laravel's: releases the overlap locks of `withoutOverlapping` tasks left behind by a scheduler that was killed. `Scheduler.stop(drain:)`, `Scheduler.runningTasks`, `Scheduler.overlapLockName` and `Scheduler.serverLockName`; `Scheduler.runTask(task, at:)` takes the start of the run.
- `PoolExhaustedException` (a `QueryException`, with `waited`): thrown by PostgreSQL, MySQL and MariaDB when no pooled connection becomes free within `DB_CONNECT_TIMEOUT` (#156). PostgreSQL reported a bare `TimeoutException: Failed to acquire pool lock.` wrapped in a `QueryException`, which read like a slow query; MySQL and MariaDB waited for ever (`mysql_dart` queues callers without a bound) and now give up after the connect timeout, handing the connection the pool gives them later straight back.
- `DB.listen`, `DB.listenTransactions` and `DB.whenQueryingForLongerThan` (and the `DatabaseManager` methods) return a function that removes the listener (#156). The registries only grew, so a listener registered per request leaked and slowed every later query of the isolate; register them once, in a provider. Listener lists are now copied when changed rather than on every query.
- `SqliteDriver(busyTimeout:)`, read from the connection option `busy_timeout` in milliseconds as in Laravel (5 seconds by default): SQLite's `busy_timeout` and the bound on waiting for this connection's transaction (below).
- `SqlIdentifier` and `SqlFragment` (ADR-032), extension types over `String`. `SqlIdentifier('users.id')` checks a column or table name once, where it is made: plain names joined by dots, else an `ArgumentError` (`SqlIdentifier.tryParse` and `SqlIdentifier.isValid` do not throw). It implements `String`, so every query builder column parameter accepts it as it is, and every grammar writes the same SQL as for the string. `RawExpression.sql` (`DB.raw(...)` and the `*Raw` methods) is now a `SqlFragment`, a `String` with no public constructor that documents where raw SQL flows; it does not check the text, and values still belong in bindings.
- `daravel_lints`: the opt-in rule `prefer_sql_identifier` reports a column argument of a query builder method (`where`, `orderBy`, `select`, `pluck`, ...) that is neither a string literal, a `const`, a choice between literals nor a `SqlIdentifier`. It is not in `defaultRules`, so `dartisan lint` does not run it; `optionalRules` lists the opt-in rules and `rulesWith(['prefer_sql_identifier'])` adds them to the defaults. `daravel_test`'s `expectLintClean(root, enable)` takes the opt-in rules to run by name: `expectLintClean(null, ['prefer_sql_identifier'])`.
- Typed ids, opt-in (ADR-032): `dartisan model:sync --typed-ids` writes an extension type per model (`extension type const UserId(int value) implements int`, with `UserId.parse`) in a new `// <dartisan:ids>` region from the new `model.id` stub, types the primary key getter, and retypes the generated `find`/`findOrFail` to take it, so a wrong-typed id is caught at compile time. The id is erased to the plain key at runtime: JSON, SQL bindings and Laravel-shared tables are unchanged. Without the flag `model:sync` writes what it wrote before. In the core: `TypedId<T>` (a generic id), `IdType` (`IdType.integer(UserId.new)`, `IdType.string(...)`) and `ModelDefinition(idType:)` with `parseId`/`idOf`, which route model binding uses to answer 404 for an id the parser rejects; `IdParsers` and `ApplicationBuilder.withIds` (`bootstrap/ids.dart`), parsers by route parameter name read by `request.param<T>(name)`, which also takes `parse:` (`request.param<UserId>('user', parse: UserId.parse)`). Parsers are keyed by name because extension types are erased, so `param<UserId>` cannot find one from its type. See the guide, Database, Typed ids.
- `dartisan build --target-os=<linux|macos|windows> --target-arch=<x64|arm64>`: a bundle for another machine, such as a Linux server built on Windows (ADR-032). Both go to `dart build cli`, which cross-compiles and runs the build hooks for the target, so the bundled SQLite is the target's (`libsqlite3.so`) and the executable has `.exe` only for Windows; the Dart SDK cross-compiles to Linux only. Before, `dartisan build -- --target-os=linux` was not passed on and built for the host. When the SQLite download fails with "Hash of downloaded file", `dartisan build` explains it (`package:sqlite3` 3.8.0 does not check the HTTP status of that download) and suggests running again or `--no-sqlite --force` for PostgreSQL and MySQL. CI builds the starter for Linux on Windows and smoke-tests it on Linux. Deployment guide, "Build on one OS, run on another".

### Changed

**Upgrading can change what an application sees:**

- `package:daravel/daravel.dart` now exports `SqlIdentifier` and `SqlFragment`, and `package:daravel_lints/daravel_lints.dart` exports `PreferSqlIdentifier`, `optionalRules` and `rulesWith`. An application that declares one of those names hides it in its import. `RawExpression.sql` is a `SqlFragment` getter where it was a `String` field; it is still a `String`, so reading it works as before, but a variable inferred from it (`var sql = raw.sql;`) can no longer be assigned a plain string: declare it `String`. The SQL every query writes is unchanged.
- `package:daravel/daravel.dart` now exports `TypedId`, `IdType` and `IdParsers` (typed ids, opt-in). An application that declares one of those names hides it in its import of `package:daravel/daravel.dart`. Nothing else changes until an application sets `ModelDefinition(idType:)`, registers a parser with `withIds`, or runs `model:sync --typed-ids`; once a parser is registered for a route parameter name, every `request.param` read of that name goes through it.
- `package:dartisan_cli/dartisan_cli.dart` now exports `buildCliArguments`, `bundleExecutableName`, `sqliteDownloadHint`, `buildTargetOses` and `buildTargetArchitectures` (`dartisan build --target-os`). A project command that declares one of these names hides it in its import of `package:dartisan_cli/dartisan_cli.dart`. `dartisan build` without the new options runs the same `dart build cli` as before.
- SQLite stores and compares a `DateTime` bound to a query (`where`, `insert`, `update`, raw SQL) as Laravel's `Grammar::getDateFormat()` writes it, `Y-m-d H:i:s` in UTC without fractions of a second, the format model casts and timestamps already used and the MySQL driver already sent (#178). It was ISO 8601 (`2026-11-05T17:40:36.052371Z`), so one row could hold both formats and, since SQLite compares dates as text, `where('ends_at', '>=', now)` was wrong for any same-day value a model had written (the space sorts before `T`). Values written by 1.26 and earlier still read back as dates, but compare wrongly against the new bindings; rewrite them once per column with `UPDATE t SET c = strftime('%Y-%m-%d %H:%M:%S', c) WHERE c LIKE '____-__-__T%'` (guide: [Database](docs/guide/database.md#dates-in-queries)). Framework tables written through the query builder on SQLite change the same way (`personal_access_tokens`, `failed_jobs`, Pennant's `features`) and now match what Laravel writes. A sub-second `DateTime` comparison on SQLite now compares whole seconds, as in Laravel. PostgreSQL is unchanged.
- SQLite transactions begin with `BEGIN IMMEDIATE` (Rails 7.1's default), and `DB.transaction(attempts:)` retries SQLite's busy and locked errors (`SQLITE_BUSY`, including `SQLITE_BUSY_SNAPSHOT`, and `SQLITE_LOCKED`) (#156). With several isolates on one SQLite file, a transaction that read, saw another isolate commit, and then wrote failed at once with `database is locked` and was never retried; it now takes the write lock when it begins (waiting up to the busy timeout), so a transaction that only reads also holds it, and every transaction of a file is serialized across isolates. A single isolate, the usual SQLite deployment, sees no difference.
- SQLite: a query outside a transaction that waits for that transaction to end (one connection per isolate) gives up after the busy timeout with `SqliteException(5) database is locked`, as a second connection would (#156). A query started outside a transaction and awaited inside it, such as a shared cache fill another request began, waited for ever. A transaction that runs longer than 5 seconds now makes concurrent queries of other requests fail where they waited; raise `busy_timeout` for such workloads.
- `DatabaseManager.closeAll()` closes each connection within `timeout:` (10 seconds by default; PostgreSQL closes its pool by force after 5) and goes on when one throws or hangs, logging it; the first error is rethrown once all were tried (#156). An abandoned transaction held PostgreSQL's `pool.close()` and the whole shutdown, and a throwing driver left the others open.
- `package:daravel/daravel.dart` and `package:daravel/foundation.dart` now export `CancellationToken` and `OperationCancelledException`, and `package:daravel/daravel.dart` exports `ReservingQueueDriver` and `MaxAttemptsExceededException` (#158). An application that declares one of these names hides it in its import.
- Queue attempts follow Laravel's worker (#158). A job reserved again after its last try (a release by `WithoutOverlapping`, `RateLimitedJob` or `ctx.release()` counts as an attempt, as before) now fails with `MaxAttemptsExceededException` without running, where it was released for ever; so does a job reserved after its `retryUntil`. A job released while it waits for a lock needs `tries` or `retryUntil` that cover the wait. `Job.maxExceptions` is now `int?` and null by default (Laravel's `$maxExceptions`), and is enforced: a job fails after that many exceptions, counted in the unique-lock store under `job-exceptions:<uuid>`; before, it defaulted to `tries` and was ignored. `JobPayload.maxExceptions` is `int?` too, and a payload without the key reads as null.
- `Queue.dispatch(job)` pushes the job even when nothing awaits the `PendingDispatch` (#158), in a microtask after the setters chained on it, as Laravel pushes from `PendingDispatch::__destruct`. Before, a dispatch that was not awaited never pushed. A setter called after the push throws `StateError`, and a failed push that nothing awaits is logged at error level.
- A job handler's uncaught asynchronous error (a future it did not await) fails the attempt once the handler has returned (#158); before, it failed the attempt at once and the retry started beside the still-running handler. `Container.runScoped` with `onUncaughtError` now reports every such error there and completes with the body's own result; without `onUncaughtError` it behaves as before. In HTTP requests (which pass one) a stray error is logged and the response is the handler's, where the request scope failed early.
- A job past its timeout keeps its `WithoutOverlapping` lock until `expiresAfter` instead of releasing it while its handler still runs (#158), and `dartisan queue:work` ends the process when the worker stops for a restart (exit code 1), so a handler that outlived its timeout cannot keep the old process alive.
- `serve` refuses `QUEUE_UNIQUE_LOCK_STORE=memory` (a store of one isolate) with `APP_ISOLATES` above 1 or `--embed-queue` (#161): each isolate kept its own unique and debounce locks, so a unique job could be dispatched once per isolate and the worker never released the lock a request took. Use `process` (the default), `database` or `redis`.
- A `queue:pause` flag that cannot be read (the signal store fails) is taken as not paused and logged, where the worker stopped taking jobs from that queue until the store was back (#161). During an outage the worker logs the first error with its stack trace and then at most one a minute, and waits longer between polls (`--sleep` doubled per error, up to a minute).
- Embedded workers (`serve --embed-queue --embed-scheduler`, #159): an isolate that ends on its own (a queue worker restarting after `queue:restart` or a timed-out job) is started again at once and no longer counts as a crash; a crashed one waits a second per crash in the last minute and, past five crashes in a minute, a minute between attempts, logged as an error each time, where the role was given up for good (logged once) while the server kept serving. `serve` refuses `QUEUE_CONNECTION=memory` (an isolate-scoped queue) with `APP_ISOLATES` above 1 or `--embed-queue`, whose jobs were never processed: use the database or redis queue.
- Scheduler (#160): `Scheduler.run` no longer throws when a task's filter, lock store or listener does; the task is logged and skipped (`TaskRunResult.error`, `skipped: 'error'`, `ScheduledTaskSkipped` with reason `error`) and the others still run, so `schedule:run` reports it instead of failing the minute. `work()` now waits, once stopped, for the tasks under way (30 seconds by default, `stop(drain:)`), and releases the overlap lock of any still running. `onOneServer` locks are named after a hash of the task's expression and name (for an unnamed job, its name and data) and the run's start `HHmm`, as Laravel's `SchedulingMutex`, where they used the name and the dated current minute: a scheduler running the release before and one running it after may both run an `onOneServer` task in the minute of the deploy. An unnamed closure with `onOneServer()` is refused, as with `withoutOverlapping()`.
- `ThrottledReporter` is a new export of `package:daravel/daravel.dart` (#147): it reports at most one error per interval with the count of the skipped ones, and the application uses it for the rate limiter's warning. An application that declares a class of that name should hide it from the import. `CacheRateLimitStore` (`CACHE_LIMITER` other than `process`) now lets a request through, uncounted, when its cache store throws, where the request failed with a `500` before; give the limit `failsClosed()`, or construct the store with `failClosed: true`, to answer `429` instead.
- `throttle:<max>,<minutes>` (a `ThrottleMiddleware` without a named limiter) keys a guest by the matched route's domain and the client address, as Laravel's `ThrottleRequests::resolveRequestSignature` does (#168). It used `method|Host header|path|ip`, so every route had a bucket of its own, and a client could get a fresh bucket per request by changing the `Host` header it sends. Every route under such a limit on one domain now shares the client's bucket, as in Laravel: a group throttled with `throttle:60,1` allows 60 requests a minute across its routes, not 60 per route. A route that needs its own budget can use a named limiter (`Limit.perMinute(60).by('${request.path}|${request.ip}')`) or a `prefix`. Users found by `userKeyResolver` are keyed by their id as before.
- `ExpiringCoordinatorMessage` is a new export of `package:daravel/daravel.dart` (#148), and `RateLimitMessage` and `LockMessage` implement it: a counting rate-limit call or a lock acquisition that reaches a stalled coordinator after its caller timed out is now dropped instead of counted or granted late. The worker already treated that call as failed (fail open, or a timeout for a lock), so what it sees does not change; the coordinator's counters do.
- Console and JSON log output written to the process's stdout and stderr is now asynchronous (#162): `ConsoleHandler` and `JsonHandler` without a sink queue lines in front of `stdout.nonBlocking`/`stderr.nonBlocking`, so a pipe nobody drains (a slow log collector) delays log lines instead of blocking the worker's event loop. Lines printed directly to stdout can now interleave differently with log lines, past 8 MiB waiting a line is dropped and counted, and `Logger.close()` (which `Application.shutdown` calls) waits up to 5 s for the queue. Handlers given a `StringSink`, and output inside `IOOverrides.runZoned`, are written synchronously as before. `package:daravel/daravel.dart` exports the new `LogLineQueue`; an application that declares that name hides it in its import.
- Password hashing is bounded (#163): `Hash.make` and `Hash.check` run on at most `HASH_CONCURRENCY` warm isolates (default: one per processor) instead of a fresh isolate per call, with up to `HASH_QUEUE` hashes (1024; `0` for no limit) waiting at most `HASH_QUEUE_TIMEOUT` (`30s`) each. Past either a hash fails with the new `HashingSaturatedException`, an `HttpException` answered as `503` with `Retry-After: 1`, where a login burst used to start an isolate per attempt until memory ran out. Hashes stay bcrypt `$2y$` by default and `HASH_VERIFY` is unchanged (ADR-024). `package:daravel/daravel.dart` exports `HashingSaturatedException`; an application that declares that name hides it in its import.
- `Concurrency.run(timeout:)` and `runBytes(timeout:)` now count the wait for a worker (#163): a task queued behind other callers' tasks fails with a `TimeoutException` once its timeout passes, where it waited for the whole queue and then had the full timeout to run. Without `concurrency`, one call hands the pool at most `Concurrency.maxWorkers` tasks at a time, so its own tasks do not eat into each other's timeouts.
- Outbound HTTP responses are capped at 32 MiB by default (#164): a larger body throws the new `ResponseTooLargeException` (not retried) and closes the connection, where it was read into memory whatever its size. Raise or remove the cap per request with `maxResponseSize(bytes)` (`null` for none) or for the application with `HttpClientFactory.maxResponseBytes`. A request's `timeout` is now one deadline for connecting, sending and reading the body, where each of the three phases had the full timeout, and connecting is capped at 10 s (`connectTimeout`, Laravel's `connect_timeout`). TLS failures are `ConnectionException`s, so `retry()` retries them. `ClientResponse.body` decodes malformed UTF-8 as U+FFFD instead of failing with a `FormatException`. `package:daravel/daravel.dart` exports `ResponseTooLargeException`; an application that declares that name hides it in its import.
- WebSocket clients that read too slowly are disconnected (#150): once more than 4 MiB (Pusher server: 1 MiB, `REVERB_MAX_BUFFERED_BYTES`) wait to be sent to one client, the backlog is dropped and the socket is closed with `1008` (Pusher: `4100`), where `dart:io` queued every frame in memory for as long as the client stayed. A route that pushes large bursts to slow clients raises `maxBufferedBytes`. The socket a `router.ws` handler gets is now a wrapper around `dart:io`'s `WebSocket` (it implements `WebSocket`), and frames added after it started closing are dropped instead of throwing `StateError`. `Response.sse` no longer pauses its source while the client is behind: it keeps reading and ends the stream with `retry: 1000` once more than 1 MiB waits, so a fast finite source sent to a slow client can now end early; `maxBufferedBytes: null` restores pausing. `package:daravel/daravel.dart` now exports `SlowClients`; an application that declares that name hides it in its import.
- `REVERB_SCALING_ENABLED` (#153): `broadcast_members.server` and Redis members now name the worker isolate (`<server>/<worker>`), and `broadcast_servers` holds one heartbeat row per worker isolate rather than per process. Servers running the previous release read both forms. Without `NOTIFY` (MySQL, MariaDB, SQLite) an idle relay reads once a second, so the first frame after a quiet spell can take up to a second to reach the other servers.
- The Pusher server now enforces per-connection limits (#152): more than 10 client events a second from one connection are dropped with `pusher:error` `4301`, channel names outside Pusher's rule (164 characters of `A-Z a-z 0-9 _ - = @ , . ;`; a `#`, `/`, `:` or space is refused) get `pusher:error` `4300`, and a connection may hold at most 100 channels. Each is configurable (`REVERB_APP_CLIENT_EVENTS_PER_SECOND`, `REVERB_APP_VALIDATE_CHANNEL_NAMES`, `REVERB_APP_MAX_CHANNELS_PER_CONNECTION`; `0`/`false` turns it off). `Broadcast.pipe` reads the client's next message only once an asynchronous `onMessage` has finished, where messages were handed over as fast as they came; an error thrown by `onMessage` is still reported to the zone and the next message read.
- The `method` label of `http_requests_total` and `http_request_duration_seconds` is `GET`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE`, `OPTIONS` or `other`: a request with any other method (which `dart:io` accepts and the kernel answers with 404/405) is counted as `other` instead of under its own name. A metric with more than `METRICS_MAX_SERIES` label sets per worker now counts the excess in `{overflow="true"}`. Under a supervisor a worker publishes its snapshot when it changed and every 15 s regardless, instead of every second, so a gauge computed at render time (`gauge(collect:)`) of another worker can be up to 15 s old on `/metrics`; the in-flight gauge of a worker that exited is no longer served. The new top-level `overflowSeries` constant is exported from `package:daravel/daravel.dart` (#149).
- Cache (#167): `flush()` and `dartisan cache:clear` keep the locks of the `memory`, `process`, `file` and `database` stores, as Laravel's `ArrayStore` and `DatabaseStore` do (they emptied `cache_locks` and every in-memory lock); use `flushLocks()` or `cache:clear --locks` to release them. The `database` store deletes expired rows of `cache` and `cache_locks` by lottery, and the `file` store prunes expired files in the background at most once an hour; a Laravel application sharing the tables sees expired rows go sooner, which it treats as misses anyway. A failed background `flexible()` refresh is logged at error level with the key and keeps its guard for 5 s, instead of surfacing as an uncaught error of the request (or ending a script); a waiter of `remember()` polls the value with a growing, jittered interval (10 to 100 ms) instead of retrying the lock every 100 ms. `ThrottleMiddleware` built in code without `limiter:` counts in the application's `RateLimiter` (its store and named limiters) instead of a per-isolate in-memory one. Expired `MemoryStore` entries and `MemoryRateLimitStore` windows are evicted before live ones when the store is full. `FileStore` lock files are written by a rename under the lock's OS mutex; a lock file written by an older version that is empty or unreadable counts as held for `FileStore.lockGrace` (2 s), then as free.
- With an in-memory cache store (`CACHE_STORE=memory` or `process`), revoked JWT ids live in a coordinator store of their own instead of the shared `process` cache, so they no longer count against `CACHE_PROCESS_MAX_ENTRIES`, and ids written there before the upgrade are not carried over (a restart empties both anyway). A coordinator an application builds itself without `createStandardCoordinator` keeps the ids in the `process` store, as before (#169).
- `/up/ready` runs its checks once at a time per worker and answers the probes of the next second (`Application.readinessCacheTtl`) from that result: a check whose state changes shows on the probes up to a second later. Every probe used to run `SELECT 1` and a cache write, read and delete in parallel, so frequent probes against a slow database pinned pool connections. Pulse keeps the fingerprints of the last 512 statements per isolate instead of running three regular expressions on every query. `Number.useLocale` and `Number.useCurrency` are documented as isolate-wide (set them at boot; pass `locale:`/`code:` per call) (#165).

### Fixed

- A failing `ROLLBACK` no longer replaces the error that caused it (#156). When SQLite had already ended the transaction (`SQLITE_FULL`, or a SQL dump's own `COMMIT` in the body), the caller saw `cannot rollback - no transaction is active`; the SQLite driver now rolls back only an open transaction, ignores a failing rollback and rethrows the body's error with its stack trace. A savepoint whose `ROLLBACK TO` fails also rethrows the body's error, still reports `DbTransactionRolledBack`, and closes the levels above it, whose later queries fail instead of running outside a transaction.
- A database driver factory that throws (a secret not available yet) is called again on the next query instead of its failure being cached for the life of the isolate (#156).
- `DB.transaction(timeout:)` keeps its promise through savepoints (#154): nothing a timed-out body does reaches the database. A nested `DB.transaction` called after its level timed out ran its `SAVEPOINT` on the raw connection, outside any transaction on SQLite (where `RELEASE` then committed it) or inside the transaction around a timed-out savepoint, which committed it; a savepoint still open when its parent timed out kept writing (in autocommit on SQLite); and a query of the timed-out level waited for that savepoint's body before failing. Closing a level now closes the savepoints open under it with the same error, a savepoint refuses to start, release or roll back under a level that has ended (`TransactionTimeoutException`, or the `StateError` of a query that outlived its transaction), and a query of an ended level fails at once. The timeout suite also runs on MySQL and MariaDB.
- PostgreSQL (`PostgresDriver`, re-exported by `daravel_postgres`): a transaction that rolls back keeps its pooled connection (#155). `package:postgres`'s pool closes the connection behind any error that is not a `PgException`, and a body's errors never are (statement errors arrive as `QueryException`, timeouts and application errors are the application's own), so every rollback, every deadlock retry and every `rollbackAfter` test paid a full reconnect, serialized by the pool. The driver now carries the body's error out of the pool as a value and rethrows it with its stack trace; `runTx` has already rolled back, and a connection the error did break is still discarded.
- Queue worker (#158): a handler that outlived its timeout could commit a transaction after its job was released or recorded as failed; it now rolls back (`OperationCancelledException`). A job that ran longer than `retry_after` on the database or Redis queue was reserved again by a second worker while it ran; the worker now extends the reservation of a running job and warns when a job's timeout (or `--timeout`) is not below `retry_after`. Releases never used up `tries`, so a job blocked by `WithoutOverlapping` was released for ever (and on MySQL a row's `TINYINT` `attempts` eventually overflowed and stalled the queue); `maxExceptions` was never enforced. A `Queue.dispatch()` that was not awaited never pushed.
- Queue bookkeeping (#161): a `JobProcessing` listener that threw left the job reserved (re-run after `retry_after` on the database queue, stuck for good on the memory queue), and a throwing `JobExceptionOccurred`, `JobProcessed` or `JobFailed` listener skipped the release, the failure record or the unique-lock release; such errors are now logged and the bookkeeping goes on. A signal store that failed (`queue:restart` read) ended the worker, as did an error while it waited for work, so a worker started during a database outage died; both are now retried. On PostgreSQL a dropped `LISTEN` connection was never opened again. A push that failed left its unique lock behind (a year by default, skipping every later dispatch of that id) and its debounce owner, so the dispatch already queued was dropped as superseded. `EventDispatcher.listen` kept registration order among listeners of one priority only up to 32 listeners (`List.sort` is not stable). `daravel_redis`: a job whose payload does not decode stayed reserved and was popped again after every `retry_after`; it now goes to `failed_jobs`, as on the database queue. A failure to record a corrupt payload in `failed_jobs` no longer ends the worker.
- Embedded workers (#159): every exit of an embedded isolate, a requested restart included, counted toward the crash budget, so the queue worker stopped for good after five restarts in a minute; and any uncaught asynchronous error in the isolate (a `JobFailed` listener's fire-and-forget future, a background task's lock release) ended it in the middle of its current job. Such errors are now logged and the isolate goes on. The exit outcome now arrives on the same port as the exit, so it is never read too late.
- Scheduler (#160): `stop()` returned from `work()` while tasks still ran, so a deploy or `SIGTERM` during a `withoutOverlapping` task left its lock for 24 hours and the task was skipped as an overlap until then. One throwing filter (`when`) aborted the rest of the minute, every minute, and so did an `onOneServer` task on a non-cluster lock store; a throwing `ScheduledTaskStarting` listener leaked the overlap lock. `onOneServer` keyed its lock on the task name and the scheduler's current minute: two unnamed closures, or two unnamed jobs of one class, blocked each other on every minute, a slow task carried the next one into the following minute's key so it ran on two servers, and each task left a `cache_locks` row per minute for ever (the key held the date).
- `ProcessRateLimitStore` no longer refuses users at a fraction of a limit when requests for one key overlap (#146). Concurrent attempts each leased their own batch of hits from the coordinator and overwrote one another's lease, so the hits of every overwritten lease were counted but never served: with 32 concurrent attempts per round on a limit of 1000, 185 were allowed. Attempts now share a single lease request per key and worker, the next request asks for as many hits as attempts are waiting (up to `maxLease`), and a lease is never replaced while it has hits left. A timer retires expired leases every `leaseTtl`, so a worker that goes quiet gives its unused hits back instead of holding them until the key is asked for again, and a lease granted after `timeout` (the request went through uncounted) is given back when the late answer arrives. `retireExpired()` runs that sweep on demand. Batching works under concurrency as designed: fewer than one coordinator call per eight throttled requests in the regression test.
- Coordinator failures no longer make things worse than they need to (#147). A `process`-store lock acquisition whose answer timed out, though the coordinator had granted it, left the lock held by nobody until its TTL (10 s for `Cache.remember`, 30 s for `flexible`): `ProcessStore.acquireLock` now sends a release for its owner right after the timeout (owner-checked, so a no-op when the lock is someone else's; the coordinator answers a worker's messages in order, so it follows the acquisition) before rethrowing, and `Lock.block` counts such a try as not acquired and tries again. `CacheRateLimitStore` (`CACHE_LIMITER=database`, `redis`) caught no store error, so a database or Redis blip turned every `throttle:` route into a `500`: it now fails open like the process store (`RateLimitResult.degraded`, `onError`), or closed with `failClosed: true` or a `Limit.failsClosed()` limit. The rate limiter's "could not count an attempt" warning is logged at most once a second, with the number of attempts it skipped, instead of once per attempt on top of the overload that caused it. And the `process` store's near cache (`CACHE_PROCESS_L1_TTL`) no longer serves a value past the value's own TTL: a write keeps it for the shorter of the two, and a read asks the coordinator how long the value has left (`getWithTtl`/`manyWithTtl`).
- `ThrottleMiddleware` no longer puts the request's `Host` header in its key (#168): one address rotating `Host` values was never throttled and added a bucket per value to the coordinator's store. See the upgrade note under Changed.
- Logging (#162): a daily log file that could not be opened or written (a full disk, a permission, a directory in its place) was an uncaught asynchronous error, which killed a supervisor worker at boot and, through the respawn limit, the whole server, or, inside a request, silently dropped every later line of the day. `DailyFileHandler` now owns the error path: one notice on stderr, the lines dropped and counted, the file opened again 5 s later (`retryAfter`). Its lines wait in a byte-bounded queue (`maxPendingBytes`, 8 MiB) written by one loop instead of an `IOSink` that buffered without limit while the disk was slower than the log rate, rotation closes the previous day's file only after its lines are written, and `close()` waits for them (up to `closeTimeout`, 10 s).
- Compute pool (#163): a worker spawn that failed (an isolate exiting at start, memory pressure) left the tasks queued behind it waiting for ever; each waiting task now gets a spawn of its own, or the error. `HashManager.checkAgainstDummy` cached a failed dummy hash for ever, so every later call for an unknown user rethrew it; the failed hash is now made again by the next call.
- Outbound HTTP (#164): a request that timed out kept its connection and went on reading the body into memory until `HttpClientFactory.close()`; the connection is now closed on a timeout, and the body read stops. `UpstreamProxy` (`withUpstream`) answered 504 but left the upstream request open, one socket (and, behind PHP-FPM, one worker) per timed-out request until the upstream answered; it now aborts it, as `shadow()` does on a timeout, a failure or a body over the limit. A connection that opens after the timeout is closed too, an upstream that stalls mid-body ends the response after `bodyIdleTimeout`, the upstream has 5 s to accept a connection, and headers named by a `Connection` header are not passed on in either direction (RFC 9110 §7.6.1).
- A request whose body the application does not read (every 404 and 405, a 401, 403 or 429 from middleware, the `413` refusing a declared `Content-Length`, a handler that ignores the body) is answered without waiting for that body (#144). Without a reader `dart:io` read the whole declared body before it wrote the response, with no timeout: a client that sent its body slowly, or stopped, held the response and its in-flight slot for as long as it kept the socket open (two of them made a worker with `HTTP_MAX_IN_FLIGHT=2` answer `503` to everyone), and a `413` refusing a declared gigabyte went out after the gigabyte. The server now takes such a body off the connection itself, as Go's `net/http` does: a body of at most 256 KiB (`ServerEngine.unreadBodyDrainLimit`) is waited for up to 1 s (`unreadBodyDrainTimeout`, never above `HTTP_REQUEST_TIMEOUT`) so the connection stays open; a larger, chunked or late one is not, the response goes out at once and the connection is closed after it. That close is graceful: the server sends the response, half-closes the connection and keeps reading what the client still sends for up to a second, so the client reads its `413` or `404` instead of a connection reset. Requests refused by load shedding and malformed requests are answered the same way. `Request.hasUnreadBody` tells whether the body is still unread, and `Request.bodyStream()` now claims the body when it is called rather than when its stream is first listened to.
- A `multipart/form-data` body that ends or fails inside a part (an upload interrupted mid-transfer, a body without its closing boundary, the body limit reached inside a file) answers `400` (`413` for the limit) at once instead of hanging the request for ever (#145). `package:mime` reports the end of the body only on the stream of parts, never to the part being read, so the parse waited for that part indefinitely, and because the global `MethodOverrideMiddleware` parses form posts before routing, the request timeout did not apply: every such request kept its in-flight slot, a file descriptor and a temporary upload file until the server restarted. The parser now fails the part being read as soon as the body ends or fails, and deletes the file it was writing.
- `parseQueryString` (query strings and form bodies) and the nesting of multipart fields run in linear time for `name[]` appends (#166). Each `[]` scanned every key of its list to find the next index, so a 389 KB form of 40 000 `a[]` pairs, well inside the 1 MiB form limit, blocked a worker for 12 s; 100 000 pairs now parse in milliseconds. The next index is still one past the highest integer key, as PHP's `parse_str` gives it.
- WebSockets and server-sent events no longer buffer without limit for a client that stops reading (#150): `Broadcaster.pipe`, the Pusher server and every `router.ws` handler send through a counted queue, and SSE streams count what the client has not taken (see Changed). Every finished `Response.sse` left a listener on `DrainSignal.future`, holding the stream, its source and whatever it captured until shutdown; streams now remove theirs when they end. A publish racing a server-side close no longer logs `Bad state: StreamSink is closed` per open socket.
- Broadcasting recovers from coordinator failures (#151). A failed `broadcast.subscribe` (a timeout, a full queue) no longer leaves the channel dead in that isolate until a restart: the subscriber gets the error and the next one registers again. A failed unsubscribe is retried when the next message for the channel arrives with nobody listening, and a registration racing an unsubscribe of the same channel waits for it. A Pusher connection whose `leave` fails on close still leaves its other channels (each `leave` is tried twice, then logged), so no ghost members or dead listeners stay behind. A coordinator or scaling-store failure while handling a client message closes the socket with `4100` after a `pusher:error`, where the read loop ended and left a zombie connection until the ping timeout. A scaling relay whose first start failed (Redis down) is no longer cached as failed: the next client starts it again, and the refused client gets `4100`. `PusherServer.publish` sends to several channels at once instead of one round trip after another.
- Broadcast scaling state stays clean (#153). With the database driver a connection that subscribed twice to a channel inserted a second `broadcast_members` row that was never deleted, keeping the user present for ever; a re-subscribe now replaces the connection's row (as Reverb replaces its entry), `leave` deletes every row of the connection on the channel, and neither the database nor the Redis driver announces `member_added` again for it. Members are recorded per worker isolate (`<server>/<worker>`, `DatabaseChannelState.worker`/`RedisChannelState.worker`, `instance`), each isolate beats on its own, and a worker respawned under the same name deletes what its previous life left at its first beat, so a crashed worker's connections stop counting after 30 seconds instead of for as long as the process lives (database and Redis). The database relay backs off to one read a second while no frames flow (`DatabaseBroadcastRelay.idlePoll`), where each worker isolate read every `REVERB_SCALING_POLL`, and `close()` waits for its loop, so no read runs after the application closes the database.
- Presence joins and leaves on the coordinator no longer rebuild the member list from every socket of the channel (#152): members are kept per user with a connection count, so a leave is constant time and a join copies the list once for its snapshot; `connections` (`/metrics`, `coordinator:stats`) is a counter instead of a set of every socket built per scrape. An incoming Pusher message is no longer UTF-8 encoded just to measure it when it cannot exceed `REVERB_APP_MAX_MESSAGE_SIZE`.
- Metrics: the HTTP `method` label took any token a client sent, so 100 000 requests with distinct methods made 100 001 series in two metrics on every worker (+362 MB RSS on one, a 119 MB `/metrics` body and a 930 ms merge on the supervisor's event loop per scrape). Methods outside the standard set are now `other`, every metric is capped by `METRICS_MAX_SERIES`, the coordinator refuses oversized snapshots, and the middleware no longer sorts, escapes and joins the labels on every request (the route label is escaped once per route, the worker label once) (#149).
- `FileStore`: concurrent writes of one key in an isolate went to disk together and their renames over the entry failed against each other on Windows, each retried with a backoff; 200 of them timed out `file_store_processes_test.dart` on a Windows CI runner. Writes of a key in an isolate now run one at a time, and those queued behind a running write collapse into the newest, which completes them all (200 concurrent `put`s of one key: about 1 s to 6 ms on Windows). The temporary file is no longer fsynced before the rename, as Laravel's `file_put_contents` does not; a cache entry can be lost to a power failure, never half written (#167).
- Cache stores (#167): a failing `flexible()` loader was relaunched on every stale hit, its error was an uncaught error of the request (a script exited 255, a bare isolate died), and the caller never learned of it; it is now reported through `onRefreshError`, backs off, and a refresh already running in the isolate takes no lock round trip. `remember()` waiters polled the lock every 100 ms against a wall-clock deadline (49 of 50 waiters got a value computed at 30 ms only at 105 ms, with 250 coordinator messages); concurrent misses in an isolate now share one computation and waiters poll the value from 10 ms. `flush()` released every lock, so `cache:clear` could give a held lock to a second holder. Expired rows and files were never deleted unless read again. `MemoryStore` swept its whole lock map on every new lock once `maxEntries` locks were live (0.9 µs to 81 µs per acquire at 10 000); the sweep is now amortised. `MemoryStore` and `MemoryRateLimitStore` evicted live entries while expired ones stayed. `FileStore.acquireLock` deleted a lock file another process had created but not written yet and took the lock too (3 double grants in 300 rounds), and `releaseLock` could delete the lock of the next owner after an expiry; both now run under the lock's OS mutex, and the lock file is written whole by a rename. `ThrottleMiddleware(...)` built in code counted per isolate in memory, so `failClosed` could never trigger, and `limiterName:` threw "Rate limiter [x] is not defined".
- A revoked JWT could be accepted again before it expired: with an in-memory cache store the denylist shared the `process` store, an LRU of `CACHE_PROCESS_MAX_ENTRIES` (10 000) entries, so an application caching more keys than that there evicted revoked ids silently. They now have a store of their own that only revoked ids fill, which drops expired ids first and logs a warning the first time it has to drop a live one (#169).

## 1.26.0

For applications built on Daravel day to day, from the first reports of a team running it in production. Static files are served by the framework, traversal-proof, with content-hashed URLs and `asset()`; sessions gain Laravel's `redis` and `cache` drivers and no longer hit a duplicate key on MySQL; `SecurityHeadersMiddleware` sends a Content-Security-Policy with per-request nonces; `html.dart` helpers take ids, classes and attributes everywhere and know htmx; and `TestClient.browser()` tests web routes with cookies, CSRF and session assertions. Underneath, rate limits can fail closed, `DB.transaction` takes a timeout, and the coordinator moves typed, deeply-immutable messages and shared strings between isolates (ADR-031, ADR-032).

### Added

- `daravel_test`: `TestClient` tests `web` routes as a browser meets them (#139). `client.browser()` keeps the cookies the application sets in a `CookieJar` (path matching, `Max-Age=0` and past `expires` delete, expiry measured with `Clock.now()`), sends them back, asks for HTML, and sends the `XSRF-TOKEN` cookie back as `X-XSRF-TOKEN` on writes, as Axios does, so `VerifyCsrfToken` accepts form posts (`browser(xsrf: false)` to test the `419`). Laravel's `followingRedirects()`, `withSession(data)`, `withCookie`/`withCookies` (encrypted with Laravel's `CookieValuePrefix`, as `EncryptCookies` expects) and `withUnencryptedCookie`/`withUnencryptedCookies` are there too. `TestResponse` gains Laravel's `assertSessionHas`, `assertSessionHasAll`, `assertSessionMissing`, `assertSessionHasInput`, `assertSessionHasErrors`, `assertSessionDoesntHaveErrors`, `assertSessionHasNoErrors`, `assertAuthenticated`/`assertGuest`/`assertAuthenticatedAs` (the user each guard had when the request ended), `assertRedirectContains`, `assertCookie`, `assertPlainCookie`, `assertCookieExpired`, `assertCookieNotExpired` and `assertCookieMissing`, plus `session` and `cookies`. All of it works over `TestTransport.socket` too. Guide: [Testing](docs/guide/testing.md#web-routes-cookies-session-and-csrf).
- `SessionStore` (core): the session as code outside `daravel_session` sees it, Laravel's `Illuminate\Contracts\Session\Session` reduced. `daravel_session`'s `Session` implements it, and `StartSessionMiddleware` puts the attributes of `request.attributes[SessionStore.seedAttribute]` (set in process only) into the session it starts, which is how `withSession` works without `daravel_test` depending on `daravel_session`.
- Content-Security-Policy: `SecurityHeadersMiddleware(contentSecurityPolicy: Csp()..defaultSrc(['self'])..scriptSrc(['self', Csp.nonce]))` sends the policy on HTML responses (a policy the handler set is kept). The `Csp` builder has a method per common directive plus `directive(name, sources)`, quotes keywords (`self`, `none`, `unsafe-inline`, `strict-dynamic`, `sha256-...`, `nonce-...`), writes hosts and schemes as given, and refuses a source with whitespace, `;`, `,` or a stray quote, so a configured value cannot add a directive. `Csp.strict()` is a starting point and `Csp(reportOnly: true)` sends `Content-Security-Policy-Report-Only`. `request.cspNonce` is the request's nonce (16 CSPRNG bytes, base64, made on first read), which a policy listing `Csp.nonce` sends as `'nonce-...'`, so nonce-carrying inline scripts and styles run without `'unsafe-inline'`. No policy is sent unless one is configured. Guide: [Security](docs/guide/security.md#content-security-policy), including the note that Chrome applies `form-action` to the redirects after a form `POST`.
- `package:daravel/html.dart`: every element helper takes `id`, `classes` and `attributes` (`link`, `meta`, `thead`, `tbody`, `br` and `hr` took none or only some; `strong`, `em`, `code`, `pre`, `li`, `tr`, `th`, `td`, `a`, `button`, `form`, `label` and `img` lacked `id`). `meta(name:, content:)` writes the common form. New helpers: `script(src:, content:, defer:, async:, module:, nonce:, integrity:, crossorigin:)`, `style(css, media:, nonce:)` and `jsonScript(data, id:)`; inline script and style content is written unescaped with every `</script` (`</style`) defused as `<\/script`, and `jsonScript` escapes `<`, `>`, `&`, U+2028 and U+2029 so no value closes the element (`RawTextNode`). `document(bodyAttributes:)` sets the attributes of `<body>` (`hx-headers`). htmx support: `request.isHtmx`, `isHtmxBoosted`, `htmxTarget` and `htmxTrigger` (extension `HtmxRequest`), and `htmxRedirect(request, url)`, which answers an htmx request with `HX-Redirect` instead of a redirect htmx would follow and swap in. Guide: [Responses](docs/guide/responses.md#html) gains a layout and slots pattern and an htmx section.
- Static files (#135): `ApplicationBuilder.withStatic('public', prefix: '/assets')` serves a directory, traversal-proof by construction: it is scanned at boot (dot files and symbolic links skipped) and a request is answered only by looking its path up among the files found, so `..`, `%2e%2e`, `%2f` or a backslash only miss. `asset('neo.css')` (`Assets.url`) gives `/assets/neo.css?v=<first 12 hex digits of the SHA-256>`; a request carrying the current version gets `Cache-Control: public, max-age=31536000, immutable`, any other `public, max-age=300` (`maxAge:`), with `ETag`/304 and ranges from `Response.file` and no `Content-Disposition`. `Assets.vite('resources/js/app.js')` (Laravel's `Vite::asset()`) reads `public/build/manifest.json` (or `.vite/manifest.json`), and the built files it lists are always immutable. With `APP_ENV=local` (`rescan:`) new and edited files are picked up without a restart. `dartisan static:hash` writes `.static-manifest.json` (version, size and modification time per file) so a production boot hashes only files changed since. `StaticFiles` and `StaticAssets` are the classes behind it, and `mimeTypeOf(name)` is the type `Response.file` sends. Guide: [Responses](docs/guide/responses.md#static-files).
- `daravel_session` and `daravel_redis`: the `redis` and `cache` session drivers (#133). `SESSION_DRIVER=redis`, registered by `withRedis()` next to `withSession()` (in either order), is Laravel's `redis` driver: the key `REDIS_PREFIX` + `CACHE_PREFIX` + session id holds the payload as `serialize()` writes a string, with `SESSION_LIFETIME` as its TTL, on the `default` Redis connection or the one `SESSION_CONNECTION` names (an unknown name stops the boot). A Laravel application with the same `APP_KEY`, cookie and prefixes shares the sessions; the value is PHP-serialized even with `REDIS_SERIALIZER=json`. `SESSION_DRIVER=cache` keeps sessions in any cache store, the one `SESSION_STORE` names (Laravel's `session.store`) or the default one. `CacheSessionHandler` is Laravel's `CacheBasedSessionHandler`, `SessionConfig.store` reads `SESSION_STORE`, and `redisSessionHandler` builds the Redis handler. `daravel_redis` now depends on `daravel_session`. Guide: [Sessions](docs/guide/sessions.md#redis-and-cache-drivers).
- Rate limits that fail closed: `Limit.failsClosed()` (`Limit(failClosed: true)`), `ThrottleMiddleware(failClosed: true)` and `ProcessRateLimitStore(failClosed: true)` refuse with `429` and `Retry-After: 1` an attempt the coordinator could not count (an error or a timeout, which flooding requests can cause), where rate limiting lets it through. Meant for limits that guard credentials (login, OTP, password reset), so that overloading the coordinator does not lift them. `RateLimitResult.degraded` marks an attempt the store could not count, and `RateLimiter.attempt(failClosed: true)` refuses it in any store. Rate limiting still fails open by default (ADR-003).
- Typed coordinator messages (ADR-031): `TypedCoordinatorService<M>` answers a typed message in `handleTyped`, and `TypedCoordinatorChannel.callTyped(service, message)` sends one; `LocalCoordinatorChannel` and `RemoteCoordinatorChannel` are both. `ProcessRateLimitStore` sends `RateLimitMessage` and `ProcessStore`'s locks (`acquireLock`, `releaseLock`, `forceReleaseLock`, `lockOwner`) send `LockMessage`, small `@pragma('vm:deeply-immutable')` objects that cross to the coordinator isolate by reference, where a map of arguments was copied entry by entry on every throttled request. `RateLimitGrant` (the answer to a lease) is deeply immutable too. Other cache operations and every other service stay maps, and `CoordinatorService.handle` keeps answering the same rate limit and lock operations as maps. A channel that implements only `CoordinatorChannel` (an application's own, a test double) keeps working: the stores fall back to `call` with the map of `RateLimitMessage.toArgs`/`LockMessage.toArgs`. Fail-open and fail-closed rate limiting behave as before.
- `CoordinatorMessage` (ADR-032): the marker interface of typed coordinator messages, which `RateLimitMessage`, `LockMessage` and `RateLimitGrant` implement. Its documentation states the contract: a `final` class annotated `@pragma('vm:deeply-immutable')` whose fields are only `int`, `double`, `bool`, `String` or other deeply-immutable classes, never a `List` or `Map`. Custom coordinator services may send deeply-immutable classes: such objects cross to the coordinator isolate by reference, so a `List` of 10 000 of them comes back in about 62–72 µs where plain objects take 1.4–1.9 ms (`bench/bin/isolate_payload.dart`, Windows AOT). A test checks that every `CoordinatorMessage` in the framework carries the pragma and that a batch crosses a `RemoteCoordinatorChannel` uncopied.
- `DB.transaction(fn, timeout:)` (`DatabaseManager.transaction`): a body still running when the timeout passes is given up, so a body waiting on a slow external call cannot hold its connection and empty the pool. Its transaction (or savepoint) rolls back inside the driver, the connection goes back to the pool, after-commit callbacks are dropped, and the call throws `TransactionTimeoutException` (a `TimeoutException`, never retried by `attempts`). The body's later queries throw it too instead of running, so nothing it does after the timeout reaches the database. A query already waiting in the database ends only when the database lets it go. Without `timeout` nothing changes.
- `dartisan doctor --production` advises on topology (ADR-031): with `APP_ISOLATES` of 4 or more in one process it notes that endpoints which allocate a lot per request scale better across processes and suggests `APP_PROCESSES` at half the cores with `APP_ISOLATES=2` behind the proxy (`bench/README.md` scenario 13: four isolates of one process 81–90 ms each, four processes 28 ms each); with `APP_PROCESSES` above 1 it reports, as an error, the `CACHE_STORE`, `CACHE_LIMITER` and `QUEUE_UNIQUE_LOCK_STORE` left on `memory`/`process` that `serve` refuses (ADR-027), unless `APP_PROCESSES_ALLOW_UNSHARED_STATE=true`; and with more than one isolate or process it notes `DART_VM_OPTIONS=--new_gen_semi_max_size=128` (81–90 ms to 70–77 ms in the same measurement) without setting it. Defaults, `serve` and the flags are unchanged.
- `daravel_excel`: `CsvSettings(escapeFormulas: true)` writes CSV text cells that a spreadsheet would run as a formula (starting with `=`, `+`, `-`, `@`, a tab or a carriage return) with a leading `'`, so a user-typed `=HYPERLINK(...)` or `=cmd|...` is shown, not run, when the export is opened (CWE-1236). Only `String` cells are touched, and plain numeric text (`-5`, `+6281234567`) is left alone. Off by default, as in Laravel Excel and PhpSpreadsheet. `escapeCsvFormula(text)` does the same for one value. XLSX is unaffected: its text cells are inline strings, never formulas.
- `BelongsTo`, `HasMany` and `HasOne` take `foreignKey` as optional and guess it as Laravel does: a `BelongsTo` from its relation name (`coAuthor` → `co_author_id`), a `HasMany`/`HasOne` from the parent's class name in `ModelDefinition.morphClass` and its primary key (`User` → `user_id`). An explicit `foreignKey` is used as before. `Relation.parentDefinition` is the definition a relation is declared on.
- `ModelDefinition(attributes:)`, Laravel's `protected $attributes`: default attribute values every new model starts with (not dirty), so `create()` inserts them and a non-null accessor reads them without `refresh()`. `dartisan model:sync` warns about a non-null column with a database default that the model does not declare there, whose accessor would throw on a freshly created model.
- `phpJsonDouble(double)`: a double as PHP's `json_encode` writes it (`serialize_precision = -1`, `zend_gcvt`), used by `PhpJsonEncoder` and `Response.json(phpCompatible: true)`.
- `Request.bodyInput()`: the body's fields as `all()` sees them, without the query (Laravel's `getInputSource()->all()`). A middleware that rebuilds the body with `replace()` starts from it, so the fields the client sent keep what `TrimStrings` made of them.
- `CachePrefixShaping`: a cache store that shapes the prefix its `CacheRepository` puts before keys, tag lists and lock names, as Laravel's stores own their prefix. `daravel_redis`'s `RedisStore` implements it (see Changed); `RedisStore(laravelCompat:)` fixes the layout instead of following `COMPAT_LARAVEL_VERSION`.
- The `array` cache store, Laravel's in-memory store and a common `CACHE_STORE` in `phpunit.xml` and `.env.testing`: `CACHE_STORE=array` and `Cache.store('array')` are the `memory` store (`CacheManager.arrayStore`), unless an application registers a store of that name. Before, `array` failed with "Cache store [array] is not defined".
- `TrimStringsMiddleware.defaultExcept`: the keys `TrimStringsMiddleware` leaves untrimmed by default, to extend rather than repeat (`{...TrimStringsMiddleware.defaultExcept, 'pin'}`).
- `RouteEntry.returnsFile(contentType:)`: documents a route that answers with a file (`Response.download`, `Excel.download`, a stream). OpenAPI describes a binary body of that type with `Content-Disposition`, and `dartisan client:flutter` generates a method returning `ApiFile` (the bytes, the file name from `Content-Disposition` and the content type) through the runtime's new `download()`, where it generated `Future<Object?>` and tried to decode JSON. A `raw` response with the new `RouteResponse.binarySchema` (or a non-JSON `RouteResponse.contentType`) is a file too (`RouteResponse.isFile`).
- `Rules.array([keys])` and `RuleBuilder.array` (`ArrayRule`): Laravel's `array` rule, a JSON array or object, with `array:name,email` limiting the keys (see Changed).
- Binary results from worker isolates without a second copy (ADR-031): `Concurrency.runBytes(tasks)` (`ComputePool.runBytes`) is `Concurrency.run` for tasks that return a `Uint8List` (a PDF, a CSV, an image, a compressed body), with the same order, failures, `concurrency` and `timeout`; a result of 32 KB or more crosses as a `TransferableTypedData`, copied once in the worker and moved to the caller, where `run` copies it. `Response.computed(bytes, contentType:)` sends such a result as the body; it is `Response.bytes`, which never copied either, documented for this use. `IsolatePayload.text` and `IsolatePayload.bytes` (`TextPayload`, `BytesPayload`) apply the same rule to an application's own ports: `toWire()` gives a `String`, a `Uint8List` or, from `IsolatePayload.transferThreshold` on, a `TransferableTypedData`, and `IsolatePayload.fromWire` materializes it, exactly once. Text, JSON included, stays a `String`, which the VM shares between isolates without copying.

### Changed

**Upgrading can change what an application sees:**

- `package:daravel/daravel.dart` and `package:daravel/http.dart` now export `Csp`, and `Request` gains `cspNonce` and `hasCspNonce`. An application that declares `Csp` hides it in its import (`hide Csp`); one with an extension adding `cspNonce` to `Request` sees the class member win. `SecurityHeadersMiddleware` sends no Content-Security-Policy unless `contentSecurityPolicy` is given.
- `package:daravel/html.dart` now exports `script`, `style`, `jsonScript`, `RawTextNode`, `htmxRedirect` and the `HtmxRequest` extension, and `package:daravel/daravel.dart` and `package:daravel/foundation.dart` export `escapeHtml` from its new shared declaration (the same name as before). An application that declares one of the new names hides it in its import of `package:daravel/html.dart`. `escapeHtml` in mail and notification HTML now writes `'` as `&#039;`, as `escapeHtml` in `html.dart` and Laravel's `e()` do, where it wrote `&#39;`; both mean the same character.
- `package:daravel/daravel.dart` now exports `IsolatePayload`, `TextPayload` and `BytesPayload` (ADR-031). An application that declares one of those names hides it in its import of `package:daravel/daravel.dart`.
- `package:daravel/daravel.dart` now exports `TransactionTimeoutException` (`DB.transaction(timeout:)`). An application that declares that name hides it in its import of `package:daravel/daravel.dart`. Transactions without `timeout` behave as before.
- `package:daravel/daravel.dart` now exports `asset`, `Assets`, `StaticFiles`, `StaticFile`, `StaticAssets` and `mimeTypeOf` (static files). An application that declares one of these names hides it in its import of `package:daravel/daravel.dart`.
- `Response.file`, `Response.download` and `Storage.response` pin the types browsers check rather than taking them from `package:mime`: `.js`/`.mjs` are `text/javascript`, `.map` is `application/json` (was `application/octet-stream`), and `.css`, `.json`, `.wasm`, `.svg`, `.woff2`, `.woff`, `.ttf`, `.otf` and `.webmanifest` keep their standard types whatever the `mime` version.
- `TypedCoordinatorService`, `TypedCoordinatorChannel`, `RateLimitMessage` and `LockMessage` are new exports: an application that declares one of those names hides it in its import of `package:daravel/daravel.dart`. `CoordinatorChannel` gains no member, so an application's own channel compiles as before. `CoordinatorRequest.args` is typed `Object` (a `Map<String, Object?>`, or a typed message); code that read it as a map casts it first. `RateLimitService` and `ProcessCacheService` now implement `TypedCoordinatorService`, which still implements `CoordinatorService`.
- `CoordinatorMessage` is a new export: an application that declares that name hides it in its import of `package:daravel/daravel.dart`.
- `daravel_session` now exports `CacheSessionHandler` and `daravel_redis` exports `redisSessionHandler` (`SESSION_DRIVER=cache` and `redis`). An application that declares one of those names hides it in its import of `package:daravel_session/daravel_session.dart` or `package:daravel_redis/daravel_redis.dart`. An application that registers its own `redis` driver with `SessionManager.extend` keeps it: `withRedis()` adds the built-in one when the manager is created, before application code can reach the manager. `daravel_redis` depends on `daravel_session`.
- `daravel_excel` now exports `escapeCsvFormula`. An application that declares that name and imports `package:daravel_excel/daravel_excel.dart` hides it in that import (`hide escapeCsvFormula`). CSV output is unchanged unless `escapeFormulas` is turned on.
- `daravel_redis`: with `COMPAT_LARAVEL_VERSION` 10 or lower, a non-empty `CACHE_PREFIX` is followed by `:` in Redis keys (`<REDIS_PREFIX><CACHE_PREFIX>:<key>`), as Laravel's `RedisStore::setPrefix` wrote them up to 10.x (laravel/framework v9.52.16 and v10.48.29; from v11.0.0 the prefix is kept as given, which stays the layout for 11 and later). Before, Daravel wrote the 11+ layout for every version, so an application sharing its Redis cache with a Laravel 10 application did not find Laravel's entries (sessions, counts, locks). Such an application now does. An application on 10 or lower that does not share its cache sees its old Redis entries as missing once after upgrading; they expire as before. The `tiered` store keeps its own layout.
- `PhpJsonEncoder` (and so `Response.encodePhpJson` and `Response.json(phpCompatible: true)`) writes doubles as PHP's `json_encode` does, checked against PHP 8.3.36: a whole double without its fraction (`2.0` is now `2`, `0.0` is `0`, `-0.0` is `-0`), and the E-style below 0.0001 or from 1e17 on (`1.0e-5`, `1.0e+17`, where it wrote `0.00001` and `100000000000000000.0`). Integers are unchanged. A client that told integers from doubles by the `.0` in a PHP-compatible answer sees whole doubles as integers now, as it would from Laravel. `phpJsonDouble` is a new export: an application that declares that name hides it in its import of `package:daravel/daravel.dart`.
- Input transformers (`TrimStringsMiddleware`, `ConvertEmptyStringsToNullMiddleware`, `Request.addInputTransformer`) apply as in Laravel's `TransformsRequest`, checked against laravel/framework 10.48.29:
  - **Only to input as the client sent it.** Fields that `Request.merge` or `Request.replace` set afterwards are kept as given: `' x '` stays `' x '` and `''` stays `''`, where they were trimmed and turned into `null` before. Only a transformer registered after the merge still sees them. This matters to a middleware that merges input it produced, such as a payload decryption. An application that relied on its merged values being trimmed or converted trims them before `merge`.
  - `daravel_teobiefy`'s `teobiefy`, `teobiefy.aes` and profile middleware build the decrypted body from `Request.bodyInput()`, so the clear fields beside `data_enc` keep what the transformers made of them and the decrypted fields arrive as the client encrypted them.
  - **`current_password` is no longer trimmed** by default, as in Laravel's `TrimStrings` (`$except` is `current_password`, `password`, `password_confirmation` in laravel/framework 10, 11 and 12). Before, a current password sent with surrounding spaces was trimmed and then failed `Hash.check` against a password that kept them.
  - **The key is the dotted path.** A transformer now receives `user.password` or `tags.0`, not `password` or `tags`, so `TrimStringsMiddleware(except:)` names a path. The default `{'password', 'password_confirmation'}` no longer leaves a nested `user.password` untrimmed (Laravel trims it too); list it as `user.password` to keep it as sent.
- `dartisan make:model` (with its `--migration`) and `make:controller --model` guess the table and route name with `Str.plural`, as Laravel's `Str::plural` does, instead of adding `s`/`es`: `Stimulus` gets `stimuli`, `Person` `people`, `Quiz` `quizzes`. Only new files are affected; pass `--table` to keep another name. `Str.plural` and `Str.singular` know the Latin plurals doctrine/inflector applies (`stimulus`/`stimuli`, `curriculum`/`curricula`, `syllabus`/`syllabi`, `radius`/`radii`, `focus`/`foci` and the like).
- `SessionStore` is a new export of `package:daravel/daravel.dart` (and `package:daravel/http.dart`), and `CookieJar` and `ResponseCookie` (plus the top-level `encryptCookieValue`) are new exports of `package:daravel_test/daravel_test.dart`: an application that declares one of those names hides it in its import. `TestResponse.assertRedirect(location)` now compares absolute URLs, as Laravel's `assertLocation` does, so `/login` matches a `Location` of `http://localhost/login`; it failed before. A `TestClient` over the socket transport no longer sends the `x-daravel-test-actor` header to the application: the harness removes its own header before the application sees the request.
- `dartisan client:flutter`: a response property declared `oneOf: [X, {type: null}]` (or `anyOf`), the usual JSON Schema for "X or null", is typed `X?` and decoded with `X.fromJson` (#112). It was `Object?`, so the application decoded it by hand. **Behaviour change** after regenerating a client: code that still wraps such a field in `X.fromJson(...)` (`MembershipSession.fromJson(signIn.session)`) compiles as before, since `fromJson` takes `Object?`, but would fail at runtime with `FormatException: Expected a JSON object, got X`. So that it keeps working, the generated `X.fromJson` now returns its argument when it already is an `X`; migrate by dropping the `X.fromJson(...)` around such fields (`signIn.session` is the `MembershipSession?`).
- `dartisan lint` prints each finding as `dart analyze` does, `  info - lib/app/web/assets.dart:14:18 - <message> - no_mutable_static_in_app`, then `1 issue found.` or `N issues found.` (it printed `path:line:column  rule  message` and `N issue(s).`), so a script that parses the plain output needs the new layout; `--json` is unchanged and any finding still exits 1. `formatLintIssue` (`package:dartisan_cli`) formats one finding; an application that declares that name and imports `package:dartisan_cli/dartisan_cli.dart` hides it in that import.
- Under a supervisor, each worker sends its metrics snapshot (every second) and its `WorkerReports` reports (Pulse) to the coordinator as JSON text, which the VM shares between isolates, where it sent maps the supervisor's event loop deep-copied on every message (ADR-031). The coordinator keeps the text and decodes it where it is read: `/metrics` merges the snapshots on a scrape, `WorkerReports.collect` decodes each report. `/metrics` output, metric names and labels, Pulse and `coordinator:stats` are unchanged. A report `WorkerReports.collect` returns is now the JSON-decoded value (the same contents, with `List<dynamic>` and `Map<String, dynamic>` for lists and maps); a number, boolean or `null`, and a value JSON cannot hold (a NaN, a custom sendable object), still travel as they are.
- The `process` cache store sends values to the coordinator as JSON strings, which the VM shares between the isolates of a process, instead of maps and lists, which it copies on the coordinator's event loop (9 ms per MB measured, during which every worker waits). Numbers, booleans and null cross as they are, so `increment` still works on a stored number, and a value JSON cannot encode (a `DateTime`) still crosses as the object. `ProcessStore.encodeWire`/`decodeWire` expose the wire form; the near cache (`CACHE_PROCESS_L1_TTL`) keeps it and decodes per read, so callers still get their own copy. The coordinator's port is a `RawReceivePort`. Guide: [Operations](docs/guide/operations.md#isolates); `bench/bin/isolate_payload.dart` reproduces the measurement.

### Fixed

- A file importing both `package:daravel/daravel.dart` and `package:daravel/html.dart` can call `escapeHtml`: both libraries export one shared declaration, where each declared its own and the call failed to compile as an ambiguous import (`hide escapeHtml` is no longer needed).
- `daravel_session`: the `database` driver no longer answers 500 with a duplicate key on MySQL and MariaDB when a request leaves the session unchanged within the same second (#132). The handler inserted the row whenever the UPDATE reported 0 rows, but MySQL and MariaDB count changed rows, not matched ones. As Laravel's `DatabaseSessionHandler` does, it now remembers whether `read()` found the row and updates it if so, inserts it otherwise, and updates instead when the insert meets a row another request created meanwhile (`UniqueConstraintViolationException`). A write without a read on the same handler looks the row up first.
- `dartisan db:seed --class=X` with a seeder that `bootstrap/seeders.dart` does not list prints `Seeder X is not registered in bootstrap/seeders.dart. Registered: DatabaseSeeder, ...` on stderr and exits 1, where a seeder written by hand but not registered looked as if it had run. `make:seeder` registers the seeders it writes.
- `dartisan e2e:install` writes `"@playwright/test": "~1.64.1"` instead of `^1.48.0`: npm lists `@playwright/test` 1.65.0 while `playwright-core` 1.65.0 is missing from the registry, so `npm install` failed with `ETARGET`. The starter's e2e suite carries the same pin.
- Sanctum tokens with a UUID or ULID id: `TokenGuard(keyType:)` and `AuthManager.token(..., keyType:)` take `KeyType.uuid` or `KeyType.ulid` for a tokens table whose Laravel `PersonalAccessToken` model uses `HasUuids` or `HasUlids`. Such a guard issues tokens with a generated UUID/ULID id (`insertGetId` read back nothing) and finds `<uuid>|<secret>` tokens, which `int.tryParse` refused before, so a Laravel-issued token did not authenticate. A token id that cannot be the table's key (text for an integer key, an integer or a malformed id for a UUID/ULID key) is a miss before any query, so PostgreSQL never compares text with a `bigint` column (an error, so a 500, not a 401). The default stays `KeyType.autoInt`; other key types are refused when the guard is made.
- `FileStore` (`CACHE_STORE=file`, and the `file` store some packages pick for state shared between processes, such as `daravel_permission`'s cache version) no longer fails a write with `PathNotFoundException: Cannot rename file` when processes share its directory, as `dart test` does with one process per test file. Two writes made in the same millisecond took the same temporary file, and a write whose directory another process flushed was not made again. `increment`, `decrement`, `add` and `touch` are now atomic across processes (an OS lock per key) and across the calls of one isolate, so no count is lost; Laravel takes `LOCK_EX` for the same reason.
- `daravel_redis`: a blocking command sent with `RedisClient.command` or `Redis.command` (`BLPOP`, `BRPOP`, `BRPOPLPUSH`, `BLMOVE`, `BZPOPMIN`, `BZPOPMAX`, `BLMPOP`, `BZMPOP`, `XREAD`/`XREADGROUP` with `BLOCK`, `WAIT`, `WAITAOF`) runs on a connection of its own and waits as long as it blocks plus `REDIS_COMMAND_TIMEOUT` (without limit for a timeout of `0`), as the guide said. Before, it went through the shared connection with the 1 s command timeout, so `XREADGROUP … BLOCK 2000` failed with `RedisConnectionException: XREADGROUP timed out after 1000ms`, closed the connection, and held up the commands pipelined behind it. `RedisClient.blockingTimeout(args)` tells how long a command blocks.
- The query builder validates the structural SQL arguments `operator` and `boolean` in every clause: `boolean` must be `AND` or `OR` (any case) on every `where*`, `having` and join condition, and `whereColumn`, `having`/`orHaving`, `join`/`leftJoin`/`rightJoin`, `joinSub` and `JoinBuilder.on`/`orOn`/`where` take only the operators `where` already accepted (`!=` is written `<>`). Anything else throws an `ArgumentError` before SQL is built, and the grammars write only those tokens, even for a hand-built `QueryAst`; before, both arguments went into the SQL text as given. An application that passed another operator to one of those methods (`<=>`, `@>`, `SIMILAR TO`) gets the `ArgumentError` now and writes that condition with `whereRaw`/`havingRaw`.
- `migrate:fresh` (`SchemaBuilder.dropAllTables`) on MySQL and MariaDB drops tables that foreign keys join, where it stopped at the first parent table (`1451 Cannot delete or update a parent row`). It drops the database's foreign keys first, then every table in one `DROP TABLE`, so no pooled connection is left with `FOREIGN_KEY_CHECKS = 0`. `SchemaBuilder.getTables` on MySQL and MariaDB no longer lists views, as Laravel's `Schema::getTables`.
- A composite primary key (`table.primary([...])`) on MySQL and MariaDB is written `PRIMARY KEY (...)` without a name, as Laravel's `MySqlGrammar` writes it. MySQL names every primary key `PRIMARY` but still refused a `<table>_<columns>_primary` name longer than 64 characters (`1059 Identifier name is too long`), leaving the migration half done. `SchemaGrammar.compilePrimaryKey` writes the constraint, so a dialect can change it.
- Timestamps that MySQL and MariaDB give as `Y-m-d H:i:s` text are read as UTC, the zone Daravel writes them in, by `parseDbDateTime` (personal access tokens' `expires_at`, `last_used_at` and `created_at`), by failed jobs' `failed_at` and by `daravel_payments`' `PaymentRecord.paidAt`. They were read in the process's local zone, so with `TZ` other than UTC every token with an expiry was refused as expired (8 hours early at UTC+8). The ORM's `Cast.dateTime` already read them as UTC. CI runs the MySQL tests again with `TZ=Asia/Makassar`.
- `mcp:serve` `db_query` on MySQL and MariaDB runs in a `START TRANSACTION READ ONLY` transaction, as it already did read-only on SQLite and PostgreSQL. A `SELECT` could take row locks (`FOR UPDATE`), advance a MariaDB sequence (`NEXTVAL`) or call a function that writes; the server now refuses those. `GET_LOCK` is refused, since a named lock outlives the rollback, and every query stops after 10 seconds (`MAX_EXECUTION_TIME` on MySQL, `max_statement_time` on MariaDB, `statement_timeout` on PostgreSQL; `readOnlySelect(timeout:)`).
- `dartisan model:sync` writes `Object?` for a `decimal`/`numeric` column without a cast on MySQL, MariaDB and SQLite, with a hint to add `Cast.decimalString(N)` (Laravel's `decimal:N`, N read from the column). It wrote `String?`, which held on MySQL (a string) but threw a `TypeError` on SQLite (a number), for example in tests. Columns with `Cast.decimalString` stay `String`; PostgreSQL's `numeric` stays `String`.
- `dartisan model:sync` fills an empty `// <dartisan:statics>` region with the query shortcuts `make:model` writes (`query`, `find`, `findOrFail`, `create`, `all`, `where`). A region that holds anything is left alone.
- The `array` rule accepts a JSON object as well as a JSON array, as Laravel's `array` accepts any PHP array, and `array:name,email` limits the keys (laravel/framework `validateArray`). Before, `array` was list-only, so a request that a Laravel application accepts (`'stem' => 'required|array'` with an object) failed with 422. The `list` rule string stays list-only and now reports Laravel's `list` message (`The :attribute field must be a list.`), as does `Rules.list()`; it reported the `array` message before. In the JSON Schema of `rulesToJsonSchema` and OpenAPI, an `array` field without `field.*` or `field.key` rules is `"type": ["array", "object"]` (it was `"array"`), and `dartisan client:flutter` types it `Object?` (it was `List<Object?>`); write `list` for a list-only field. `ArrayRule` is a new export: an application that declares that name hides it in its import of `package:daravel/daravel.dart`.
- `dartisan client:flutter`: the page of a `.paginated` route is `ApiPage<T>` (it was `Page<T>`), so a Flutter file importing both the client and `package:flutter/widgets.dart` (or `material.dart`) no longer needs `hide Page`. `Page<T>` stays as a deprecated typedef of `ApiPage<T>` in the regenerated runtime, so code written against the old name compiles with a deprecation hint; files that hid Flutter's `Page` keep working.
- `Model.toJson` serializes models, dates and enums inside any collection, at any depth: a `Set<Model>`, an `Iterable<Model>` that is not a `List`, a `List<dynamic>` and a string-keyed `Map` (in a relation, an attribute or an appended value) give each model's `toJson`, as Laravel's `toArray` does. Before, only a `List<Model>` was serialized, and other collections went to `jsonEncode` as they were, so a nested model failed to encode or skipped its hidden attributes. A `JsonSerializable` that is not a model keeps its own `toJson`, even when it is an `Iterable`.

## 1.25.0

For an application that moves from Laravel route by route. `withUpstream` now forwards forms, uploads, the client's method and its `Host` as sent, and its shadow replay can compare a moved route's answer byte for byte. JWTs are shared with tymon/jwt-auth's `lock_subject`, and Sanctum tokens and JWTs are checked both ways beside real Laravel 8 to 13. Two security checks are new: inline JavaScript built from values (`daravel_lints`), and scripts from another origin without Subresource Integrity (`security:audit`).

### Added

- `daravel_teobiefy`: `TeobiefyCrypto.clientSessionKeys`, libsodium's `crypto_kx_client_session_keys` (the client's rx and tx, crossed with `serverSessionKeys`; a low-order point is refused), for a client of a teobiefy API such as a tool that compares two backends. Checked against a vector made by PHP's sodium. `zstdDecompress` (with `ZstdFormatException` and `ZstdTooLargeException`) is exported, to open the `data` a PHP side compressed with `zstd_compress`.
- `withUpstream(shadowCompare: ShadowCompare.bytes)` (`UPSTREAM_SHADOW_COMPARE=bytes`): the shadow replay compares a moved route's status, headers and body with Laravel's byte for byte, not only the shape of its JSON. `Date`, `Server`, `Content-Length`, the connection headers and `X-Request-Id` are left out (`shadowIgnoreHeaders`); Laravel's session and CSRF cookies are compared by name and attributes; `shadowNormalizeKeys` blanks, per request, JSON values that differ by design on both sides. A drift is `header` or `body` and carries counts and lengths, never values. `ShadowAnswer.headers` holds the upstream's headers. The default stays `ShadowCompare.shape`.
- `daravel_lints`: `no_inline_js_interpolation` reports a value interpolated into an inline `on*=` event handler of generated HTML, a Dart value (`$name`) or a JavaScript template value (`\${name}`) in a page's script. HTML escaping does not make that safe, because the browser decodes the entities before it runs the attribute as JavaScript; the finding points at the value and suggests a `data-*` attribute with `addEventListener`. `LintRule.checkAt` lets a rule report an offset inside a node, and defaults to `check`.
- `dartisan security:audit`: check `DARAVEL-SEC-014` reports scripts and module preloads (medium) and stylesheets (low) loaded from another origin, such as a CDN, without an `integrity` hash; Google Fonts CSS, which differs per browser, is exempt.
- JWT tokens shared with tymon/jwt-auth, Laravel's `jwt` guard with `lock_subject`: `JWT_SUBJECT_CLASS` (for example `App\Models\User`) makes issued tokens carry `prv` (the sha1 of that class name, as tymon computes it), `nbf` and `iss` (`JWT_ISSUER_CLAIM`, written but not checked), and refuses a token whose `prv` names another class. Unset, tokens are as before. With `JWT_TTL` in minutes and `JWT_LEEWAY=0`, a token issued by tymon/jwt-auth 2.2.1 signs the same user in, and the other way round (conformance test with a token tymon issued).
- `bench/interop/laravel_matrix.sh` also checks tokens beside real Laravel 8 to 13: Sanctum personal access tokens both ways with Sanctum's own guard (abilities, `last_used_at`, and from Laravel 10 on `expires_at`), and tymon/jwt-auth JWTs both ways with `lock_subject` (valid, expired, and a `prv` for another class refused on both sides) on every version tymon ^2.2 installs on (9 to 13).

### Changed

**Upgrading can change what an application sees:**

- `daravel_teobiefy` now exports `zstdDecompress`, `ZstdFormatException` and `ZstdTooLargeException`. An application that declares one of those names and imports `package:daravel_teobiefy/daravel_teobiefy.dart` hides it in that import (`hide zstdDecompress`).

### Fixed

- `withUpstream(shadowCompare: ShadowCompare.bytes)`: a session cookie named after the application (`Str::slug(APP_NAME, '_').'_session'`, not only `laravel_session`) is compared by shape, not reported as a drift on every answer that sets it. `ShadowParityRunner.defaultFreshCookies` is now `XSRF-TOKEN` and `*_session` (an entry starting with `*` matches a name suffix), and `withUpstream(shadowFreshCookies:)` or `UPSTREAM_SHADOW_FRESH_COOKIES` replaces the list.
- `apps/virtual_classroom`: the lesson cards bind their buttons with `addEventListener` instead of inline `onclick` code, so a lesson name with a quote can no longer run script in a student's browser (the browser decodes HTML entities in an attribute before it parses the JavaScript). A LiveKit room that cannot be opened is an error everywhere except `local` and `testing` (it was hidden in `staging`), the livekit-client script from the CDN carries a Subresource Integrity hash, the "saving" label is translated, and the meeting resource no longer repeats its `id` as `uuid`.
- `withUpstream`: a form or multipart `POST` that no route matches reaches the upstream with its body. The method override read such a body to look for `_method` and, for multipart, consumed the stream, so uploads through the proxy came back as 502. With an upstream, the override now keeps the raw bytes first, which buffers a form or multipart `POST` in memory in full (up to `HTTP_MAX_BODY`); an application that proxies large uploads sets `middleware.methodOverride = false` so they stream through unread. The proxy now forwards the method the client sent (`Request.originalMethod`), not a `_method` override, because PHP parses a multipart body only for a `POST`; Daravel's own routes still take the override. With `preserveHost`, the client's `Host` is sent as it came: a `Host` without a port used to reach the upstream with the upstream's port, which changed Laravel's `fullUrl()` and every URL it generates.
- `registry_entry_missing` (`dartisan lint`) no longer reports a seeder that a registered seeder imports and runs itself, as Laravel's `DatabaseSeeder` does with `$this->call()`. Jobs, models, migrations and commands still need their own registry entry.

## 1.24.1

A documentation release: the API docs on pub.dev, the guide and the example applications; no change to the API.

### Added

- Example application `apps/cat_exam_demo`: a computer-assisted test with a device lock per candidate, answers saved as they are chosen, a server-side timer, instant scoring and ranking, in English and Indonesian (`withTranslations`, `SetLocaleMiddleware`).
- Every example application has a README with requirements, setup, how to run and try it, tests, troubleshooting, and how to use it outside the repository; `apps/daravel_starter` has its first.
- `apps/virtual_classroom` has a browser page that joins real LiveKit rooms (camera, microphone, raised hands, the teacher muting everyone), in English and Indonesian; its demo routes answer only while `APP_ENV` is `local` or `testing`, and its README says how to run LiveKit and Google Calendar outside the repository.

### Changed

- Documentation: every public API element of every package has a doc comment (pana: 47 % to 99 % for `daravel`), and each guide page ends with the Laravel equivalents it supports and the API to look up, so the guide names every entry of the parity table.

## 1.24.0

### Added

- Pulse: `PULSE_PARITY_DRIFT_THRESHOLD` marks a route on the Shadow parity drift card once it drifts that often in the period.
- `daravel_scout`: Laravel Scout on the database engine, with `LIKE` and full text search on the model's table, and `semantic()` and `hybrid()` on PostgreSQL with pgvector or MariaDB.
- Example application `apps/websocket_demo`: a chat with rooms over WebSockets and `Broadcast`, an echo socket, and an HTTP endpoint that pushes to the sockets.

## 1.23.1

A fix for applications that share their database with Laravel.

### Fixed

- The database cache store read a value Laravel wrote to a shared table as an error. It is now a cache miss.

## 1.23.0

The parts of Laravel 13 a growing application reaches for: JSON:API resources, checked byte for byte against a real Laravel 13, `Concurrency` on warm isolates, `Process`, vector columns on PostgreSQL and MariaDB, debounced jobs, and automatic eager loading. For a migration: shadow parity compares a moved route with Laravel under real traffic, and `LegacyKey` makes `MAX(id) + 1` safe with parallel writers. Tested beside real Laravel 8 to 13.

**Upgrading can change what an application sees:**

- A `mariadb` connection now has `SqlDialect.mariadb`, not `mysql`. Code that compares `dialect == .mysql` should use `dialect.isMySqlFamily`, and an exhaustive `switch` on `SqlDialect` or on `Cast`, which gained `VectorCast`, stops compiling until it names the new case.
- A job whose model is gone now fails at once, as in Laravel, instead of using up its tries. `deleteWhenMissingModels` drops it instead.
- `TransactionCommitted` and `TransactionRolledBack` are now sent. They existed before and never fired, so a listener registered long ago starts to run.
- `package:daravel/daravel.dart` now exports `LegacyKey`. An application that declares its own `LegacyKey` stops compiling wherever a file imports both (`'LegacyKey' is imported from both ...`). Move to the framework's class (`LegacyKey.next(table)` and `LegacyKey.insert(table, values)`), or keep yours with `import 'package:daravel/daravel.dart' hide LegacyKey;`.

### Added

- Transaction events: `DB.listenTransactions`, with `poolWait` and `depth`, forwarded as `TransactionBeginning`, `TransactionCommitted` and `TransactionRolledBack`, of which the last two existed and were never sent. Pulse counts a transaction's wait for a connection.
- `DaravelUri`: Laravel's fluent `Uri`, with PHP's reading and writing of the query.
- `package:daravel/process.dart`: `Process.run`, `pipe`, `pool` and `fake`.
- `Queue.route`: where a job type goes, in one place, and `withoutDelay()` on a dispatch.
- `deleteWhenMissingModels`. A missing model now fails a job at once, as in Laravel, instead of using up its tries.
- `debounceFor`, `debounceMaxWait` and `debounceId`: only the last dispatch of a burst runs.
- `Model.automaticallyEagerLoad` and `withRelationshipAutoloading()`: the models of a result load their relations together, through `load` and `loadMissing`, and so do the models those bring in. An N+1 loop becomes one query per relation, and a later `load` still refreshes.
- `Concurrency`: `run`, `defer`, `runIfLarge`, `sync` and `fake`, on a pool of warm worker isolates, also as `package:daravel/concurrency.dart`.
- `JsonApiResource` and `JsonApiCollection`: Laravel 13's JSON:API v1.1 shape, with `?fields[type]=` and `?include=`. The kernel awaits a new `PreparedResponsable.prepare` before `toResponse`, so a route that returns a resource loads what the query asks for.
- `JsonSchema`: a typed builder for JSON Schema documents, like `Illuminate\JsonSchema`.
- Shadow parity: `withUpstream(shadowSampleRate:)` replays a sample of the `GET` and `HEAD` requests Daravel answers to the upstream, after the response, and reports differences in status, content type and JSON shape to the log and `ShadowParityDrift`.
- pgvector: `Blueprint.vector`, `tsvector` and `vectorIndex`, `Schema.ensureVectorExtensionExists`, `Cast.vector`, `whereVectorSimilarTo`, `whereVectorDistanceLessThan`, `orderByVectorDistance` and `selectVectorDistance`. On PostgreSQL and MariaDB 11.7 or newer; MySQL gets the column. MariaDB reads a vector through `selectVector`.
- Pulse: a Shadow parity drift card, from `ShadowParityDrift`.
- `LegacyKey`: keys for tables without a sequence, where Laravel code writes `MAX(id) + 1`, safe with parallel writers on PostgreSQL, MySQL, MariaDB and SQLite.

## 1.22.0

What most Laravel applications reach for every day: forms that post `_method`, validation that redirects back, file downloads with `Range`, 22 more validation rules, route model binding with scoping, subdomains, JSON columns, and helpers on relations. `daravel_pulse` now shows N+1 queries and connection waits, and `daravel_teobiefy` reads the Zstandard frames real clients send.

**Upgrading can change what an application sees:**

- A failed validation in the `web` group redirects back, unless the client expects JSON. `Request.expectsJson` follows Laravel: an XHR that asks for HTML is not JSON.
- `_method` is on by default. A POST route that streams a form body needs `middleware.methodOverride = false`.
- Since 1.21.1 a `try` around `next` catches nothing, in any middleware. Read the new `response.exception` instead.
- `whereJsonContains` sends JSON on MySQL and PostgreSQL. Code that encoded the value itself now encodes it twice.
- `UniqueRule.ignore` is a method; the field is `ignored`.

### Fixed

- PostgreSQL `inet`, `cidr`, `macaddr` and `macaddr8` columns came back as undecoded bytes, so comparing one with `request.ip` always failed. They are text now, as PostgreSQL prints them, and `model:sync` types them as `String`.
- Validation errors in a JSON session use the bag format of Laravel 13 (`{default: {format, messages}}`), which its `Store::marshalErrors` needs.
- `whereJsonContains` sends a JSON document on MySQL and PostgreSQL, as Laravel: a plain number or string failed there.
- `daravel_teobiefy`: refusals (406, 409, 413, 401) follow the route's response profile, as upstream's `api()->response()`.
- `accepted_if` and `declined_if`: with a `boolean` rule on the other attribute, `true` and `false` compare as booleans, and `:other` uses the custom attribute names.

### Changed

- `Request.expectsJson` follows Laravel: an XHR that asks for HTML, as an Inertia visit does, no longer counts as JSON.

### Added

- `Response.exception`, Laravel's `$response->exception`: since 1.21.1 an exception no longer passes through `next`, so a `try` around `next` catches nothing, not only in transaction middleware. A middleware reads it here instead.
- `DB.transaction(attempts: n)` waits a short random time between retries (decorrelated jitter, 2 to 250 ms), so isolates that collided do not collide again. Frozen test clocks retry at once.
- `QueryExecuted.poolWait`: the time a query waited for a connection, apart from `time`. PostgreSQL and MySQL measure it while a listener is registered.
- `daravel_pulse`: cards for N+1 queries and query storms (`PULSE_N_PLUS_ONE_THRESHOLD`, `PULSE_QUERY_STORM_THRESHOLD`) and for connection waits (`PULSE_POOL_WAIT_THRESHOLD`).
- `dartisan route:diff --by-prefix`: progress per module.
- `Cache.touch(key, ttl)`, `WithoutOverlapping(key, shared: true)` and `ReadThroughDisk`, Laravel's read-through filesystem for moving files to a new disk gradually.
- Subdomain routing: `router.group(domain: '{tenant}.example.com')` and `.domain()`, with routes of the same path on different hosts, host parameters before path ones, and `router.url()` on that host. `Request.fake` now takes its host from a `host` header, as the socket path does.
- Route model binding: `router.bindModel('post', Post.definition)`, `{post:slug}`, `.scopeBindings()` (implied by a custom column, as in Laravel) so another owner's row is a 404, `.withoutScopedBindings()`, `.withTrashed()` and `.missing()`. It is explicit: a Dart handler has no parameter types to tell a model from an id.
- ORM helpers: `BelongsTo.withDefault`, `HasOne.latestOfMany`, `oldestOfMany` and `ofMany` (one query when eager loading), `syncWithoutDetaching`, `toggle` and `updateExistingPivot`, on `BelongsToMany` and on the model, `updateQuietly`, `deleteQuietly`, `namedGlobalScopes` with `withoutGlobalScope(name)`, and `QueryBuilder.whereNone`.
- JSON columns: `where('meta->lang', 'id')`, `orderBy` and `update({'meta->lang': 'en'})` on SQLite, PostgreSQL and MySQL, as Laravel compiles them. Writing a nested path needs its parent on PostgreSQL and MySQL, as in Laravel; SQLite creates it. Tested live on SQLite, PostgreSQL, MySQL 8.4 and MariaDB 11.
- `withoutMiddleware(['csrf'])` takes aliases, groups, types and instances, also those from an outer group.
- 22 validation rules: `gt`, `gte`, `lt`, `lte`, `decimal`, `multiple_of`, `min_digits`, `max_digits`, `date_equals`, `timezone`, `required_with_all`, `required_without_all`, `required_if_accepted`, `present_if`, `prohibited_if`, `prohibited_unless`, `prohibits`, and the `exclude` family, which leaves attributes out of `validated()`. Numbers compare as exact decimals. `timezone` also accepts old IANA aliases, and not `per_country`.
- `Rules.enum_`, and `Rules.unique(...).ignore(id)`, `.where(...)` and `Rules.exists(...).where(...)`. Both rules accept `schema.table`, which failed with an `ArgumentError`.
- `Response.download`, `Response.file`, `Storage.download` and `Storage.response`, with RFC 6266 file names, `ETag`, and `Range` (206) when given the request. `deleteFileAfterSend` removes a temporary file once it was sent. Several ranges in one request get the whole file.
- `_method` and `X-HTTP-Method-Override` turn a POST into PUT, PATCH or DELETE, on by default as in Laravel; only form bodies are read. `Request.originalMethod` keeps the verb on the wire.
- A failed validation in the `web` group redirects browsers and Inertia back, with errors and old input flashed (`session.errors`, `session.old`); clients expecting JSON keep the 422. `Response.back` ignores a foreign `Referer`.
- Remember-me cookies in `SessionGuard`: `attempt(..., remember: true)` and `login(user, remember: true)` write Laravel's `remember_web_<sha1>` cookie, and either side can log in from the other's.
- Payload profiles of teobiefy-laravel-api-response 0.3 in `daravel_teobiefy`: `withTeobiefyProfiles()` and the `teobiefy.profile` middleware (route patterns, XChaCha20, ChaCha20 and AES-256-GCM with key ids, HMAC-SHA256, replay protection). Responses are raw frames; requests may use any frame `ext-zstd` writes, read by a pure Dart decoder.
- `ModelQuery.orderByRaw`, `KeyType.manualInt` (Laravel's `$incrementing = false` on an integer key), `Request.inputSync` for model scopes, and `Clock.nowIn('Asia/Makassar')`.

## 1.21.1

Four fixes in the core. The first matters most: a handler that failed lost its session changes, so a logout followed by an error left the user logged in.

**Three of them can change what an application sees:** a middleware that wraps `next` in a transaction now gets a response instead of an exception, so it does not roll back on its own, as in Laravel; `insert()` refuses a row with other columns than the first, where a missing one used to write `NULL`; `Cast.integer` gives `0` for text with no leading number, not `null`.

### Fixed

- An exception skipped the route middleware around it: a handler that failed lost its session changes and its `Set-Cookie`, so a `logout` followed by an error left the user logged in, and error responses had no `X-RateLimit-*` headers. It now becomes a response at the layer that threw it, as Laravel's pipeline does, and every outer middleware finishes. Metrics and Pulse record the real status instead of 500 for every exception. **A middleware that wraps `next` in a transaction now gets a response, not an exception, so it does not roll back on its own.**
- `insert()` with several rows dropped the columns the first row did not name, silently. A row with other columns than the first is now an `ArgumentError` before any SQL runs, also when it names fewer: Laravel's statement fails too.
- `Cast.integer` turned the string `168.6`, as PostgreSQL returns `numeric`, into `null`. It now reads strings as PHP's `(int)`: `168`, and `0` for text with no leading number.
- `WithoutOverlapping` kept its lock in the `process` store whatever `QUEUE_UNIQUE_LOCK_STORE` said, so workers in other processes ran the same job together. It now uses that setting.

## 1.21.0

The web session guard, and a round of fixes from running beside real Laravel
8 to 13 applications (`bench/interop/laravel_matrix.sh`).

**Three changes can affect a running application:** relation keys in
`Model.toJson` are now snake_case (`Model.snakeAttributes = false` keeps the old
keys); a middleware placed before `auth` on a route no longer sees bindings;
PostgreSQL date columns without a cast are text in JSON, not ISO-8601.

### Fixed

- Route bindings ran before every route middleware, so a guest got a 404 that told which records exist (and paid for a query) where Laravel answers 401 or 429, and a binder could not read the authenticated user. They now run where `SubstituteBindings` runs: after the cookies, session, CSRF, authentication and rate limit middleware (the new `RunsBeforeBindings` marker), before the rest. **A middleware placed before `auth` on a route no longer sees bindings.**
- The `accepted`, `accepted_if`, `declined` and `declined_if` rules did not exist: the rule string threw, which answered 500 instead of 422. `Rules.accepted()` and the others, in the `RuleBuilder`, and known to `invalid_validation_rule`.
- `Model.toJson` wrote relation keys as declared (`tipeUjian`); Laravel writes `tipe_ujian`. **This changes the JSON of camelCase relations.** `Model.snakeAttributes = false` or `snakeAttributes: false` on a `ModelDefinition` keeps the old keys.
- PostgreSQL date columns without a cast reached JSON as ISO-8601; Laravel gets PDO's text (`2024-01-02 10:20:30`). They are still `DateTime` in Dart (`DatabaseDateTime`). `created_at`, `updated_at`, `deleted_at` and cast columns are unchanged.
- `Schema.hasTable`, `getColumns` and `model:sync` looked only in the current PostgreSQL schema, and missed partitioned tables and views: `schema.table` now works as in Laravel, and `model:sync` and `model:show` see views.
- `model:sync` typed `Cast.decimal` as `String`, and on PostgreSQL gave `String` for dates and booleans, whose getters crashed, and `int` for `interval`. Types now follow what each driver returns.
- Paginator links always carried `page`, which Laravel 8 to 11 do not write: it now follows `COMPAT_LARAVEL_VERSION` (12 and later).
- Paginator labels were always English: they come from `pagination.previous` and `pagination.next` when the application has them. `validation.*` lines (`withTranslations`, `lang/<locale>.json`) now win over the bundled messages of the same locale.

### Added

- `SessionGuard` (`auth.session<User>('web', provider)`, `daravel_session`): Laravel's session guard on the same `login_web_<sha1>` key and, from `COMPAT_LARAVEL_VERSION=12`, `password_hash_web`. A login holds on both sides of a shared store. Remember-me cookies are not supported yet.
- `Cast.decimalString(places)`: Laravel's `decimal:N`, a string rounded half up without a double.
- `DB_SEARCH_PATH` (or `DB_SCHEMA`) and `Schema.hasView`.
- `Teobiefy.api(..., includeDataCount: false)`.
- `bench/interop/laravel_matrix.sh`: Daravel beside real Laravel 8 to 13 applications on one database (sessions both ways in both formats, encrypted or not; `Crypt` and bcrypt both ways; 422, 404 and 405 bodies byte for byte; `dartisan adopt`).

## 1.20.1

Three fixes found while adopting a Laravel 13 application. Sessions written
as JSON were overwritten, which logged users out of Laravel; `test:e2e --serve`
could run `migrate:fresh` on the database of a `DB_URL` in `.env`; and
`dartisan adopt` left an application on another version's formats.

### Fixed

- `daravel_session` treated a JSON session (`'serialization' => 'json'`, the laravel/laravel 13 skeleton) as empty and overwrote its row in PHP `serialize()` format, which logged the user out of the Laravel application sharing the store. Both formats are now read, also with `SESSION_ENCRYPT`, and a stored session is written back in the format it has.
- `dartisan e2e:install` overrode only `DB_DATABASE` for `test:e2e --serve`, so a `DB_URL` in the project's `.env` sent `migrate:fresh --seed` to the real database. `playwright.config.ts` now sets `DB_CONNECTION=sqlite` and `DB_URL=sqlite:<E2E_DATABASE>`. **Run `dartisan e2e:install --force` in existing projects, or make the same change by hand.** Projects whose migrations need PostgreSQL or MySQL test a running server with `--url`.
- The tests from `dartisan new` and `make:test` had the same gap with `DB_DATABASE=:memory:`; they now set `DB_CONNECTION=sqlite` and `DB_URL=sqlite::memory:`. Existing projects with a `DB_URL` should change their tests' `env:` the same way.
- `dartisan adopt` treats Laravel 8 to 13 as supported and writes `COMPAT_LARAVEL_VERSION` for the version it finds: an adopted Laravel 8 application answered with Laravel 12's error and validation formats. The old message still said the conformance suite pins Laravel 12.

### Added

- `SESSION_SERIALIZATION` (`php` or `json`): the format of new sessions, `php` by default and `json` with `COMPAT_LARAVEL_VERSION=13`. `dartisan adopt` copies it from the Laravel project's `config/session.php`, because a Laravel application upgraded to 13 keeps `php` unless it added the key.

## 1.20.0

A new logo, and the items of Blueprint #58 (runtime hardening and
streaming) that 1.18 and 1.19 had not already shipped: a coordinator port
that kept a single-isolate server alive, connection-pool sizing in
`doctor` for MySQL and MariaDB, a single-pass PHP JSON encoder and
streamed JSON arrays from the query builder.

### Fixed

- `Application.serveWith` with one isolate and an embedded queue worker or scheduler (`SERVER_EMBED_QUEUE` / `SERVER_EMBED_SCHEDULER`) left the coordinator's `ReceivePort` open after the server stopped, so the process did not exit on its own; the port is closed with the embedded workers (`Coordinator.isListening`).

### Added

- `dartisan doctor` compares the connection pool with the server's `max_connections` on MySQL and MariaDB too (`SHOW VARIABLES LIKE 'max_connections'`), and the product counts `APP_PROCESSES` and the embedded queue worker and scheduler: `DB_POOL_SIZE × (APP_ISOLATES + embedded) × APP_PROCESSES`. The MySQL/MariaDB CI job runs the doctor tests.
- `Response.json(phpCompatible: true)` encodes in one pass (`PhpJsonEncoder`): the same bytes as before (a 2 000-value randomised test and the fixtures check it), without the intermediate string and its rewrite. 1 000 rows × 40 columns (1.24 MB of PHP JSON, AOT, SQLite): 17–18 ms against 21–23 ms (plain JSON of the same rows: 9–10 ms).
- `Response.streamJson(items, wrap:, phpCompatible:)` (Laravel's `response()->streamJson()`), `jsonArrayBytes()` and `QueryBuilder.streamJson(chunk:)`: a JSON array written as the rows arrive, a page at a time, byte for byte what `Response.json` writes for the collected list, so a large result set is never held whole and no model is built. It bounds memory, not CPU: 30 ms streamed against 23 ms for `get()` plus `Response.json` on the same 1 000 × 40 rows.
- `bench/bin/wide_profile.dart` reports `encode_php_json_ms`, `php_json_bytes`, `stream_json_ms` and `stream_json_php_ms`.

### Changed

- New Daravel logo: an infinity loop, blue for Dart and red for the Laravel heritage, framed
  in gold ornament, replacing the geometric dragon. `docs/brand` now starts from the
  illustration in `docs/brand/source`: `tool/brand/generate.dart` crops and rounds its tile,
  keys the transparent and single-colour marks out of the navy background and keeps the
  stroke-built wordmark for the lockups. `daravelLogoDataUri` and `daravelFaviconDataUri`
  carry the new icon, so the starter's welcome page and the API reference page show it.

## 1.19.1

A fix-only patch: `db:replicate` no longer fails a sync when an application
writer keeps the write lock past `busy_timeout` at the moment the replicator
rolls its log over.

### Fixed

- `db:replicate` no longer fails a sync when an application writer takes the write lock
  between the replicator's checkpoint and its roll-over and keeps it past `busy_timeout`:
  the roll-over waits for the next sync, as it already did when a reader blocked the
  checkpoint.

## 1.19.0

The rest of what a Laravel 8 port onto 1.18 asked for, each checked against
Laravel on GitHub: the `date_format` rule, sessions that Laravel 11 to 13
would write by default (the `sessions` table, `SESSION_ENCRYPT`,
partitioned cookies), and `json_encode` bytes where clients compare them.
`daravel_session` now defaults to `SESSION_DRIVER=database`.

### Fixed

- `db:replicate` no longer fails its first sync when the application holds
  the write lock for longer than `busy_timeout`: the marker row it writes to
  start a log is retried, since that writer is writing the log anyway.
- `ProcessSupervisor` no longer takes a socket connected to itself for a
  ready child: on Linux, dialling a free port of the ephemeral range can
  open a TCP connection to itself.

### Added

- The `date_format` validation rule (`date_format:Y-m-d,d/m/Y`, `Rules.dateFormat`), as Laravel's `validateDateFormat`: the value must read with PHP's `createFromFormat('!' . $format)` and format back exactly, so `2026-02-30` fails `Y-m-d`; `phpDateMatchesFormat`.
- `daravel_session`: `SESSION_ENCRYPT` (the payload encrypted with `Crypt`, as Laravel's `EncryptedStore`) and `SESSION_PARTITIONED_COOKIE` (`Partitioned` on the session and `XSRF-TOKEN` cookies); `Response.withCookie(partitioned:)`.
- `teobiefy.aes:php` and `TeobiefyAesCbc.encrypt(phpJson:)`: the clear text and the envelope written as PHP's `json_encode`.
- `Response.json(phpCompatible: true)` writes a `PhpObject` as an object, so `const PhpObject('stdClass', {})` is `{}` (`(object) []`) while an empty map stays `[]`.

### Changed

- `daravel_session` defaults to `SESSION_DRIVER=database`, as laravel/laravel 11 to 13 (`config/session.php`); 1.18 took `file` from an old skeleton. Set `SESSION_DRIVER=file` to keep the files, or run `CreateSessionsTable`.

## 1.18.1

Two Laravel parity fixes found while moving a Laravel 8 port onto 1.18.0:
error bodies are written byte for byte as Laravel writes them, and the
validator stops on an attribute after a failed `required` as Laravel does.

### Fixed

- Error bodies are written as Laravel 8 to 13 write them
  (`Handler::prepareJsonResponse`): pretty-printed with four spaces and `/`
  unescaped for every HTTP error, the 500 and the 413, while 401
  `Unauthenticated.` and 422 stay compact. The JSON values do not change;
  clients that compare bytes now get the same body from both frameworks.
- The validator stops on an attribute once one of Laravel's implicit rules
  fails (`required`, `present`, `filled`, `required_*`, as
  `Validator::shouldStopValidating`): `{"code": null}` against
  `required|string` now reports only "The code field is required.", not
  "must be a string" too. `unique` and `exists` are not queried for an
  attribute that already failed another rule
  (`hasNotFailedPreviousRuleIfPresenceRule`).

## 1.18.0

Lessons from porting a Laravel 8 application to Daravel, made general.
`daravel_session` joins the release line: Laravel's sessions in a file or the
`sessions` table, encrypted cookies and CSRF, shared with a Laravel
application on the same `APP_KEY`. `COMPAT_LARAVEL_VERSION` answers with the
error and validation bodies of Laravel 8 to 13, the conformance suite now
pins Laravel 13, and `Crypt.encrypt` carries PHP `serialize()` so values move
between the two frameworks. `APP_PROCESSES` runs several server processes
behind a proxy for endpoints that do not scale across isolates, embedded
workers share the server's coordinator, and the MySQL driver reads rows in
half the time.

### Added

- From a real migration of a Laravel 8 application (review #56):
  `DB_STRICT`, `DB_SQL_MODES` and `DB_ISOLATION_LEVEL` on MySQL and
  MariaDB, with the `sql_mode` Laravel sets (`'strict' => false` lets
  legacy inserts without every `NOT NULL` value through, as in Laravel);
  `Request.current` for the request being handled anywhere in its call
  chain; asynchronous exception renderers; `doctor` flags packages
  resolved on another operating system (a `pub get` on the Windows host
  of a WSL or DDEV project); and the guide shows API groups outside
  `/api`.
- SQLite replication (Blueprint #30): `dartisan db:replicate` streams a
  SQLite database to a storage disk (S3, R2, ...) as it changes, as
  Litestream does: a page-exact snapshot, then the committed frames of the
  write-ahead log, checked as SQLite checks them, and a new snapshot
  whenever continuity cannot be proven. `db:restore` rebuilds the newest
  state or the state as of a moment (`--at`), and `--if-missing` suits a
  container start. Chaos tests restore under concurrent writes and after
  the replicator is killed.
- `daravel_payments` (Blueprint #40): Midtrans (Snap), Xendit (invoices)
  and Stripe (Checkout) behind one `Payment.checkout()`. Webhooks are
  verified as each gateway documents it (Midtrans' SHA-512 signature,
  Xendit's callback token, Stripe's timestamped HMAC with its five-minute
  tolerance) and applied exactly once: an idempotency log, the payment
  row locked, the amount compared with the order's, status moves that
  only go forward, and `PaymentPaid` (and failed, expired, refunded,
  amount mismatch) dispatched after the commit. `Payment.fake()`,
  `dartisan payment:check` for a missed webhook, and the
  `CreatePaymentTables` migration.
- The strangler fig proxy (Blueprint #29): `withUpstream()` puts Daravel
  in front of the Laravel application being migrated. Routes Daravel has
  answer from Daravel; every other request, whatever its method, streams
  to Laravel unchanged (bodies, cookies, redirects, compression), with
  `X-Forwarded-*` headers, 502 when Laravel is down and 504 when it is too
  slow. `dartisan route:diff` shows which Laravel routes Daravel answers
  already, from `php artisan route:list --json`.
- `daravel_teobiefy`: the OpenSSL AES-256-CBC `{data_enc, iv}` envelope of Laravel APIs that encrypt with `openssl_encrypt`: `TeobiefyAesCbc`, `withTeobiefyAesCbc()` (key from `OPENSSL_KEY`) and the `teobiefy.aes` middleware (`:body`, `:decrypt`), checked against NIST SP 800-38A and `openssl enc`; no MAC, legacy compatibility only (review #56 §2.6).
- `Cast.dateTimeFormat` (Laravel `datetime:FORMAT` / `date:FORMAT`, formatted in UTC as Laravel 8 to 13 do) and `formatPhpDate`; appends keep an existing attribute's position. No `COMPAT_LARAVEL_VERSION` switch is needed: the behaviour is the same in every version (ADR-025 §4).
- `APP_PROCESSES` / `serve --processes=N` (ADR-027): several server processes on consecutive ports behind a reverse proxy, for endpoints that gain nothing from more isolates (shared heap); refused with per-process stores unless `APP_PROCESSES_ALLOW_UNSHARED_STATE=true`.
- `package:daravel/foundation.dart`, `http.dart`, `database.dart`, `auth.dart`, `validation.dart`: subsets of the barrel for files whose names collide with it.
- `doctor --fix-tooling`.
- `daravel_session` (Blueprint: sessions, Tier 2 gap closed): Laravel-compatible sessions in a file or the `sessions` table (`base64(serialize($attributes))`), `EncryptCookiesMiddleware` with Laravel's cookie value prefix, `VerifyCsrfTokenMiddleware` (`_token`, `X-CSRF-TOKEN`, `X-XSRF-TOKEN`, the `XSRF-TOKEN` cookie, 419), `request.session`, flash data, `regenerate`, `invalidate`, `CreateSessionsTable`; `withSession()` registers the `web` middleware group.
- `Crypt.encrypt`/`decrypt` use PHP `serialize()` like Laravel (ADR-026): values encrypted by either framework are read by the other; JSON payloads from 1.17 still decrypt.
- `COMPAT_LARAVEL_VERSION` (8 to 13, default 12; ADR-025): the Laravel
  major whose wire formats the application answers with. 10 to 13 share
  them (checked against each release's source). 9 uses the older
  validation messages (`The email must be a valid email address.`); 8
  also answers `The given data was invalid.` for every 422, an empty
  404 message and `... not supported for this route.` for a 405.
- `Request.cookies`, `Request.cookie(name)`, `Request.hasCookie(name)`,
  `Response.withCookie(...)` and `Response.withoutCookie(name)`, written in
  the format Laravel 11 to 13 send (Symfony's `Cookie`).
- `Response.json(data, phpCompatible: true)`: the bytes of PHP's
  `json_encode()` (`\/`, `\u` escapes, `[]` for an empty map), in one pass
  over the native encoder's output; `phpJsonFromDart` and `phpRawUrlEncode`.
- `isolateSizingAdvice`: `serve` notes one HTTP isolate in production on a
  machine with more cores, and `doctor` says which shared stores replace
  state kept in statics.
- Benchmark scenario 13 (1 000 rows of a 40-column table) and
  `bench/bin/wide_profile.dart`; the harness also runs against MySQL and
  MariaDB (`--database=mariadb://...`).
- `CACHE_PROCESS_MAX_ENTRIES` bounds the `process` cache store (10 000 by
  default, fixed before); `doctor --production` warns when a JWT denylist
  lives in the `memory` or `process` store.

### Changed

- `daravel_mysql` reads rows in one pass instead of three maps per row: a 1 000 × 40 `SELECT` takes about half the time (21 ms to 10 ms).
- The database cache store writes `forever` entries as ten years from now (Laravel's `DatabaseStore::forever`), not the constant 9999999999 that overflowed MySQL's `integer` column.
- `Request.replaceCookies`, `Response.withHeaderList`, `Encrypter.keys`.
- Boot runs with the application's container as `Container.current`, so
  `App`, `Config` and `env` work in providers, bindings and routing
  callbacks (they threw "No Daravel container is active" there).
- Embedded queue and scheduler isolates share the server's coordinator
  (process cache, rate limits, locks); each had its own before, so a token
  revoked by a job stayed valid for the HTTP workers.
- The conformance suite cites laravel/framework 13.x; Laravel 10 to 12
  write the same formats (ADR-025).
- `no_sql_string_interpolation` reports `raw`, `select`, `statement` and
  `insertGetId` only on a database receiver (`DB`, a connection or query
  builder, a builder chain), and accepts interpolation of literals and
  `const` names of the file. `no_mutable_static_in_app` also reports a
  final static that starts as an empty collection (`static final _hits =
  <String, int>{}`), and both of its messages name the shared stores.
- `phpJsonEncode` (cursor pagination) runs in one pass instead of one
  write per character.
- `daravel_excel` depends on `xml` ^7.0.0 (was ^6.6.1): pub.dev took 10
  points off 1.17.0 because the constraint left out xml 7.

## 1.17.0

`daravel_pulse` joins the release line: a dashboard of the running
application after Laravel Pulse, merged across its worker isolates through
the coordinator's new worker reports. `dartisan` gains `test:stress`, an
application under load with a report safe to publish, and `e2e:install`,
`make:e2e` and `test:e2e`, Playwright suites that CI now runs against the
starter.

### Added

- `dartisan test:stress` (Blueprint #45): your application under load,
  wherever it runs. It finds the scenarios the application answers (health
  check, ping, a 404, `/api/auth/me` with a synthetic user's token, a
  rate-limited login, `--path` routes), warms up, runs rounds over several
  connections and client isolates, and reports throughput (mean ±
  standard deviation) and p50/p95/p99 latency. A 5xx, a request without a
  response, an unexpected status, `--max-p95` or `--min-rps` fails it, for
  CI. `--export-public` writes a report safe to publish from a list of
  allowed fields: never the target, tokens, the synthetic user or custom
  routes.
- `dartisan e2e:install`, `make:e2e` and `test:e2e` (Blueprint #46): a
  Playwright suite in `tests/e2e`, over HTTP and in Chromium: health and
  404 bodies, token authentication from register to logout, Laravel's 422
  body, login rate limiting, the welcome page without console errors and
  its security headers. `test:e2e --serve` starts the application on a
  fresh `database/e2e.sqlite` first; `--url` tests a DDEV site or staging.
  The starter carries the suite and CI runs it on every commit.
- `daravel_pulse` (Blueprint #32): a dashboard at `/pulse` after Laravel
  Pulse. Requests by minute (count, server errors, latency), slow requests
  by route pattern, slow queries by SQL (never the bindings), exceptions by
  class and first application frame with their trace, slow and failed jobs,
  queue sizes and the `failed_jobs` of the period, over 1, 6 or 24 hours.
  Each isolate records in bounded memory; under a supervisor the workers
  send their reports to the coordinator, so the page shows the whole
  process. Laravel Pulse's threshold keys
  (`PULSE_SLOW_REQUESTS_THRESHOLD`, ...), the `viewPulse` gate in the
  examples, 403 outside local without middleware, and a nonce-based CSP
  with no external assets. `dartisan pub:add pulse` installs it.
- `WorkerReportService` and `WorkerReports` in `daravel`: a coordinator
  service that keeps the latest report of each worker isolate by topic and
  forgets a worker that exits, for pages that show the whole process.

### Fixed

- `Application.shutdown()` after a boot that failed or never ran no longer
  throws `LateInitializationError` for `logger`, which hid the real error
  when a test's tearDown shut such an application down.

## 1.16.0

`daravel_medialibrary` joins the release line (first published as 1.15.0):
files and images attached to models on spatie/laravel-medialibrary's table
and file layout, with image conversions in pure Dart. `dartisan` gains
`security:audit`, a black-box check of a running server for deployment
mistakes, a `coordinator:stats` that reads the running server, and a
distroless Docker image. `apps/virtual_classroom` shows the first-party
packages working together. Every package now ships an example, and
`tool/publish_checks.dart` keeps the publish order and examples in place,
so every package scores its full pub points again.

### Added

- `daravel_medialibrary` (Blueprint #37): files and images attached to
  models with spatie/laravel-medialibrary v11's `InteractsWithMedia`,
  collections (`singleFile()`, accepted MIME types, their own disks) and
  conversions, on Spatie's `media` table and file layout
  (`<id>/<file>`, `<id>/conversions/<file>-<conversion>.jpg`), so a Laravel
  application on the same database and disk reads, serves and deletes the
  media Daravel adds and the other way round
  (`bench/interop/medialibrary.sh`). Images are converted in pure Dart in
  a separate isolate, with Spatie's resize rules (`width`, `height`, `fit`
  and `crop` in order, JPEG at GD's quality by default, EXIF rotation);
  queued conversions run as `PerformConversionsJob`. File names are
  cleaned and refused as Spatie does (`shell.php.jpg` included);
  `media:regenerate` and `media:clean`.
- `apps/virtual_classroom` (Blueprint #47): an example application in which
  the first-party packages work together. Teachers schedule lessons in
  their classrooms; students join them in LiveKit rooms with a token
  signed per participant (the teacher as the room's admin), from 15
  minutes before the start; published lessons are put in Google Calendar
  with the students as guests by a queued job. Roles, query filters and
  the activity log are wired in, and the feature tests fake LiveKit and
  Google over `Http.fake()`.
- `dartisan build --docker --distroless`: the generated `Dockerfile` runs
  on `gcr.io/distroless/cc-debian12:nonroot` (no shell or package manager,
  non-root; about 84 MB for a new project), its writable directories
  prepared in the build stage.
- Every published package lists its GitHub Sponsors page as `funding` on
  pub.dev.
- `dartisan coordinator:stats --url=<server>/metrics` reads the running
  server's coordinator instead of the command's own (always idle) one: the
  queue against its limit, refused calls, and round trips by service with
  p50/p99, and says what to do (`CACHE_LIMITER=database`,
  `CACHE_PROCESS_L1_TTL`, Redis). `/metrics` gains
  `coordinator_call_duration_seconds{service}`,
  `coordinator_call_timeouts_total{service}`,
  `coordinator_in_flight_peak` and `coordinator_max_queue`.
- `dartisan security:audit`: a black-box audit of a running server for
  deployment mistakes, with single harmless requests: security headers,
  version banners, `.env` / `.git` / database / logs served, path
  traversal, `TRACE`, CRLF injection, stack traces in errors, deep JSON,
  CORS reflecting any origin, cookie flags, `/metrics` and the log viewer
  left open, plain HTTP. Only content that proves a leak counts. Reports
  for the terminal, JSON or SARIF (GitHub code scanning); exits 1 at
  `--severity` for CI.
- `THIRD_PARTY_NOTICES.md` (and one in `daravel`, `daravel_test` and
  `daravel_medialibrary`): the MIT notices of the Laravel validation
  messages Daravel reproduces and of the Spatie behaviour
  `daravel_medialibrary` follows.
- `daravel_google` and `daravel_teobiefy` ship an example.

## 1.15.0

Two first-party packages join the release line: `daravel_excel` (XLSX and
CSV exports and imports with Laravel Excel 3.1's concerns, streamed in
constant memory and checked against Laravel Excel both ways) and
`daravel_log_viewer` (a page that reads the log files from their end,
filters them and follows them live). `dartisan pub:add` installs any
first-party package by name or alias and wires it into the project. A
command in an application with `withPermissions()` no longer hangs after
its work is done.

### Added

- `daravel_log_viewer` (Blueprint #53): `withLogViewer(middleware: [...])`
  serves a page that reads the application's log files: Daravel's daily
  JSON logs and Laravel's Monolog files, newest first, filtered by level
  or text, with stack traces, and new entries live over server-sent
  events. Files are read from their end a block at a time (the newest 50
  entries of a 500 MB file in under a millisecond, 17 MB of process
  memory); secrets are masked in context and text; only `.log` files of
  the folder open; the page has a nonce-based Content-Security-Policy and
  no external assets, and answers 403 outside local until it has
  middleware.
- `daravel_excel` (Blueprint #39): XLSX and CSV exports and imports with
  Laravel Excel 3.1's concerns. Exports stream from a query (a chunk at a
  time), a collection or a stream to a download, a disk or bytes, at a
  constant 24 MB for 10 000 to 500 000 rows; imports map rows to models
  (one by one or in batches), collections or callbacks, validate each row
  with Daravel's rules and report failures with their sheet row numbers
  (a 422 keyed `<row>.<attribute>`), in one transaction. XLSX is written
  and read with a streaming ZIP and XML pipeline of its own (a limit
  against ZIP bombs), CSV as PhpSpreadsheet writes and reads it;
  `make:export` and `make:import`. `bench/interop/excel.sh` checks the
  files against Laravel Excel.
- `dartisan pub:list`, `pub:search` and `pub:add` (alias `install`): find
  and install first-party packages by name or alias. `pub:add` adds the
  dependency, registers the package in `bootstrap/app.dart`, patches its
  migrations and commands into the registries and documents its settings
  in `.env.example`; the database and Redis packages go through
  `db:install` and `redis:install`. Typos stop with a suggestion, and a
  package outside Daravel is added only after confirmation or `--yes`.

### Changed

- `ValidationException` can be extended (`base` instead of `final`), so a
  package can throw a validation error of its own that the exception
  handler renders as Laravel's 422 (`ExcelValidationException`).

### Fixed

- A command in an application with `withPermissions()` (any package that
  subscribes to a broadcast channel at boot) never exited: the package
  cancelled its subscription after the application had closed the
  `Broadcaster`, which then opened a new port that nothing closed.

## 1.14.0

Two first-party packages join the release line: `daravel_activitylog`
(spatie/laravel-activitylog v4 on its `activity_log` table, checked against
Laravel 12 with Spatie both ways) and `daravel_s3` (a `Storage` disk on S3
and S3-compatible stores, signed with SigV4 in pure Dart), both first
published as 1.13.0. The server gains limits that hold without extra
middleware (`HTTP_MAX_BODY`, `HTTP_IDLE_TIMEOUT`, a WebSocket frame limit)
and database timeouts (`DB_CONNECT_TIMEOUT`, `DB_QUERY_TIMEOUT`). A review
of the queue worker, the scheduler, storage, mail, the coordinator and the
packages fixed what could crash a worker, leak a connection or a secret,
or let a client's input go further than intended; the details are below.

### Added

- `DB_CONNECT_TIMEOUT` and `DB_QUERY_TIMEOUT` (seconds, `0` for none) for
  PostgreSQL and MySQL: the PostgreSQL statement timeout was a fixed 30 s,
  which cancelled a long `CREATE INDEX` in a migration, and MySQL had none
  at all, so a statement stuck on a lock wait or a half-open connection
  held its pooled connection for ever and, once the pool was full, every
  request on the isolate queued behind it. `daravel_mysql` now passes the
  timeout to `mysql_dart`, which kills the query on expiry.
- `HTTP_IDLE_TIMEOUT` (`ServeOptions.idleTimeout`, 60 s): how long a
  keep-alive connection may sit without a request before the server
  closes it, so idle sockets a client opens and never uses are bounded;
  the field existed but had no environment setting.
- A WebSocket frame limit (`router.ws(..., maxPayloadBytes:)`,
  `Response.webSocket(maxPayloadBytes:)`, 1 MiB by default): a larger
  frame fails the connection as it arrives. `dart:io` sets no limit of
  its own unless the build defines one, so one client could make a
  worker buffer a frame of any size. The Pusher server caps frames at
  `REVERB_APP_MAX_MESSAGE_SIZE` plus 1 KiB, before buffering instead of
  after.
- `HTTP_MAX_BODY` (`ServeOptions.maxBodyBytes`, 50 MiB; `0` for none): a
  body limit every request starts with (`Request.defaultMaxBodyBytes`,
  on served and synthetic requests alike), so an
  application that does not register `BodyLimitsMiddleware` (which
  tightens it to 1 MiB for JSON and forms) still refuses a 10 GB upload
  with `413` instead of buffering it in memory. A declared
  `Content-Length` above it is refused before the body is read.
- `daravel_livekit`: webhooks older than `maxAge` (five minutes, 30 s of
  skew either way) or dated in the future are refused with 401, closing
  the replay window a token's lifetime left open
  (`LivekitWebhookReceiver.maxAge`, `Livekit.webhook(request, maxAge:)`);
  `Livekit.webhook` also remembers each event id in the cache for that
  window and refuses a repeat, so a replay inside the window is refused
  too.
- `daravel_livekit`: `RoomServiceClient` retries a Twirp call whose
  connection failed before it was sent, or that LiveKit answered 502
  or 503, up to `retries` (2) more times with exponential backoff and
  jitter from `retryDelay` (200 ms); a timeout or any other answer is
  final, since the call may have been processed. The HTTP client's
  `ConnectionException` carries `isTimeout` for that distinction.
- `daravel_activitylog` (Blueprint #38): spatie/laravel-activitylog v4 on
  its `activity_log` table, so Laravel and Daravel share one log
  (`bench/interop/activitylog.sh` checks it against Laravel 12 with Spatie
  4.10, both ways). `LogsActivity` with `ActivityLogObserver` records
  `created`, `updated` (with `old` values), `deleted` and `restored` as
  Spatie does; `LogOptions` has Spatie's builder methods (`logOnly` with
  relation and JSON attributes, `logOnlyDirty`, `dontSubmitEmptyLogs`,
  ...); `activity()` logs by hand with placeholders; the request's user is
  the causer; `LogBatch.within`; `Activity` with Spatie's scopes,
  `subject()` and `causer()`; `activitylog:clean`. The activity is written
  in the model's transaction, and what Spatie keeps in singletons (a
  disabled log, a forced causer, a batch) is scoped to a zone.
- `Model.getChanges()`, Laravel's `getChanges()`: the attributes the last
  `save()` wrote.
- `daravel_s3` (Blueprint #52): a `Storage` disk on AWS S3 and
  S3-compatible stores (Cloudflare R2, MinIO, DigitalOcean Spaces, Google
  Cloud Storage), configured from Laravel's `AWS_*` variables with
  `withS3()`. Requests are signed with AWS Signature Version 4 in pure Dart
  (checked against AWS's published S3 examples), bodies stay binary and
  downloads stream. `putStream` holds one 8 MiB part at most and becomes a
  multipart upload (aborted on failure) for longer streams; `copy` is
  server side, `delete` batches `DeleteObjects` per thousand keys, and
  `makeDirectory` writes the `dir/` marker Laravel writes.
  `temporaryUrl` and `temporaryUploadUrl` presign `GET` and `PUT`, and
  `temporaryUploadForm` signs a `POST` policy that caps an upload's size
  and content type (`content-length-range`), all on the
  testable clock and work on `Storage.fake()` disks too. One contract suite
  runs against `LocalDisk`, `MemoryDisk` and `S3Disk`, over an in-process
  S3 that verifies every signature, and on RustFS in CI.

- `daravel_teobiefy` (Blueprint #34, phase 1): the encrypted API payloads
  of teobiefy protocol v1, as a Laravel API implements it, so that API's
  clients talk to Daravel unchanged. `Teobiefy.handshake` derives a pair of session
  keys per client with X25519 (libsodium's `crypto_kx`), kept in the cache
  under Laravel's key with a sliding TTL; the `teobiefy` middleware opens
  `data_enc` requests and seals the `data` of JSON responses with
  ChaCha20-Poly1305 IETF (zstd-framed, base64 or `enc_v: 2`), and answers
  `409 SESSION_KEY_REQUIRED` rather than plain data. Checked against
  vectors from libsodium and frames read by the reference `zstd`.
  `withTeobiefy()` reads Laravel's `LIBSODIUM_SESSION_TTL`,
  `LIBSODIUM_PAYLOAD_V2_ENABLED`, `LIBSODIUM_LEGACY_KEY_ENABLED` and
  `LIBSODIUM_LEGACY_KEY`.
- `Request.merge(input)` and `Request.replace(input)`, Laravel's
  `$request->merge()` and `$request->replace()`: change the body's fields
  that `all()`, `input()` and validation read.

### Changed

- `HmacJwtKey` (so `JwtCodec.hs256`) refuses an empty secret with
  `ArgumentError`: HMAC over an empty key signs and verifies like any
  other, so a secret that was never set accepted tokens anyone could
  mint. The guard's `JWT_SECRET` already had to be 32 bytes; this is the
  floor for every other use of the codec.
- `dartisan migrate:rollback`, `migrate:reset`, `db:seed` and
  `migrate --seed` refuse to run under `APP_ENV=production` without
  `--force`, as artisan's do (plain `migrate` is unchanged); a
  framework error in any command is one `Error:` line and exit 1 rather
  than a stack trace and exit 255 (`--verbose` or `DARAVEL_DEBUG=true`
  keeps the trace); `mcp:serve` also refuses `down` and `env:encrypt` in
  production.
- `dartisan doctor --production` fails unless `APP_ENV=production`: the
  checks that only apply there (debug mode, the key, `/metrics`, the
  queue, hashing) were skipped under any other environment, so the gate
  passed on a configuration never deployed as such. Under production it
  now also reports a missing `APP_KEY` (error), `HASH_VERIFY=false`,
  `BCRYPT_ROUNDS` below 10 and `HTTP_MAX_BODY=0` (warnings), and a
  plain-`http` `APP_URL`,
  `HASH_DRIVER=pbkdf2` and secrets in a plain `.env` (notes). A missing
  `.env` is a note when `APP_ENV` comes from the OS environment, so the
  gate passes inside the image `build --docker` produces.

### Fixed

- `daravel_s3`: a request that times out is aborted (its socket used to
  wait for an answer nobody read, out of the pool for as long as the
  peer kept it); a response body that goes quiet for the client's
  `timeout` is cut off with `ConnectionException` instead of holding the
  handler for ever; a request S3 answered 500, 502, 503 (`SlowDown`) or
  504, or whose connection failed before a response, is sent again up
  to `retries` (3) more times with exponential jittered backoff from
  `retryDelay` (100 ms), as the AWS SDKs do; a connection reset during
  a send now surfaces as `ConnectionException` (the catch bound to
  Daravel's `HttpException`, not `dart:io`'s, so it escaped unwrapped);
  and `readStream` downloads get the same quiet-body timeout as `get`.
- `DB.transaction(attempts: n)`: the after-commit callbacks ran inside
  the retry, so a callback failing with a deadlock or serialization error
  re-ran the body after it had committed, committing its writes again.
  They now run after the retry scope; as in Laravel, the first callback
  to throw stops the rest and surfaces to the caller.
- `daravel_permission`: `hasRole`, `hasAllRoles` and `hasExactRoles`
  given a `Role` of another guard no longer match a role of the same name
  under the model's guard (Spatie compares `Role` objects by key).
- `daravel_teorion`: `scopes[0][params]=x` (not a map) is read as no
  parameters instead of a 500.
- SQLite: a connection whose setup fails after the file is opened (a file
  that is not a database, one that stays busy) closes its handle; it used
  to stay open, keeping the file locked, and every retry leaked one more.
- `MemoryStore` sweeps expired locks once there are `maxEntries` of them;
  a lock that expired without a release (its holder crashed) stayed for
  ever, so one lock name per order or user only grew the map
  (`MemoryStore.lockCount`).
- `ProcessRateLimitStore` sweeps the expired leases and blocks of keys it
  no longer limits once `maxKeys` (10 000) are tracked, and keeps batch
  sizes in order of last use, dropping the older half when full; every
  key a worker ever limited (one per client IP) stayed until it was asked
  for again (`ProcessRateLimitStore.trackedKeys`).
- `daravel_permission`: a revocation is relayed through the coordinator
  to the other worker isolates, which drop their caches as soon as the
  message lands instead of at their next read of the shared version (up
  to a second); the version stays as the fallback.
- `daravel_permission`: the per-isolate access cache is bounded
  (`PermissionRegistrar.maxCachedModels`, 10 000); one entry per model
  ever checked stayed until the isolate exited.
- `daravel_google`: once Google answers `invalid_grant`, the refresh
  token is remembered as revoked on the OAuth client (`GoogleOAuth.isRevoked`)
  and by the `UserCredentials` (`revoked`), so neither credentials kept
  alive nor ones built afresh per request ask the token endpoint again;
  `replace` installs the token of a new consent and discards a refresh
  of the old one still in flight.
- `daravel_google`: `Google.serviceCalendar()` shares one service-account
  token per isolate, scopes and subject (`Google.serviceCredentials`,
  `ServiceAccountCredentialsCache`); it used to sign an RS256 assertion
  and call Google's token endpoint on every call. `UserCredentials` stores
  a refreshed token before keeping it, so a store that fails is retried on
  the next call instead of leaving memory and database apart.
- Scheduler: `withoutOverlapping` locks name the task and its expression
  and are taken separately from the single-server minute lock (a task
  with both used to take only the minute's lock, so nothing prevented
  overlap); an unnamed closure with `withoutOverlapping` is refused at
  run, since every unnamed closure shared one lock. `LocalDisk.putStream`
  writes through a temporary file, so a failed stream leaves no
  truncated file.
- Scheduler: `schedule:work` starts each minute's run without waiting
  for the previous one, as Laravel's does, so a task that hangs or takes
  minutes no longer stops the scheduler or skips the minutes in between
  (`withoutOverlapping` keeps such a task from running beside itself).
- Queue worker: a row whose payload does not decode is removed and
  recorded in `failed_jobs` (it was re-reserved after `retry_after` and
  crashed every worker in turn), a job whose `fromJson` throws fails
  like an unknown job, a transient database or cache error is logged and
  waited out instead of ending the worker, and a job released after a
  timeout, whose handler is still running, stops the worker with exit
  code 1 for a restart so attempt 2 does not run beside attempt 1.
- Validation: `min`, `max`, `between` and `size` measure a string by
  its numeric value when the attribute also carries `numeric` or
  `integer`, as Laravel does; every form and query input is a string,
  so `numeric|max:100` passed `"500"` by its three characters. The
  validators `dartisan client:flutter` generates measure it the same way.
- Storage, mail and schedule: a disk path with a control character (a
  NUL, which Windows truncates a name at) is refused; a failed SMTP
  `AUTH LOGIN` no longer quotes the base64 password into its exception,
  which reached `failed_jobs` and the log; a `MailAttachment` content type
  with a line break is refused (header injection); the STARTTLS handshake
  is bounded by `MAIL_TIMEOUT`; and a cron expression with both day
  fields set (`0 0 1 * 1`) matches either day, as Vixie cron and Laravel
  do (it required both, so such schedules never ran).
- The error of a malformed `DB_URL` masks the password
  (`ConnectionConfig.redactUrl`); it used to quote the whole URL,
  `user:secret@` included, into `doctor`'s output and the boot log.
- The coordinator bounds the last frames it keeps for cache channels
  (`ChannelMembershipService.maxCachedFrames`, 10 000, expired first);
  a frame stayed until its channel was read again, so one cache channel
  per user or document grew it without bound.
- A worker isolate that exits (a crash, a kill) no longer leaves ghosts
  behind in the coordinator: its presence-channel members vanish from
  `users` and `channel` and its broadcast ports are dropped
  (`WorkerAwareService`, `Coordinator.forgetWorker`; `join` and
  `subscribe` carry the worker's name). Members it held used to stay in
  every presence channel for ever, and every respawn added a dead port
  the fan-out kept sending to.
- Supervisor: a worker that does not become ready within `readyTimeout`
  is killed; it used to go on booting, bind the port and serve untracked
  next to its replacement. A worker that reports `WorkerFailed` while
  being respawned is counted once (its exit used to be counted again and
  respawned twice), and a `WorkerReady` nobody waits for is ignored. `stop()` returns at once when every worker is
  already gone instead of waiting for the shutdown deadline, a respawn
  that completes during a drain is drained, and a message with an
  unknown worker index is dropped instead of thrown out of the inbox
  listener (on the main isolate, where that ends the process).
- Coordinator: a service answer that cannot be sent to a worker (a
  `ReceivePort`, a socket) is answered as a `CoordinatorException`
  instead of thrown out of the coordinator's port listener, which runs
  on the supervisor's main isolate. `RemoteCoordinatorChannel.call` after
  `close()` fails at once (it used to wait for the timeout and restart
  the sweep timer).
- `dartisan migrate --seed` runs the root seeder; the flag was declared
  and never read (`migrate:fresh --seed` worked).
- `daravel_livekit` refuses to work with an empty API secret: HS256 over
  an empty key verifies whatever was signed with one, so a server whose
  `LIVEKIT_API_SECRET` was unset accepted webhooks anyone knowing the API
  key (the `iss` of every client token) could sign. `LivekitToken.toJwt`,
  `LivekitToken.verify` and `LivekitWebhookReceiver.receive` throw
  `StateError` on an empty secret, and boot fails (not just warns) when
  `LIVEKIT_API_KEY` is set but the secret is not.
- `daravel_mysql`: `close()` drains in-flight statements before closing
  the pool (`mysql_dart` never completes callers queued for a connection
  once the pool is closed, so a graceful shutdown could hang), and the
  `connect()` probe is bounded, since `mysql_dart` opens its socket
  without a timeout.
- `daravel_teobiefy`: `LIBSODIUM_STRICT_PAYLOAD` (off by default) keeps
  clear keys sent beside `data_enc` out of the input and answers `406` to
  a clear body from a client that holds a session.
- `daravel_teobiefy` refuses a replayed request: every nonce a session
  uses is remembered (`TeobiefySessions.useNonce`, the cache's `add` for
  the session's TTL) and a body sent again is `406`, recorded only after
  its tag checked out so a forgery cannot burn a genuine nonce. A clear
  body from a client with no key is `409 SESSION_KEY_REQUIRED` before the
  handler runs (it used to run on the clear data and only the response
  was refused), and a presented session id the store does not know is
  `409` even with the legacy key, instead of a `406` the client cannot
  act on.
- `daravel_teorion` closes three holes a client's query parameters opened:
  `allowedWiths` is matched by full path (`author` no longer opens
  `?withs[]=author.posts.comments`, nor a relation the model does not
  define, which was a 500); `?visibles[]=` un-hides only attributes the
  filter lists in the new `allowedVisibles` (empty by default: a client
  could un-hide `password` hashes; `DisallowedVisibleException` in strict
  mode); and `?per_page=` / `?max_results=` are clamped to the new
  `TEORION_MAX_PER_PAGE` (`TeorionConfig.maxPerPage`, 100) with values
  below 1 meaning the default (`-1` dumped the table, `0` divided the
  paginator by zero).
- A request whose `Host`, `X-Forwarded-Host` or `X-Forwarded-Proto` header
  does not parse as a URI (`Host: [::1`, a space) is answered with `400`
  and the connection closed. `Request.fromHttpRequest` throws
  `BadRequestHttpException` for it; it used to throw `FormatException`
  out of the server's listen callback, which ended the serving isolate:
  one malformed request stopped a single-isolate server, and five within a
  minute made a supervisor exit with its crash-loop code.
- `MemoryDisk.deleteDirectory('')` (the disk of `Storage.fake()`) refuses
  the disk root with a `StorageException`, as `LocalDisk` does. It used to
  return `false`, so a test passed where the real disk throws.

## 1.13.0

Two first-party packages for a virtual classroom next to a Laravel
application join the release line: `daravel_livekit` (LiveKit's server
SDK, checked against a LiveKit server and LiveKit's PHP SDK) and
`daravel_google` (OAuth tokens in google/apiclient's JSON, service
accounts, Google Calendar events with Google Meet links), both first
published as 1.12.0. From the architecture audit of 2026-10-27: per-worker
load shedding (`HTTP_MAX_IN_FLIGHT`, `HTTP_MAX_QUEUE_DELAY`), `doctor`
notes on isolates, log level and SQLite, worker-labelled and coordinator
metrics, an operations guide and reconstructed ADRs, and benchmarks that
measure overload in an open loop. Presence channels no longer repeat or
reorder member events across broadcasting servers.

### Added

- `daravel_google` (Blueprint #49): Google for Daravel. `GoogleOAuth`
  (the consent URL with offline access, the code exchange, refresh and
  revoke), `GoogleServiceAccount` (key files and RS256 assertions per
  RFC 7523, checked byte for byte against OpenSSL, with domain-wide
  delegation), credentials that refresh a minute early with one refresh
  for concurrent calls, and `GoogleCalendar` (events with guests and
  Google Meet links: create, get, list, patch, replace, delete).
  `GoogleToken` reads and writes google/apiclient's token JSON, so a
  Laravel application and a Daravel one share a stored token.
  `withGoogle()` reads `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`,
  `GOOGLE_REDIRECT_URI`, `GOOGLE_APPLICATION_CREDENTIALS`,
  `GOOGLE_CALENDAR_ID` and `GOOGLE_CALENDAR_IMPERSONATE`.
- Load shedding, per worker isolate, off by default: above either limit a
  request is refused before routing with `503 Service Unavailable`,
  `Retry-After: 1` and `{"message":"Service Unavailable"}` (a body-less
  request keeps its keep-alive connection), so an overloaded worker fails
  fast instead of queueing until every client times out. `HTTP_MAX_IN_FLIGHT=N`
  (`ServeOptions.maxInFlight`, `serve --max-in-flight=N`) caps requests
  awaiting I/O at once; the slot is released after `terminate()` and an
  upgraded WebSocket holds none. `HTTP_MAX_QUEUE_DELAY=200ms`
  (`ServeOptions.maxQueueDelay`, `serve --max-queue-delay`) refuses
  requests while the worker's event loop runs that late, measured by a
  5 ms timer, the limit that sees CPU-bound or SQLite work (such a
  handler never counts as in flight). The health probes are never
  refused. Refusals are counted in `http_requests_shed_total` and logged
  at most once a second, naming the limit hit; `ServerEngine.inFlight`,
  `queueDelay` and `shedRequests` expose the numbers. `serve --watch`
  passes both options on to the server it runs and restarts.
- `dartisan new` projects (and the starter's `.env.example`) set
  `HTTP_MAX_QUEUE_DELAY=200ms`, so a new application sheds load instead of
  queueing without bound; `HTTP_MAX_IN_FLIGHT` stays commented out.
- `bench/`: scenario `11-overload` floods scenario 2's endpoint with
  `--overload-connections` (512) against a server without a limit, with
  `HTTP_MAX_IN_FLIGHT=--max-in-flight` (32), and with
  `HTTP_MAX_QUEUE_DELAY=--max-queue-delay` (50ms) added, reporting goodput,
  p99 and the share refused. The load generator counts `503`s apart from
  errors, and `--scenarios` ids now match exactly (`1` no longer selects
  `11`). `bench/public.sh` runs it `RUNS` times and reports it.
- `bench/`: `--database` takes a PostgreSQL URL as well as a SQLite path, so
  scenarios 2–4 and 11 run against PostgreSQL seeded with the same data;
  when nothing answers there the harness prints "postgres scenarios
  skipped" and exits 0. The nightly benchmark runs them against a
  PostgreSQL service container, and `public.sh` includes scenario 11 in
  its PostgreSQL runs.
- `dartisan db:install pgsql` adds `DB_POOL_SIZE=10` and
  `HTTP_MAX_IN_FLIGHT=40` (about 4 × the pool) to the PostgreSQL block of
  `.env.example`: a worker waiting on PostgreSQL does not lag, so
  `HTTP_MAX_QUEUE_DELAY` alone never sheds there, while the in-flight limit
  kept p99 at 47 ms instead of 6.2 s at 1.5 × capacity (bench scenario 12,
  4 isolates, pool 4).
- `bench/`: scenario `12-open-loop` measures load shedding where it
  applies: the capacity of scenario 2 is measured, then 1.5 times it
  (`--open-loop-factor`) arrives at a fixed rate, from clients that do not
  retry, with latency counted from each request's due time
  (`runOpenLoop`). Scenario 11's clients retry at once (a closed loop), so
  the number waiting never falls and shedding can only add the cost of its
  refusals.
- `daravel_livekit` (Blueprint #48): LiveKit's server SDK for Daravel.
  `LivekitToken` signs access tokens with LiveKit's claims and
  `VideoGrant`s, `RoomServiceClient` manages rooms and participants over
  Twirp with a 10-minute token per call carrying only its grant, and
  `LivekitWebhookReceiver` verifies webhooks (signature, expiry, issuer and
  the body's SHA-256), with no switch to skip it. `withLivekit()` reads
  `LIVEKIT_URL` / `LIVEKIT_HOST`, `LIVEKIT_API_KEY` and
  `LIVEKIT_API_SECRET` / `LIVEKIT_SECRET_KEY`. Tested against a LiveKit
  server, which accepts its join tokens, and against LiveKit's PHP SDK
  (`bench/interop/livekit.sh`).
- `dartisan doctor` gives tuning advice as `[note]` lines, a new
  `CheckStatus.notice` that never fails, not even with `--production`
  (deployments use it as a gate): one isolate on a machine with more cores,
  `LOG_LEVEL` below `warning` (a line per request at `info`), and a SQLite
  file shared by several isolates. The PostgreSQL pool check counts the pool
  the driver opens (`DB_POOL_SIZE` or `pool=` in `DB_URL`) and says
  "skipped" when the database is unreachable instead of assuming 100.
- `serve` with several isolates on a SQLite file logs one warning: SQLite
  calls are synchronous, so a worker waiting for another isolate's write
  lock blocks its event loop. `DatabaseConfig.sharesSqliteFile(isolates)`
  answers the same question.
- `/metrics` reports the coordinator's own counters,
  `coordinator_messages_total`, `coordinator_rejected_total` and
  `coordinator_in_flight`, with one isolate or under a supervisor, so a
  flood of coordinator messages shows (`rate(coordinator_messages_total[1m])`).
  `Coordinator.stats()` adds `messages`, `uptime_s` and
  `messages_per_second`. A test keeps every standard coordinator service
  synchronous.
- The README's release number is written by `tool/docs/generate.dart` and
  checked by `--check`, so it cannot fall behind the packages.
- Guide: [Operations](docs/guide/operations.md) (isolates, the database
  connection formula, load shedding, reverse-proxy connections, the
  metrics to watch, graceful shutdown), and the Database and Deployment
  guides now say plainly that SQLite is for development, tests and
  single-isolate deployments, PostgreSQL for production with several
  isolates.
- `docs/adr/`: ADR-003 (state scopes, with the rate-limit leases), ADR-004
  (supervisor and workers) and ADR-024 (Laravel's defaults for `Crypt` and
  hashing), reconstructed from the code for readers without the
  maintainer's design documents.

### Changed

- `http_requests_in_flight` and `http_requests_shed_total` carry a `worker`
  label (`daravel-worker-N`, or the isolate's name), one series per worker:
  workers share the port, which spreads connections rather than requests,
  and an uneven worker now shows. Queries that expect one series need
  `sum(...)`.

### Fixed

- With several broadcasting servers, a client joining a presence channel
  could hear `member_added` for a member its `subscription_succeeded`
  already listed, or before it: a frame relayed from another server
  arrived late. Frames now wait for `subscription_succeeded`, and each
  connection drops member events its members already reflect.

## 1.12.0

Three first-party packages share their data with a Laravel application:
`daravel_redis` (Redis and Valkey on one server, behind Sentinel or as a
Cluster: cache, tags, locks, rate limits, queues, broadcasting, checked
against Laravel 12), `daravel_permission` (roles and permissions on
spatie/laravel-permission's tables) and `daravel_teorion` (laravel-teorion's
query filters). The ORM loads specific columns of a relation without
losing the keys it matches on, a unique index refusing a row is a
`UniqueConstraintViolationException`, and `firstOrCreate` no longer fails
when two requests create the same row. Upgrade from any 1.x with
`dartisan upgrade`; the new packages are added with `dart pub add` (or
`dartisan redis:install`).

### Added

- `daravel_redis`, the eighth package (Blueprints #41 and #43): Redis and
  Valkey for the `cluster` scope, chosen in `.env` after `.withRedis()`.
  `CACHE_STORE=redis` (cache, Laravel-compatible locks, the JWT denylist),
  `CACHE_LIMITER=redis` (one Lua script per attempt),
  `QUEUE_CONNECTION=redis` (jobs that start as soon as they are pushed,
  through `BLPOP`, at least once) and `REVERB_SCALING_DRIVER=redis`
  (broadcasting servers over Pub/Sub). Its own RESP client pipelines
  commands on one connection per isolate, with command timeouts, bounded
  in-flight commands and TLS; `cache:clear` deletes only the cache's keys.
  It reaches Sentinel's master (`redis+sentinel://`, found again after a
  failover) and Redis Cluster (`redis+cluster://`: slot map, `MOVED` and
  `ASK`, keys of several slots split), offers `CACHE_STORE=tiered` (each
  isolate's memory in front of Redis, kept exact by `CLIENT TRACKING`), a
  stream queue engine with a consumer group (`QUEUE_REDIS_ENGINE=stream`),
  cached values in PHP's `serialize()` format so Laravel reads them
  (`REDIS_SERIALIZER=php`), sliding-window and GCRA rate limits, cache tags
  in Laravel 12's layout, `Redis.throttle` and `Redis.funnel` on Laravel's
  scripts and keys (so both frameworks count against one limit), sharded
  Pub/Sub that follows its slot, server-sent events that resume from a
  stream (`Redis.events('orders').since(request)`), and the `redis:ping`,
  `redis:stats`, `redis:keys-audit`, `redis:inspect` (also the MCP tool
  `redis_inspect`), `cache:prune-stale-tags` and read-only `redis:cli`
  commands. `bench/interop/redis.sh` checks locks, numbers, arrays, tags and
  throttles against Laravel 12. Tested on Redis 7 and Valkey 8, Sentinel
  failover and Cluster resharding included, in CI as well.
- `daravel_permission` (Blueprint #36): roles and permissions in the
  database on spatie/laravel-permission's five tables, so Laravel and
  Daravel share them (`bench/interop/permission.sh` checks it against
  Spatie 6). `HasRoles` on a model (`assignRole`, `syncRoles`, `hasRole`,
  `hasPermissionTo`, ...), `Role` and `Permission` with Spatie's
  exceptions, the `role`, `permission` and `role_or_permission` middleware
  with Spatie's 403 messages, a gate hook, guards, opt-in wildcards and
  super-admin role, the `permission:*` commands, and an in-memory cache
  invalidated across isolates and processes.
- `daravel_teorion` (Blueprint #33): a port of laravel-teorion 2.4 with its
  request format, so one client works against Laravel and Daravel.
  `QueryFilter<T>` declares filters (exact, like, multiLike, boolean,
  null, enum, in, date, dateRange, between, range, gt, lt, has,
  jsonContains, callback, scope, macro, with alias, default and required)
  and the allowed scopes, relations, counts, aggregates and sorts;
  `filterAndPaginate`, `findFiltered` and `filter` on any model query
  apply them, with legacy and isolated scopes, three sort formats,
  pagination, cursors, soft deletes, visibility, validation rules,
  OpenAPI parameters and the fingerprinted `QueryAudited`. Unlike the
  original it quotes `order_null_bottoms[]` (laravel-teorion writes it
  into SQL), takes `withs[]=relation:columns` only within
  `allowedWithColumns` (laravel-teorion passes any column), applies range
  filters
  from their own parameters and answers refusals with 400.
  `dartisan make:query-filter Post` writes one and registers it.
- `Blueprint.primary([...])`: primary keys over several columns, named as
  Laravel names them.
- `QueryException` and `UniqueConstraintViolationException` (Blueprint
  #45): a refused query throws them with its SQL, bindings, connection and
  the driver's error, a unique index or primary key refusal as the
  subclass (SQLite, PostgreSQL `23505`, MySQL/MariaDB `1062`, recognised by
  each driver through `QueryErrors`). Their message keeps the `?`
  placeholders, so binding values stay out of logs. `createOrFirst`, and
  `firstOrCreate` and `updateOrCreate` through it as in Laravel 12, return
  the existing row when a concurrent request created it first, in a
  savepoint inside a transaction.
- Eager loading specific columns (Blueprint #44): `with_('user:id,name')`,
  nested (`posts.comments:id,body`) and as a map key next to a constraint,
  as Laravel's colon syntax. The keys a relation matches on, the keys the
  next nested level reads and a root `select`'s foreign keys are added
  when left out (`Relation.matchColumns`, `parentColumns`); the pivot and
  intermediate columns of `BelongsToMany` and `HasManyThrough` stay
  selected and qualified.
- `Cache.tags([...])` (`TaggableCacheStore`, `TaggedCacheStore`): tagged
  entries and their flush, on the `memory` and `process` stores with
  Laravel's tag ids (`TagSetCacheStore`) and on daravel_redis's with
  Laravel's Redis layout; `file` and `database` refuse, as in Laravel.
- `dartisan redis:install [--docker]`: adds daravel_redis, `.withRedis()`,
  its commands, its `.env` keys and a Valkey (or Redis) compose service.
- MCP tools from packages: a command that is an `McpToolSource` adds its
  `McpTool`s to `mcp:serve` (write tools with `--allow-write` only).
- `Limit.slidingWindow()` and `Limit.gcra()` (`RateLimitAlgorithm`):
  rate limits without the fixed window's burst at a reset, counted by
  stores that support them (`AlgorithmRateLimitStore`, `RateCounterStore`:
  `CACHE_LIMITER=redis` with daravel_redis) and as a fixed window
  elsewhere. `throttle` passes a named limiter's algorithm on.
- `ApplicationBuilder.withCacheStore`, `withQueueDriver`,
  `withBroadcastScaling` and `withShutdown`, for driver packages; the
  `BroadcastRelay` contract; `REVERB_SCALING_DRIVER`.

### Fixed
- `firstOrCreate` and `updateOrCreate` called at once for the same row no
  longer fail with the database's unique error: the second returns the
  first's row.
- Projects from `dartisan new --path` or `--source=git` pin `dartisan_cli`
  too, so packages depending on it by name (daravel_redis,
  daravel_permission) resolve from the same source.

- `withConfig(MyConfig.fromEnv)` registered the section as a plain
  `ConfigSection`, so `Config.section<MyConfig>()`, as the configuration
  guide shows it, never found it.
- `withAuth`, `withPolicies` and `withMiddleware` kept only the last call;
  every call now applies, in order, so packages can add guards, gate hooks
  and middleware aliases next to the application's.
- With a queue connection other than `sync` and `memory`, failed jobs are
  stored in `failed_jobs`, as in Laravel, instead of in memory.

## 1.11.0

Broadcasting grows up: several servers share Echo's clients through the
database (`REVERB_SCALING_ENABLED`), cache and end-to-end encrypted
channels work as on Pusher, and one server holds 10 000 idle connections
in 189 MB with an event reaching all of them in 0.6 s. Database rate
limits take one statement per attempt and idle queue workers wake when a
job is pushed. Upgrade from any 1.x with `dartisan upgrade`; add
`CreateBroadcastingTables()` to `bootstrap/migrations.dart` before turning
scaling on.

### Added

- Cache channels: `cache-`, `private-cache-` and `presence-cache-` channels
  keep their last event for 30 minutes and send it to new subscribers (or
  `pusher:cache_miss`), as Pusher Channels does.
- End-to-end encrypted channels: with `REVERB_ENCRYPTION_MASTER_KEY_BASE64`,
  events on `private-encrypted-` channels are sealed with libsodium's
  `secretbox` under a per-channel key that `/broadcasting/auth` hands to
  admitted clients, so `Echo.encryptedPrivate` works; the same with
  `BROADCAST_CONNECTION=reverb` and `pusher`.
- `r.ws(path, handler, compress: false)` and
  `Response.webSocket(handler, compress: false)` turn permessage-deflate
  off.
- `bench/interop/connections.sh`: 10 000 idle Echo connections against the
  AOT build, with memory and fan-out time.
- Several broadcasting servers (`REVERB_SCALING_ENABLED`, Reverb's
  horizontal scaling) through the database instead of Redis:
  `CreateBroadcastingTables` stores relayed frames, channel members, server
  heartbeats and cache channels, so events, presence members (`here`
  included, which Reverb keeps per server), `member_added` / `_removed`,
  the channels API and cache channels span every server. PostgreSQL wakes
  the servers with `NOTIFY`; MySQL and MariaDB poll
  (`REVERB_SCALING_POLL`). The interop suite runs Echo against two servers.
- Idle queue workers wake when a job is pushed (`WakeableQueueDriver`):
  the database queue sends a PostgreSQL `NOTIFY` heard by workers on every
  machine, the memory queue wakes its isolate's workers, and `stop()` ends
  the wait (Review #42, PERF-02).
- `DatabaseManager.notifications(channel)` and `notify(channel, payload)` over
  PostgreSQL's `LISTEN` / `NOTIFY` (`NotifyingDriver`).

### Changed

- The Pusher endpoint runs without permessage-deflate, as Reverb's does:
  one event reaches 10 000 connections in 0.6 s instead of 7.9 s.
- A WebSocket connection no longer keeps the HTTP request (parser, headers,
  response) alive: about 18 KB per idle connection instead of 23 KB.
- `CACHE_LIMITER=database` counts an attempt with one upsert instead of
  five to seven queries (`WindowCounterStore`); blocked attempts are not
  counted, as before (Review #42, PERF-01).

## 1.10.1

Security fixes from Review #42; upgrade with `dartisan upgrade`. A JWT
revoked on one worker isolate is now refused on all of them, and
`queue:restart` and `queue:pause` reach `queue:work` processes. With
`QUEUE_CONNECTION=database`, unique jobs now keep their locks in the
`database` cache store, so that queue needs the cache tables
(`CreateCacheTable`) when it runs `ShouldBeUnique` jobs.

### Fixed

- `dartisan queue:restart`, `queue:pause` and `queue:continue` reached no
  `queue:work` process with the database queue: their signals lived in the
  memory of the command's own process. They now go to the `file` cache
  store (`QUEUE_SIGNAL_STORE=database` for workers on several machines)
  (Review #42).
- A revoked JWT stayed valid on the other worker isolates, and guards
  without a denylist could not revoke at all: `auth.jwt(...)` now uses a
  denylist in the default cache store (the `process` store when that is
  `memory`), shared by every isolate. A revoked token also stays refused
  through the verification leeway after `exp` (Review #42).
- Unique-job locks taken by the server could not be released by a separate
  `queue:work` process, so a unique job was skipped until its lock expired
  (a year without `uniqueFor`). With `QUEUE_CONNECTION=database` they now
  default to the `database` cache store (the `cache_locks` table of
  `CreateCacheTable`), and boot warns when `QUEUE_UNIQUE_LOCK_STORE` names
  a store of one process.

## 1.10.0

Broadcasting with Laravel Echo: Daravel speaks the Pusher protocol as
Laravel Reverb does, Laravel can broadcast through it and it through
Reverb. bcrypt runs in the system's C library on Linux, so a login costs
what it costs in Laravel. Upgrade from any 1.x with `dartisan upgrade`;
the `broadcast` notification channel now uses `private-App.Models.User.{id}`.

### Added

- Broadcasting with Laravel Echo (Blueprint #26): Daravel speaks the
  Pusher protocol (version 7) as Laravel Reverb does, on its HTTP port.
  `withBroadcasting(channels: ...)` with `REVERB_APP_ID`, `REVERB_APP_KEY`
  and `REVERB_APP_SECRET` serves `/app/{key}` (Echo, pusher-js),
  `/broadcasting/auth` (Laravel's channel signatures; the `channels`
  callbacks are `routes/channels.php`), and the HTTP API (`/apps/{id}/events`,
  `batch_events`, `channels`, `channel`, `users`). Public, private and
  presence channels, client events (`whisper`) and `toOthers` work, and
  connections, subscriptions and presence members are shared by every worker
  isolate through the coordinator.
- `ShouldBroadcast` events are broadcast when dispatched; `Broadcast.event`
  (with `toOthers()`, from Echo's `X-Socket-ID`) and `Broadcast.send`.
- `BROADCAST_CONNECTION`: `daravel` (this server), `reverb` (a Laravel
  Reverb or another Daravel), `pusher` (Pusher Channels), `log`, `null`.
  Laravel broadcasts through Daravel with `BROADCAST_CONNECTION=reverb`.
  Signed API requests older than ten minutes are refused.
- `bench/interop/run.sh`: `laravel-echo` and `pusher-js` against Daravel,
  Laravel 12 through Daravel, and Daravel through Laravel Reverb.

### Changed

- The `broadcast` notification channel sends through
  `BROADCAST_CONNECTION` on the notifiable's private channel,
  `private-App.Models.User.1`, as a Pusher event, so Echo's
  `.notification()` receives it. In 1.9.0 it published raw messages on
  `App.Models.User.1` for `Broadcast.pipe`.

- bcrypt is Daravel's own: on Linux it runs the system's C bcrypt
  (libxcrypt's `crypt_rn`, as PHP does), about 1.5 times as fast as before,
  so a login costs what it costs in Laravel; elsewhere (or with
  `DARAVEL_NATIVE_CRYPT=false`) a Dart implementation about 15% faster
  than `package:bcrypt`, which is no longer a dependency. Hashes are the
  same: `$2a$`, `$2b$` and `$2y$` are read, `$2y$` is written, and only the
  first 72 bytes of a password count, as in PHP (a longer password was
  refused before).
- `bench/laravel/compare.sh` cleans up after its containers and takes
  `SCENARIOS` (`SCENARIOS=6` measures only login).

## 1.9.0

Mail and notifications (with queued delivery, Laravel's markdown mail theme
and a broadcast channel), `Broadcast` across isolates, `DB_URL`,
`dartisan upgrade`, the complete Indonesian guide and a benchmark against
Laravel. Upgrade from any 1.x; `dartisan upgrade` does it from now on.

### Added

- Mail (Blueprint #13 §5.1): `Mailable` (Laravel 12's envelope, content and
  attachments), the `Mail` facade (`Mail.to(user).cc(...).send(...)`,
  `Mail.fake()` with `assertSent`, `assertNotSent`, `assertNothingSent`)
  and `MAIL_*` configuration read from Laravel's keys. A built-in SMTP
  transport handles STARTTLS, smtps and `AUTH PLAIN`/`LOGIN`, and `log` and
  `array` transports are included; `withMailTransport` adds your own.
  Messages are standard MIME (alternatives, quoted-printable, attachments,
  RFC 2047/2231). Header values with line breaks are refused, so user input
  cannot inject headers.
- Notifications (Blueprint #13 §5.2): `Notification` with `via`, `toMail`
  (`NotificationMail` or a `Mailable`) and `toDatabase`, `user.notify(...)`,
  `Notifications.send/route/of/markAsRead/unreadCount/fake`, and custom
  channels with `withNotificationChannel`. `CreateNotificationsTable()` is
  Laravel's table and rows are written as Laravel writes them, so both
  frameworks read each other's notifications.
- `make:mail` and `make:notification`.
- Queued mail and notifications: `Mail.to(...).queue(...)` and
  `.later(delay, ...)`, and `with ShouldQueue` on a mailable or a
  notification. The message, or a notification's database row, is
  prepared when it is queued and delivered by the framework's own jobs
  (`daravel:mail`, `daravel:notification`; nothing to register). Inside a
  transaction it is pushed on commit. Custom channels can implement
  `QueueableNotificationChannel`. `Mail.fake()` adds `assertQueued`,
  `assertNotQueued`, `assertNothingQueued` and `assertNothingOutgoing`.
  `daragic:export` leaves the framework's own jobs out of the DAM.
- `dartisan --version` (`-V`) prints the version: `Dartisan CLI <version>`
  outside a project, `Daravel Framework <version>` from a project's CLI.
- Translation check for the Indonesian guide (Blueprint #24): each page in
  `docs/guide/id/` records the hash of its English page, and
  `tool/docs/generate.dart --check` (a CI gate) fails when a translation is
  out of date or its headings and code blocks no longer match. Run
  `--stamp=id/<page>.md` after updating a translation. Pages without a
  translation are only listed. Every guide page now has an Indonesian
  translation, and the repository and package READMEs have a
  `README.id.md` with a language switcher, checked the same way.
- Documentation site: the EN / ID choice is remembered, and a visitor
  arriving from another site on a page in the other language is sent to
  the same page in theirs.
- `Broadcast` (`Broadcaster`): publish to a channel from any isolate and
  every worker isolate delivers to its own listeners, through the
  coordinator, without Redis. `Broadcast.pipe(socket, channels)` forwards
  channels to a WebSocket until it closes; `subscribe` gives a stream (for
  SSE). Only isolates with a listener on the channel receive a message.
- Markdown mail and the mail theme: `MailContent(markdown: ...)` renders
  in Laravel 12's default mail theme, with its styles inlined, and Laravel's
  `<x-mail::button>` and `<x-mail::panel>` components (or `mailButton`,
  `mailPanel`). `withMailTheme` changes colors, logo and footer.
  Notification mail is rendered from the markdown of Laravel's
  `notifications::email` template, with its subcopy.
- The `broadcast` notification channel: Laravel's
  `BroadcastNotificationCreated` event (`toBroadcast` or `toArray`, plus
  `id` and `type`) on the notifiable's channel (`App.Models.User.1`), with
  the same id as the database row.
- `dartisan upgrade [--check] [--to=<version>]`: sets every Daravel package
  in `pubspec.yaml` to the release (git and path packages are left alone),
  runs `dart pub upgrade` and activates the same global `dartisan`.
  `dartisan self-update` updates only the global CLI. The global
  `dartisan` runs both, so they work in projects whose CLI predates them.
- `bench/laravel/compare.sh`: Daravel against Laravel 12 (Octane on
  FrankenPHP, and classic) on the same cores, database and load generator,
  with the same endpoints. `bench.dart --external=name:port` measures any
  running server with the scenarios.

- `DB_URL`, as in Laravel 12: one URL sets the database
  (`postgres://user:pass@host:5432/app?sslmode=require`) and is merged into
  the connections the way Laravel's `ConfigurationUrlParser` merges it.
  The scheme picks the driver (`postgres` → `pgsql`, `mysql2` → `mysql`),
  parts the URL gives replace the `DB_*` values and the rest stay, and the
  query string adds options. A `.env` written for Laravel with `DB_URL` now
  configures Daravel the same way. `ConnectionConfig.withUrl` is the merge.

### Changed

- `mcp:install` in a DDEV project (`.ddev/config.yaml`) registers
  `ddev dartisan mcp:serve`, which runs in the web container where the
  packages are resolved. It adds `.ddev/commands/web/dartisan` when
  missing and replaces an entry still at the host default
  (`dart run bin/dartisan.dart mcp:serve`), which cannot work there.
- The release workflow skips packages whose version is already on pub.dev,
  so re-running it finishes a release that was partly published by hand.

### Fixed

- PostgreSQL: `double.infinity`, `-infinity` and `NaN` bindings are sent as
  typed `float8`. `package:postgres` sent them as the SQL text `'infinity'`,
  quotes included, which PostgreSQL rejected.

## 1.8.1

A fix for clients generated with `client:flutter --state`. Upgrade from
any 1.x.

### Fixed

- `client:flutter --state`: the generated `providers.dart`, `blocs.dart` and
  `cubits.dart` imported `runtime.dart` even when no route used a runtime
  type (no paginator, no upload, as in a new project's auth routes). The
  resulting `unused_import` warning failed `dart analyze --fatal-infos`.

## 1.8.0

Database driver packages (`daravel_sqlite`, `daravel_postgres`),
`db:install`, `db:transfer`, extra connections, and the Flutter client's
state adapters and watch mode. Upgrade from any 1.x. One behaviour changes:
transactions are per connection, as in Laravel (see Fixed).

### Added

- `daravel_sqlite` and `daravel_postgres` (Blueprint #31): driver packages
  with `.withSqlite()` / `.withPostgres()`, re-exporting the drivers that
  stay built into 1.x. Depending on them now means 2.0, where the core no
  longer depends on any database client, needs no change.
- `dartisan db:install <driver>`: adds the driver package, registers it in
  `bootstrap/app.dart` and documents its keys in `.env.example`.
- `dartisan db:transfer --from --to`: copies an application's data to
  another database (connection names or URLs). The target is migrated
  first, and the copy is one transaction, parents first. Values are adapted
  to the target, PostgreSQL foreign keys are deferred during the copy and
  its sequences continue after the copied ids.
- `withDatabaseConnection(name, (env) => ...)` adds connections with their
  own settings, and `ConnectionConfig.fromUrl` reads `pgsql://`,
  `mysql://`, `mariadb://` and `sqlite:` URLs. `SqliteDriver.fromConfig`,
  `PostgresDriver.fromConfig` and `DatabaseManager.forConnection` are new
  too.

- `client:flutter --state=riverpod,bloc,cubit`: state adapters on the pure
  Dart `riverpod`/`bloc` packages (used by `flutter_riverpod`/`flutter_bloc`).
  Riverpod gets a client provider and a `FutureProvider.autoDispose` family
  per `GET` route, with record arguments for several parameters. Bloc and
  Cubit get one class per route on a shared `RemoteState<T>` (idle,
  loading, data, error, with the 422 `validation`).
- `client:flutter --watch`: regenerates the client when routes, requests,
  resources or `.env` change, in a fresh process per run.

### Changed

- The starter and `dartisan new` projects declare their auth routes:
  `.validates(RegisterRequest/LoginRequest)` and `.returns(...)` on
  register, login, me and logout. The controllers read
  `request.validated()`, so the input is still validated once. The
  OpenAPI document and `client:flutter` now type these routes:
  `api.auth.login(email:, password:)` returns an `AuthToken` with a `User`.
- `client:flutter`: a schema's `title` names its model, so a schema reused
  inside another response is one class; `.returns(..., status: 204)` is
  `Future<void>`.

### Fixed

- Transactions are per connection, as in Laravel. A query on another
  connection inside `DB.transaction` (`DB.table(t, connection: 'other')`)
  ran inside the transaction of the default connection, on the wrong
  database. A `DB.transaction(..., connection: 'other')` inside one became a
  savepoint of it. Both now use their own connection and transaction.
- `client:flutter`: a route with an optional path parameter and declared
  input generated code that did not compile (the input was dropped). The
  optional parameter is now named, next to the input.

## 1.7.0

A typed Dart/Flutter client generated from the routes. Upgrade from any
1.x; WebSocket routes no longer appear in the OpenAPI document.

### Fixed

- The `daily` log channel could keep one file more than
  `LOG_DAILY_DAYS`: today's file is opened asynchronously, so pruning
  counted it only when it already existed. It now always keeps today plus
  the newest `days - 1` older files.

### Added

- `dartisan client:flutter`: generates a typed Dart/Flutter client package
  (plain Dart on `package:http`) from the routes. It produces methods per
  route name, models from `.returns()` schemas, Laravel's paginators,
  `ValidationException` for 422 responses, a bearer `TokenStore`,
  server-sent events and WebSocket URLs. Input classes check the server's
  own rules on the device, with the messages resolved by the server's
  translator, so a form shows exactly what a 422 would say. Rules that need
  the server (`unique`, closures, files, ...) are listed instead of guessed.
- `RouteEntry.isWebSocket`. WebSocket routes are left out of the OpenAPI
  document.

## 1.6.0

Real-time responses: server-sent events and WebSocket routes. Upgrade from
any 1.x; nothing existing changes behaviour except that unsized streamed
responses are now written unbuffered.

### Added

- Server-sent events: `Response.sse(stream)` and `SseEvent` (Laravel's
  `response()->eventStream()` and `StreamedEvent`, with the same frames and
  `</stream>` end event). Adds a heartbeat comment while idle, which also
  detects closed clients, and ends open streams on shutdown.
- WebSockets: `router.ws(path, (socket, request) {...})` upgrades after the
  route's middleware, runs the handler in the request's scope, answers plain
  requests with `426`, and closes open sockets with `1001` on shutdown
  (`ServerEngine.openWebSockets`).
- `DrainSignal` (bound in the container): completes when the application
  starts draining, for long-lived work that should end on shutdown.

### Changed

- A `Response.stream` without a content length is written unbuffered, so
  each chunk goes out as it is produced.

## 1.5.1

A fix for JSON numbers outside the double range. Upgrade from any 1.x.

### Fixed

- A JSON body with a number outside the double range (`{"n": 1e309}`,
  which decodes to Infinity) is now `400 Malformed JSON body: Number out of
  range`. Before, `numeric` accepted it; a response echoing it was a 500,
  and on SQLite a stored value made every later read of that row a 500.
  PostgreSQL and MySQL rejected the insert (a 500). Laravel behaves as
  Daravel did (`is_numeric(INF)` is true, `json_encode` fails); this is a
  deliberate, safer difference. Reported in the security audit
  (Blueprint #23).

## 1.5.0

The application model export for `daragic`, test suites over a real
socket, and a fix for a shared rate limit that could let one request too
many through; all backwards compatible.

### Added

- `TestTransport.socket` for `TestClient` (or `DARAVEL_TEST_TRANSPORT=socket`
  for a whole suite): requests go through a real `ServerEngine` on a
  loopback port and `HttpClient`, so `dart:io`'s behaviour is tested too.
  The application sees the same requests as in process; `actingAs` works
  through `ServerEngine.prepare`, a new per-request hook. CI runs the core,
  toolkit and starter suites both ways on Linux, macOS and Windows.
- `dartisan daragic:export [--out] [--only]`: the application's structure as
  a DAM (BLUEPRINT_DARAGIC §5, §7) in `dam.json` plus `daragic.lock`
  (hashes per section and entity): routes (Laravel-style URIs, actions,
  middleware, unanchored `where` patterns, validation as DSL and structured
  rules, responses), models with relations, migrations with batches,
  schema, schedule, jobs, feature flags, translations, middleware and
  `.env.example` keys without secrets. Deterministic and offline-safe (no
  database: the schema is marked unavailable). Method bodies are listed in
  `report.unsupported` until the Dialect IR extractor exists.
- `TouchableCacheStore.touch(key, ttl)` (Laravel's `Cache::touch`): change
  how long a key lives without rewriting its value; the memory, file and
  database stores implement it.

### Fixed

- A shared rate limit (`CACHE_LIMITER`, `CacheRateLimitStore`) could let one
  request too many through under concurrency (seen in CI on MariaDB: 11 of
  a limit of 10). When a request found the counter just created by another
  one and incremented it to 1, it reset the counter to 1 as Laravel's
  `RateLimiter::hit()` does, losing the other request's hit. It now only
  gives the counter a lifetime (`touch`), so every hit counts. Covered by a
  test that forces that interleaving.

## 1.4.1

A fix for response headers that piled up across requests on a running
server. Upgrade from any 1.x.

### Fixed

- Response headers piled up across requests on a real server
  (`x-content-type-options: nosniff, nosniff, ...`,
  `x-frame-options: SAMEORIGIN, DENY, DENY, ...`): `dart:io` shares the
  value lists of the server's default headers with every response, and
  writing a header appended to them. The server now starts without
  `dart:io`'s defaults (Daravel's middleware sets these headers; JSON
  responses no longer get `X-Frame-Options: SAMEORIGIN` or the obsolete
  `X-XSS-Protection`), and `Response.writeTo` replaces header values instead
  of appending. Covered by a socket test.

## 1.4.0

Laravel's everyday web layer: a live API reference, localization, HTTP
caching and compression, feature flags shared with Pennant, and hot SQLite
backups; all backwards compatible.

### Added

- Live API reference (Laravel Scramble, FastAPI's `/docs`): with
  `APP_ENV=local`, `GET /docs/api` serves an interactive Scalar page of
  every route and `GET /docs/api.json` its OpenAPI 3.1 document.
  `API_DOCS` turns it on or off, `API_DOCS_PATH` moves it, and the starter's
  welcome page links to it. `buildOpenApi` moved to `package:daravel`
  (`package:dartisan_cli` still exports it).
- Localization (Laravel's translator): `trans()` (Laravel's `__()`),
  `transChoice()`, the `Lang` facade, `App.locale`/`App.setLocale()` per
  request, job or command, `ApplicationBuilder.withTranslations` and
  `lang/<locale>.json` files, `APP_FALLBACK_LOCALE`, and
  `SetLocaleMiddleware` (`?lang=` and `Accept-Language`). Placeholders and
  plural selection match Laravel, with its plural rules for 280 locales
  (tested against Laravel 12's own output). Validation messages follow the
  current locale.
- `cache.headers` middleware (Laravel's `SetCacheHeaders`): `Cache-Control`,
  `ETag` and `Last-Modified` from `public;max_age=3600;etag`-style options,
  written as Laravel writes them, and `304 Not Modified` for
  `If-None-Match`/`If-Modified-Since`.
- `CompressResponseMiddleware`: gzip for clients that accept it (text,
  JSON, XML, SVG, JavaScript bodies of at least 1 KB; strong ETags become
  weak).

- Feature flags (Laravel Pennant): `Feature.define`, `active`, `value`,
  `forScope`, `activate`/`deactivate`, `forget`, `activateForEveryone`,
  `purge`, and the `feature:a,b` middleware (400 when inactive). Values
  live in Pennant's `features` table (`CreateFeaturesTable`, scopes
  serialized as `App\Models\User|1`), so a Laravel application on the same
  database shares them; `PENNANT_STORE=array` keeps them in memory (the
  default in testing). Tested on SQLite, PostgreSQL and MySQL/MariaDB.
- `dartisan db:backup [--output] [--keep=N]`: a hot backup of the SQLite
  database (`VACUUM INTO`, consistent while the server writes, checked with
  `PRAGMA integrity_check`, never overwriting) into `storage/backups`;
  `--keep` prunes older backups. On PostgreSQL and MySQL it points to
  `pg_dump` / `mysqldump`.

### Fixed

- A `HEAD` response is stripped after the global middleware, not before:
  it now carries the same headers a `GET` would (with compression, the
  compressed `Content-Length`), and error responses to `HEAD` lose their
  body too.

## 1.3.0

A model registry with `model:show`, Laravel Boost's tools in `mcp:serve`,
the scheduler's default zone, two new lints, and a fix for `UTC` in
`timezone()`; all backwards compatible.

### Added

- `SCHEDULE_TIMEZONE` (Laravel's `app.schedule_timezone`): the zone of
  scheduled tasks that do not name their own. Unlike Laravel there is no
  fallback to `APP_TIMEZONE` in 1.x, so upgrading never moves a schedule;
  `dartisan doctor` warns when `APP_TIMEZONE` is not UTC and
  `SCHEDULE_TIMEZONE` is empty. `schedule:list --timezone=<zone>` shows the
  next runs in that zone.
- Model registry: `bootstrap/models.dart` lists the application's models
  and `ApplicationBuilder.withModels` registers them (`ModelRegistry`,
  `describeModel`). `dartisan new` and the starter include it, and
  `make:model` adds new models to it when the file exists.
- `dartisan model:show <Model> [--json]` (Laravel 11): table, attributes
  with type, cast, fillable and hidden flags, and relations with their
  keys.
- `mcp:serve` tools (Laravel Boost's counterparts):
  - `models`: the registered models and their relations, or one model in
    detail.
  - `db_query`: one `SELECT`/`WITH`/`EXPLAIN` statement in a transaction
    that is always rolled back, read-only in the database on SQLite and
    PostgreSQL.
  - `read_logs` and `last_error`: the daily log files.
- `dartisan mcp:install [--guidelines=AGENTS.md] [--force]` (Laravel's
  `boost:install`) and `dartisan new --mcp`: register the server in
  `.mcp.json`, keeping other servers, and write the Daravel guidelines
  between markers that later runs refresh.
- `dartisan lint` checks `lib/app/models` against `bootstrap/models.dart`,
  only in projects that have the file (older projects are unaffected).
- Lint `invalid_timezone`: zone names passed to `.timezone('...')` must be
  IANA zones (suggests the right case, `asia/jakarta` → `Asia/Jakarta`).
- `docs_search` takes `locale: "id"` to search the Indonesian guide pages
  as well.
- `dartisan build --docker` writes a Dockerfile without the SQLite library
  when `DB_CONNECTION` is not `sqlite` (as `build --no-sqlite`).

### Fixed

- `ScheduledTask.timezone('UTC')` (and other alias names PHP accepts, such
  as `GMT` or `US/Eastern`) threw: the bundled zone data now includes them
  (about 0.2 MB more).

## 1.2.0

Laravel's everyday conveniences, scheduler time zones, smaller bundles and
project context for AI agents, all backwards compatible.

### Added

- `dartisan build --no-sqlite`: a bundle without the SQLite library for
  PostgreSQL and MySQL applications (about 1.7 MB smaller). It applies
  `package:sqlite3`'s `source: system` only for the build, in the workspace
  root's pubspec for a workspace member, and restores the file; it refuses
  when `DB_CONNECTION` is `sqlite` unless `--force`. A server that opens
  SQLite without the library says what is missing.
- Scheduler: `ScheduledTask.timezone()` takes an IANA zone name
  (`'Asia/Jakarta'`, `'America/New_York'`) as well as a fixed `Duration`.
  Daylight saving time follows Laravel (checked against cron-expression on
  PHP): a skipped time runs that much later, a repeated time runs twice.
  `schedule:list` shows each task's zone. Adds `package:timezone` (about
  0.3 MB of zone data in the binary).
- `dartisan mcp:serve`: a Model Context Protocol server on stdio for AI
  coding agents, bound to the project: `about`, `routes` (rules, request
  schema, response, action), `schema`, `conventions` and `docs_search` over
  the guide of the installed version. Read-only by default; `--allow-write`
  adds `run_command`, which refuses long-running commands and, in
  production, destructive ones.
- `dartisan doctor` warns when the pubspec loads SQLite from the OS
  (`source: system`) while the database is SQLite.

- Dependency injection without boilerplate: `ApplicationBuilder.withBindings`
  registers services without a provider class, calling the container
  (`c()`) resolves the type each argument needs, and `inject<T>()` /
  `maybeInject<T>()` (Laravel's `resolve()`) keep defaults mockable.
- Fluent helpers: `Str` methods chain on strings
  (`title.after(':').squish().slug()`, `isBlank` on `String?`); durations
  (`10.minutes`, `7.days.fromNow`) and Carbon-style dates (`isPast`,
  `startOfDay`, `diffForHumans()` in English and Indonesian, on `Clock`);
  Laravel's `Number` (`format`, `percentage`, `currency`, `fileSize`,
  `abbreviate`, `forHumans`, `ordinal`) with intl's output for `en` and
  `id`.
- Calendar math as Carbon: `addMonths`/`addYears` (overflowing) and their
  `NoOverflow` forms, `startOf`/`endOf` week (Monday), month and year,
  `daysInMonth`, `isWeekend`, `isSameDay`, `isBetween`.
- Laravel 11 date shortcuts on queries: `wherePast`, `whereFuture`,
  `whereNowOrPast`, `whereNowOrFuture`, `whereToday`, `whereBeforeToday`,
  `whereTodayOrBefore`, `whereAfterToday`, `whereTodayOrAfter` and their
  `orWhere` forms (on `Clock`); `whereYear`/`whereMonth`/`whereDay` on model
  queries.
- `DB.whenQueryingForLongerThan` (total query time per request, job or
  command, as Laravel), `DB.totalQueryDuration`, and `DB.withQueryCount`
  for N+1 assertions.
- `Context` (Laravel 11): per-request data added to log records and carried
  into the jobs it dispatches, with hidden entries that are carried but not
  logged.
- `package:daravel/html.dart`: a typed HTML builder for pages, escaped by
  default (`raw()` for trusted markup); a node returned from a handler is
  sent as HTML.

## 1.1.0

Polymorphic relations and safer concurrency, all backwards compatible. The
fixes matter most for applications running several isolates or machines:
concurrent nested transactions, cache counters and shared rate limits no
longer lose work.

### Added

- `request.queryInt`, `queryDouble`, `queryBool` and `queryString`: typed
  query parameters without `await` (dot notation, input transformers
  applied, converted like `integer()`/`boolean()`).
- `RuleBuilder`: rule objects chain (`Rules.required().email().max(255)`)
  and validate, report and document exactly like the matching string.
- `daravel_lints`: `invalid_validation_rule` reports unknown rule names and
  missing or malformed arguments in rule strings (`.rules`, `.validate`,
  `Validator`, `FormRequest.rules`).
- `CACHE_PROCESS_L1_TTL`: the `process` store can keep values in each
  worker isolate for a short time, saving coordinator round trips for hot
  keys (off by default; misses, counters and locks are never cached).
- `CACHE_LIMITER` (Laravel's `cache.limiter`): rate limits counted in a
  cache store through `CacheRateLimitStore`; with `database`, every machine
  sharing the database shares the limits.
- Polymorphic relations, stored as Laravel stores them: `MorphOne`,
  `MorphMany`, `MorphTo` (one query per stored type when eager loading,
  nested relations per type, `associate`/`dissociate`, `touches`),
  `MorphToMany` and `MorphedByMany` (pivot `attach`/`detach`/`sync` scoped
  to the type). `Relation.morphMap`, `enforceMorphMap` and `morphClassOf`
  (Laravel's `getMorphClass`; Sanctum's `tokenable_type` follows it).
  `whereHasMorph`, `whereDoesntHaveMorph` and their `orWhere*` forms;
  `whereHas` on a `MorphTo` checks every type the relation lists.
- Nested existence queries: `whereHas('posts.comments')`, `orWhereHas`,
  `has`, `whereDoesntHave`, `doesntHave`, `withWhereHas` at any depth, and
  the new `orWhereDoesntHave`.
- Schema: `morphs`, `nullableMorphs`, `uuidMorphs`, `nullableUuidMorphs`,
  `ulidMorphs` and `nullableUlidMorphs`, with Laravel's composite index.
- `HasOneThrough`.
- Relation aggregates: `withSum`, `withAvg`, `withMin`, `withMax` and
  `withExists` (a `bool`), named as in Laravel (`orders_sum_total`), and
  `'relation as name'` aliases for all of them and `withCount`.
- `QueryBuilder.selectSub` (a subquery in the select list).
- `Relation.existenceQuery` (the subquery for `whereHas` against an aliased
  parent table); custom relations keep working through `correlated`.

- `daravel_lints`: `unawaited_in_db_transaction` flags queries started
  inside `DB.transaction` without `await`, including `unawaited(...)` and
  `.ignore()`.

### Fixed

- Database cache store: `increment`/`decrement` from several connections
  at once lost updates (a read then a write; 40 concurrent increments
  counted 12 on PostgreSQL). It is now a compare-and-swap retried on
  conflict, atomic on SQLite, PostgreSQL and MySQL.
- Transactions: nested transactions started together inside one
  (`Future.wait([DB.transaction(...), DB.transaction(...)])`) shared a
  savepoint name and interleaved, so one failing could roll back the
  other's committed work (SQLite, PostgreSQL and MySQL). Sibling savepoints
  now run one after another, queries of the outer level wait for an open
  savepoint, and a query that runs after its transaction has finished (a
  missing `await`) throws a `StateError` instead of running outside it.
- `whereHas`, `whereDoesntHave` and `withCount` on a relation to the same
  model (`Category.children`, users following users) compared the inner
  table with itself. The inner table is now aliased, as Laravel's
  `laravel_reserved_N`.
- PostgreSQL: `withCount` with a constraint, and `whereNot` with bindings,
  sent their subquery with misnumbered placeholders (`$1` inside a raw
  fragment), so the statement failed. Both now compile in the same pass as
  the outer query.

- Verifying an argon2id hash with several lanes (`p=4`, as libargon2 and
  PHP can write them) could hang when many isolates were busy: the pure
  Dart implementation spawned one helper isolate per lane from inside the
  hashing isolate. Lanes are now computed in the hashing isolate.

## 1.0.0

The first stable release. The Dart API now follows SemVer, `1.x` is the
supported release line, and MySQL/MariaDB join SQLite and PostgreSQL.

### Added

- File uploads: `multipart/form-data` bodies stream to temporary files as
  `UploadedFile` (`request.file`, `hasFile`, `store`, `storeAs`, `hashName`,
  `UploadedFile.fake`), with Laravel 12's `file`, `image`, `mimes`,
  `mimetypes`, `extensions` rules and kilobyte sizes. Types are detected from
  the content, never the name; PHP files are refused. `TestClient` and
  `Request.fake` take `files:`, and OpenAPI documents such routes as
  `multipart/form-data`.
- MySQL and MariaDB (ADR-019): the new `daravel_mysql` package (`MySqlDriver`, on
  the pure Dart `mysql_dart` client) and `ApplicationBuilder.withDatabaseDriver`.
  New projects and the starter register it, so `DB_CONNECTION=mysql` or
  `mariadb` works as in Laravel. Results read as Laravel reads them
  (`TINYINT(1)` as 0/1, `DECIMAL`/`JSON` as strings, dates as `Y-m-d H:i:s`),
  deadlocks are retried, and `dartisan adopt` accepts MySQL applications.
  CI runs MySQL 8.4 and MariaDB 11 on every commit.
- Issue forms and a pull request template.
- `Http`: outgoing requests with Laravel's `Http::` API (`withToken`, `baseUrl`,
  `timeout`, `retry`, `asForm`, JSON helpers on the response, `throwIfFailed`)
  and `Http.fake()` with patterns, sequences, `assertSent` and
  `preventStrayRequests`.
- Maintenance mode: `dartisan down [--secret] [--with-secret] [--retry]
  [--refresh] [--status] [--except]` and `up`, with Laravel's
  `storage/framework/down` file; `PreventRequestsDuringMaintenance` runs on
  every application (health routes stay up, signed bypass cookie).
- `dartisan db:show`, `db:table <table> [--limit]` and
  `tinker "<expression>"`.
- Documentation site: a landing page (EN/ID) with Laravel ⇄ Daravel examples,
  versioned docs under `docs/<version>/` (`docs/versions.yaml`, built from each
  branch by the Docs workflow), a categorised sidebar
  (`docs/guide/navigation.yaml`), "on this page" links, `Ctrl+K` search,
  light/dark themes, copy buttons and Indonesian pages with an English
  fallback. Old page URLs redirect.
- Guide pages: Releases, Configuration, Architecture, ORM and dartisan.

### Fixed

- `mediumText` and `longText` columns were plain `TEXT`; on MySQL they are now
  `MEDIUMTEXT`/`LONGTEXT`, as Laravel creates them (cache values, job payloads
  and failed job exceptions over 64 KB).
- Unique columns get a named index (`{table}_{column}_unique`), as Laravel
  names them, instead of an inline `UNIQUE` constraint.
- The migrator and the `unique` / `exists` rules quoted identifiers with double
  quotes, which MySQL rejects; they now use the query builder.
- MySQL `getColumns` read `extra` in MariaDB's lower case only; MySQL 8 returns
  it in upper case. Columns also report their primary key.
- SQLite: worker isolates (or processes) opening the same new database file
  at once could fail with "database is locked": switching to WAL answers
  `SQLITE_BUSY` without waiting for the busy timeout. The switch is now
  skipped when the file is already in WAL and retried briefly otherwise, and
  the busy timeout is set first.

## 1.0.0-beta.3

### Added

- `dartisan env:encrypt` / `env:decrypt` (the `.env.encrypted` format of
  `php artisan env:encrypt`, default and `--readable`, verified against
  Laravel 12.70.1 in both directions) and in-memory decryption at boot with
  `DARAVEL_ENV_ENCRYPTION_KEY` or `LARAVEL_ENV_ENCRYPTION_KEY`;
  `EnvironmentEncrypter`; `dartisan env:obfuscate` (XOR-masked Dart class).
- `dartisan adopt <laravel-path> [--check]`: copies the shared settings from a
  Laravel `.env` and checks version, driver, key, hashing and shared tables.
- `serve --embed-queue --embed-scheduler` (`SERVER_EMBED_QUEUE`,
  `SERVER_EMBED_SCHEDULER`): queue worker and scheduler in their own isolates
  next to the HTTP server; `EmbeddedWorkers`.
- `apps/daravel_starter/Dockerfile` (built from the repository root).
- `.env` values in double quotes may span several lines, as in phpdotenv.
- Declared route metadata: `RouteEntry.validates(FormRequest)` and `.rules({...})`
  validate before the handler (403/422) and feed `request.validated()`;
  `.returns(schema, name:, shape:)` and `.action(...)` describe responses.
  `dartisan openapi:generate` now emits request bodies, query parameters,
  Laravel resource/paginator envelopes and `components.schemas`;
  `rulesToJsonSchema` converts validation rules to JSON Schema.
- Extension points for monitoring tools (Horizon- and Telescope-style):
  `Job.tags` stored in the payload, `QueueDriver.oldestWait(queue)`,
  `QueueManager.pause` / `resume` with `dartisan queue:pause` /
  `queue:continue` (`[connection:]queue`, like Laravel 11), `QueueWorker.pause`
  / `resume`, and `DB.listen` with `QueryExecuted` events.
- PostgreSQL over a Unix socket: a `DB_HOST` path (`/cloudsql/project:region:db`)
  connects to `<dir>/.s.PGSQL.<port>`, as in Laravel and libpq.
- Guides: [Migrating from Laravel](docs/guide/migrating-from-laravel.md)
  (Strangler Fig behind Caddy or nginx) and Cloud Run and VPS (systemd +
  Caddy) sections in [Deployment](docs/guide/deployment.md).
- `Request.integer`, `float`, `boolean` and `string` (Laravel 12 parity), and
  `Request.queryInput` / `parseQueryString`, which read `ids[]=1&ids[]=2` and
  `filter[status]=x` like PHP's `parse_str`.
- A PostgreSQL CI job runs the integration suite (`--tags integration`).

### Changed

- `.env` parsing follows phpdotenv 5 (Laravel): only `${NAME}` is expanded;
  a bare `$NAME` stays literal and unknown references are kept as written
  (before, `$NAME` was expanded and unknown names became empty). Values
  such as passwords containing `$` now read the same in both frameworks.
- `QueueDriver` gained `oldestWait`; custom drivers must implement it.
- Form bodies are parsed into nested maps and lists (`Map<String, Object?>`)
  rather than `Map<String, String>`.

### Fixed

- Request timeouts no longer create a timer per request (one sweeper per
  kernel for timeouts of 2 s and more): `GET /ping` went from about 64% to
  79% of plain `dart:io` throughput on Linux. Request ids use three random
  draws instead of twelve, and requests skip empty awaits for route bindings
  and undeclared validation.
- `Scheduler.stop()` takes effect immediately instead of after the current
  minute.
- SQLite: queries from outside an open transaction (another request on the
  same isolate) ran inside it and were rolled back with it. They now wait
  until it commits or rolls back. Row counts and insert ids come from the
  connection instead of extra `SELECT changes()` / `last_insert_rowid()`.
- `request.input<int>('page')` returned the fallback for `?page=5`: query
  and form strings are now converted to `int`, `double`, `num` and `bool`.
- Query strings and form bodies keep bracketed keys as lists and maps
  (`ids[]=1&ids[]=2`) instead of dropping values, so `ids.*` rules apply.
- The access log measures the time to the response, without `terminate()`
  and `request.defer()` work; terminable global middleware run in priority
  order.
- `dartisan doctor` compares the pool size against the server's
  `max_connections` instead of assuming 100.
- `queue:work` and `schedule:work` stop gracefully on `SIGTERM` (systemd,
  Docker, Cloud Run), not only on `SIGINT`.

## 1.0.0-beta.2

### Added

- `dartisan new` projects open on the Daravel welcome page (HTML for browsers,
  JSON for API clients) with their own `welcome_test.dart`; the page is shared
  with the starter and the logo ships as `daravelLogoDataUri` /
  `daravelFaviconDataUri` in `package:daravel`.
- `PORT` fallback: without `APP_PORT`, the server uses the platform's `PORT`
  (Cloud Run, Railway, Render, Fly.io) and binds `0.0.0.0`; the Dockerfile
  sets `PORT=8080`.

### Changed

- The global `dartisan` delegates everything inside a project to its
  `bin/dartisan.dart`, including `dartisan`, `dartisan --help` and
  `dartisan <command> --help`; only `new` stays global. Generated READMEs and
  the post-create message use `dartisan <command>`.

### Fixed

- Sharing the `jobs` table with Laravel: a Daravel worker that met a Laravel
  job failed it into `failed_jobs` (or crashed on Laravel's string `backoff`).
  Laravel jobs are now skipped untouched and logged once, and `backoff` in
  Laravel's comma-separated form is accepted.

## 1.0.0-beta.1 (first pub.dev release; Tier 1 complete)

### Added

- pub.dev readiness: package metadata (homepage, repository, issue tracker,
  documentation, topics, platforms), explicit `^1.0.0-beta.1` constraints
  between packages, per-package `README`, `CHANGELOG`, `LICENSE`,
  `example/main.dart` and `.pubignore`; CI runs `dart pub publish --dry-run`
  and `.github/workflows/publish.yml` publishes on `v*` tags with GitHub OIDC.
- `dartisan new --source=pub|git` (pub.dev by default, a plain pubspec without
  `dependency_overrides`).
- Support layer (BLUEPRINT_V2 §7.12): `Str` (case conversion, slug, slicing,
  predicates, secure random, UUID/ULID, English plural/singular), global
  helpers (`abortIf`, `abortUnless`, `retry`, `rescue`, `once`, `blank`,
  `filled`, `tap`, `value`, `dataGet`, `now`, `today`) and Laravel-style
  `Iterable` extensions (`pluck`, `keyBy`, `groupBy`, `chunk`, `unique`,
  `sumBy`, `avgBy`, `sortBy`, `sortByDesc`, `partition`); guide page
  `docs/guide/helpers.md` and `parity.yaml` entries.
- Conformance vectors from independent implementations: argon2id PHC strings
  (libargon2 via argon2-cffi, and Bun), `$2b$` bcrypt, an AES-256-GCM Laravel
  payload (BoringSSL); `201 Created` for resources of just-created models.
- `CONTRIBUTING.md`, trademark disclaimer and generated-code ownership in the
  README, fair-use rules in `docs/brand/README.md`, and a "Where Dart differs
  from PHP by design" table in the coexistence guide.

### Changed

- The repository moves to `github.com/daravel-dev/daravel` (URLs in docs,
  templates and metadata).

### Removed

- `CLAUDE.md` is no longer tracked (kept locally, like the blueprints).

### Changed (ADR-024: zero-config Laravel coexistence)

- `Crypt` defaults to AES-256-CBC (encrypt-then-HMAC-SHA256) and hashing to
  bcrypt with cost 12, Laravel's defaults; `APP_CIPHER=AES-256-GCM` and
  `HASH_DRIVER=argon2id` remain available. **Upgrade:** apps that relied on
  the old defaults should set them explicitly; existing argon2id hashes keep
  verifying and are rehashed to bcrypt at login.
- `HASH_VERIFY` now accepts hashes of the strong family (bcrypt, argon2id)
  across a driver switch, so `rehashPasswordIfRequired` can upgrade them;
  weaker foreign formats (pbkdf2) are still refused.

### Performance

- The rate limiter uses Laravel's fixed-window counter (hits + reset time,
  O(1) per key) instead of a sliding-window log that copied every timestamp
  on each request. Windows now start with the first hit, as in Laravel.
- The coordinator answers synchronous services inline (no Future per
  message) and the remote channel enforces timeouts with one sweep timer
  instead of a timer per call.
- With several isolates, generous limits (≥ 32) are served from adaptive
  local leases with unused hits released, and blocked keys are answered
  locally for up to 100 ms. On the benchmark (Windows, indicative) the
  throttled route went from 45% to 96% of the unthrottled throughput on one
  isolate and from 2.2k to 9.5k req/s on four.

### Added (Tier 1 / S14)

- **Conformance suite** (`packages/daravel/test/conformance`, tag
  `conformance`): error bodies (401/403/404/405/413/422/429/500), validation
  semantics and all default English messages (generated from Laravel 12's
  `lang/en/validation.php` by `tool/conformance/sync_laravel_messages.dart`),
  paginator, simple and cursor paginator JSON, resource wrapping, JSON dates,
  `apiResource` routes, Sanctum tokens, bcrypt, `Crypt` payloads (checked
  against an OpenSSL-built Laravel payload) and the schema of every table
  shared with Laravel.
- `package:daravel_test/conformance.dart`: `LaravelContract` fixtures and
  matchers (`isLaravelValidationError`, `isLaravelErrorBody`,
  `isLaravelLengthAwarePaginator`, `isLaravelPaginatedResource`) for
  application tests; new projects ship `test/conformance/`.
- **Security suite** (`packages/daravel/test/security`, tag `security`) for
  BLUEPRINT_V2 §9.3, and `SECURITY.md`.
- **`parity.yaml`** (ADR-016): the Laravel ⇄ Daravel symbol map, verified
  against the source by `test/parity_test.dart`.
- **Documentation site**: `docs/guide` (English, with Indonesian core pages),
  built by `tool/docs/generate.dart`, which also renders the parity table
  and inlines code samples from compiled tests; CI fails when the docs are
  stale; `.github/workflows/docs.yml` publishes to GitHub Pages when enabled.
- **Benchmark harness** (`bench/`, BLUEPRINT_V2 §10.2) with a plain
  `dart:io` reference and a nightly workflow gating > 10% regressions.
- `dartisan test [--conformance] [--security] [--coverage]`.
- Templates: `dart_test.yaml` and a CI workflow in both templates;
  `test/conformance` and `docker-compose.yml` (PostgreSQL 16) in `api`;
  `register` is throttled and runs in a transaction.
- `APP_CIPHER` (`AES-256-GCM` default, `AES-256-CBC` for Laravel's default),
  `SANCTUM_TOKEN_PREFIX`, `ModelDefinition.morphClass`, `Request.url`,
  `paginate()` page/path resolution from the current request,
  `withQueryString()` / `appends()`, `crc32b()`, `daravelVersion`.

### Changed (formats now identical to Laravel)

- Pagination: absolute URLs from the request, Laravel's `UrlWindow`, a `page`
  key in `links`, `current_page_url` for simple pagination, RFC 3986 query
  encoding, cursors encoded like `Cursor::encode()`
  (`_pointsToNextItems`, unpadded, PHP JSON escaping). **Cursors issued by
  earlier versions are no longer accepted.**
- Resource `meta` is derived from the paginator array like
  `PaginatedResourceResponse`.
- JSON dates have microseconds (`2026-01-02T03:04:05.000000Z`).
- `abort(code)` without a message renders `{"message": ""}`; 413 says
  `The POST data is too large.`; a 404 for the root route is labelled `/`.
- `ModelNotFoundException(model, [ids])`: message
  `No query results for model [App\Models\User] 1`.
- `personal_access_tokens.tokenable_type` defaults to the model's Laravel
  class (`App\Models\User` instead of `User`). **Upgrade:** run
  `UPDATE personal_access_tokens SET tokenable_type = 'App\Models\User'
  WHERE tokenable_type = 'User'`, or pass `morphClass: 'User'` to the
  `ModelDefinition`.
- New tokens follow Sanctum 4 (`{id}|{40 chars}{crc32b}`); existing tokens
  keep working.
- `cache.value` is `mediumText` and both `expiration` columns are indexed
  (new installs); the `migrations` table is created through the schema
  grammar on every driver.

### Security

- HTTP header names must be tokens and values may not contain CR, LF or NUL
  (response splitting).
- Failed logins for unknown accounts hash a dummy password, so response time
  does not reveal which accounts exist.
- The `url` rule rejects values over 8 192 characters, bounding validation
  time.

### Known gaps

MySQL driver, polymorphic relations, Blade, sessions/CSRF, multipart uploads,
mail, Redis and S3 are planned for Tier 2. Benchmark scenarios 7 (multipart)
and 8 (SSE) wait for those features.

## 0.0.1-dev (Tier 0, Tier 1 / S1–S13)

Walking skeleton and the Tier 1 core: container and zones, configuration,
HTTP kernel, routing, validation, query builder and grammars, the ORM,
schema and migrations, hashing, encryption and auth, multi-isolate serving,
cache and rate limiting, events, queues and scheduling, API resources,
storage, logging and metrics, the `dartisan` CLI with `new` and hot reload,
the testing toolkit, lints and architecture tests.
