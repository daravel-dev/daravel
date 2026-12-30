# Log viewer

`daravel_log_viewer` serves a page, from your application, that reads its
log files: the newest entries first, filtered by level or text, a stack
trace a click away, and new entries as they are written. It reads a file
from its end, so the last entries of a 500 MB file come back in under a
millisecond, in the same memory as those of a small one.

```bash
dartisan pub:add log-viewer
```

`pub:add` adds the dependency, the `.withLogViewer()` call below (define
its gate, [below](#who-can-see-it), before the page leaves local) and the `LOG_VIEWER_*`
settings to `.env.example`. With `dart pub add daravel_log_viewer` you
register it yourself:

```dart
// bootstrap/app.dart
import 'package:daravel_log_viewer/daravel_log_viewer.dart';

Application createApp() =>
    Application.configure(basePath: basePath)
        .withLogViewer()
        // ...
        .create();
```

The page is at `/log-viewer` (`LOG_VIEWER_PATH`, or `withLogViewer(path:
'/admin/logs')`). It reads the folder the daily log channel writes to
(`LOG_PATH`, `storage/logs`), so log to a file:

```dotenv
LOG_STACK=console,daily
```

## Who can see it

Logs say a lot about an application. The viewer is open in
`APP_ENV=local` only; anywhere else (`testing` and staging too) every route,
downloads, deletes and the live tail included, answers 403 unless the
`viewLogViewer` gate allows the signed-in user (of the default guard: with
sessions, set `AUTH_GUARD=web`):

```dart
// bootstrap/policies.dart
gate.define('viewLogViewer', (user, _) => user is User && user.isAdmin);
```

Without sessions, `LogViewer.auth` decides per request (opcodesio/log-viewer
has the same `LogViewer::auth`); call it inside `createApp`, so that every
worker isolate has it. Unlike opcodesio/log-viewer, an environment other
than local with neither is closed, not open. Middleware never opens it:
`withLogViewer(middleware: [...])` only runs before that decision, and
defaults to the `web` group when the application has sessions.

`LOG_VIEWER_ENABLED=false` turns it off (404) everywhere.

## What it shows

- **Files.** Every `.log` file of the folder, newest first, with its size;
  `daravel-YYYY-MM-DD.log` files from Daravel and `laravel.log` from a
  Laravel application sharing the server alike.
- **Entries.** Time, level, message; a click shows the context (as JSON),
  the error and the stack trace, where the application's frames stand out
  from the framework's and the SDK's.
- **Levels and search.** Level chips (`emergency` to `debug`) and a search
  over the whole entry: a request id, a user id, an exception's class. It
  looks at the entry as it is shown, with its secrets hidden.
- **Live.** New entries appear as they are written, over server-sent
  events, filtered the same way.
- **Older entries.** Pages go back through the file without reading it
  from the start.

Daravel writes one JSON object per line (`time`, `level`, `channel`,
`message`, `context`, `error`, `trace`); Laravel writes Monolog lines
(`[2026-10-28 08:00:00] production.ERROR: ...`) followed by the stack
trace. Both are read. Lines in neither format are shown as they are: with
the entry above them, or, from 1 MB on, as entries of their own. A line
longer than 4 MB is cut there.

## Secrets

The logger already replaces the values of `LOG_REDACT` keys when it writes
an entry. The viewer also hides, before an entry leaves the server, the
values of `LOG_VIEWER_MASK_KEYS` keys (`password`, `secret`, `token`,
`authorization`, `cookie`, `api_key`, `app_key`, `credit_card` by default,
matched as parts of a key, ignoring case, `-` and `_` as `LOG_REDACT` does:
`api_key` covers `X-Api-Key` and `apiKey`): in the context at any depth, and
in text such as `password=...`, `"token": "..."`, `Authorization: Bearer ...`
or `Cookie: a=1; b=2`. The password in a URL (`pgsql://app:...@db/shop`) is
hidden too.

In a text, a value in quotes or brackets is hidden to its end, one without
them up to the first space, comma or `;`: the rest of a password with a space
in `password: two words` stays. Put values into the context, not the message.
Download gives the file as it was written; `LOG_VIEWER_ALLOW_DOWNLOAD=false`
turns it off.

The page loads nothing from other hosts: its script and styles are inline,
allowed by a fresh nonce in a `Content-Security-Policy` that permits
nothing else, and log text is only ever inserted as text, never as HTML.
An htmx request for the page (`HX-Request: true`, which an `hx-boost`ed
link sends) gets `204` with `HX-Redirect` to the same URL, so htmx loads it
as a whole page: swapped into another page, it would lose its style, which
is in its head (htmx 1.x and 2.x keep only the body), and under that page's
policy its script would not run.
A file name must be a `.log` file directly in the folder: paths, `..`,
hidden files and links out of the folder answer 404.

## Settings

| Variable | Default | |
| :-- | :-- | :-- |
| `LOG_VIEWER_ENABLED` | `true` | `false` answers 404 |
| `LOG_VIEWER_PATH` | `/log-viewer` | the page's URL |
| `LOG_VIEWER_DIRECTORY` | `LOG_PATH` | the folder of the log files |
| `LOG_VIEWER_PER_PAGE` | `50` | entries per page, at most 500 |
| `LOG_VIEWER_ALLOW_DOWNLOAD` | `true` | the Download button |
| `LOG_VIEWER_ALLOW_DELETE` | `false` | the Delete button (`DELETE` request) |
| `LOG_VIEWER_MASK_KEYS` | see above | keys whose values are hidden |
| `LOG_VIEWER_MAX_SCAN_MB` | `64` | how much of a file one filtered page reads before it offers to read on |

## The API

The page uses endpoints under its path, which tools can use too (behind the
same gate):

| | |
| :-- | :-- |
| `GET /log-viewer/api/files` | the files, newest first |
| `GET /log-viewer/api/entries?file=&levels=error,warning&search=&before=` | a page of entries, newest first, and `next`, the `before` of the older page |
| `GET /log-viewer/api/tail?file=&levels=&search=` | server-sent `entry` events |
| `GET /log-viewer/api/download?file=` | the file |
| `DELETE /log-viewer/api/files?file=` | deletes the file (when allowed) |

## Large files

`bench/bin/log_viewer_bench.dart` (an AOT build, Windows 11, Dart 3.13.4):

| File | Newest 50 entries | A search that matches nothing (64 MB read) | Peak memory |
| --: | --: | --: | --: |
| 100 MB | 0.8 ms | 1.2 s | 17 MB |
| 500 MB | 0.6 ms | 0.9 s | 17 MB |

The memory is the process's whole peak, the runtime included. Reading a
page holds a 64 KB block, one entry at a time and the entries of the page,
which is full at 16 MB of text even with fewer than `per_page` entries.
