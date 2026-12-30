# PDF

Daravel does not make PDFs itself. It serves and stores the bytes that a
PDF library, a browser or a service makes. This page shows three ways to
make them, from a controller or a queued job, and how to keep a document
that must be signed, archived or attached.

| Way | Input | Fidelity | Install | CPU |
| --- | --- | --- | --- | --- |
| [`package:pdf`](#a-pdf-in-dart-packagepdf) | Dart layout code | exact, no CSS | a Dart package | this server, on a worker isolate |
| [Headless Chrome](#a-view-printed-by-headless-chrome) | an HTML view | a browser's | a browser on the server | this server, another process |
| [Gotenberg](#a-view-printed-by-gotenberg) | an HTML view | a browser's | a container | another machine or container |

Laravel applications use `barryvdh/laravel-dompdf` (dompdf, CSS 2.1 in
PHP) or `spatie/laravel-pdf` (Chromium through Browsershot, Gotenberg and
others). The second and third ways here are those of `spatie/laravel-pdf`.

## Serving, storing and sending a PDF

Whichever way made the bytes, `Response.pdf` serves them as
`application/pdf`, shown by the browser:

```dart
router.get('/sessions/{id}/minutes.pdf', (request) async {
  final session = await ExamSession.findOrFail(request.param<int>('id'));
  final pdf = await minutesPdf(session);
  return Response.pdf(pdf, filename: 'minutes-${session.id}.pdf');
});
```

`inline: false` downloads it instead. `filename` becomes the
`Content-Disposition` of `contentDisposition`, so a non-ASCII name is
carried, and an empty name, a name with a path or a control character
(a line break) throws an `ArgumentError`. Without
`filename`, an inline PDF has no disposition and a download a bare
`attachment`. A `content-disposition` in `headers` wins.

To keep the file with its record, or attach it to a mail:

```dart
await Storage.put('minutes/${session.id}.pdf', pdf);

final class MinutesMail extends Mailable {
  MinutesMail(this.session, this.pdf);

  final ExamSession session;
  final List<int> pdf;

  // envelope() and content() as for any mailable.

  @override
  List<MailAttachment> attachments() => [
    MailAttachment.bytes(pdf, 'minutes-${session.id}.pdf',
        contentType: 'application/pdf'),
  ];
}
```

A nightly batch, or result cards for a whole class, belong in a queued job
([Queues](background.md#queues)): the job makes each PDF and stores it,
and the request that asked for them answers at once. A job that stores
the file and mails its path keeps the queue payload small, rather than
carrying the bytes.

## A PDF in Dart: `package:pdf`

[`package:pdf`](https://pub.dev/packages/pdf) (Apache-2.0) builds a PDF
from layout widgets in Dart: text, tables, images and TrueType fonts. It
reads no HTML or CSS, so the document is written in Dart, apart from the
view a browser shows. Add it to your application (`dart pub add pdf`);
Daravel does not depend on it.

Building a long document is CPU work that would hold the isolate and
every request on it, so run it on a worker isolate with
`Concurrency.runBytes` ([Concurrency](background.md#concurrency)). The
task gets plain data (strings, numbers, lists and maps), not models or
connections, since it runs on another isolate:

```dart
import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

Future<Uint8List> resultCard(Map<String, Object?> card) async {
  final doc = pw.Document(title: 'Result card');
  doc.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      build: (context) => [
        pw.Header(level: 0, text: '${card['name']}'),
        pw.TableHelper.fromTextArray(
          headers: ['Subject', 'Score'],
          data: [
            for (final row in card['scores']! as List)
              [(row as Map)['subject'], '${row['score']}'],
          ],
        ),
      ],
    ),
  );
  return doc.save();
}

// A function of its own: a closure made in the controller may take the
// request along, which cannot be sent to another isolate.
Future<List<Uint8List>> printResultCard(Map<String, Object?> card) =>
    Concurrency.runBytes([() => resultCard(card)]);

// In the controller or the job:
final data = {'name': student.name, 'scores': await scoresOf(student)};
final [pdf] = await printResultCard(data);
return Response.pdf(pdf, filename: 'result-${student.id}.pdf');
```

The standard PDF fonts cover Latin-1 only. For other characters, load a
TrueType font (`pw.Font.ttf(...)`) and give it in the text style.

## A view printed by headless Chrome

Chrome prints an HTML page to PDF as its print dialog does, CSS included
(flexbox, grid, web fonts). Render the view with Daravel's
[typed HTML](responses.md#html), write it to a temporary file, and
let Chrome print it. Set the paper and margins with CSS `@page`. Read
[Security](#security) below before a page carries what a user wrote.

```dart
import 'dart:io' hide Process; // package:daravel/process.dart has its own
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/html.dart';
import 'package:daravel/process.dart';
import 'package:pool/pool.dart';

HtmlDocument minutesView(ExamSession session) => document(
  title: 'Minutes',
  head: [style('@page { size: A4; margin: 2cm 1.5cm; } '
      'body { font-family: sans-serif; }')],
  [
    h1(['Minutes of ${session.name}']),
    table([
      tbody([
        for (final row in session.attendance)
          tr([td([row.student]), td([row.status])]),
      ]),
    ]),
  ],
);

Future<Uint8List> printWithChrome(HtmlDocument view) async {
  final dir = await Directory.systemTemp.createTemp('pdf');
  try {
    final html = File('${dir.path}/page.html');
    await html.writeAsString(view.render());
    final pdf = '${dir.path}/page.pdf';
    final result = await Process.run([
      // An empty environment: the application's secrets stay out of it.
      'env', '-i', 'PATH=/usr/bin:/bin', 'HOME=${dir.path}',
      'XDG_CACHE_HOME=${env('CHROME_CACHE_DIR', '/var/cache/app-chrome')}',
      env('CHROME_BIN', '/usr/bin/chromium')!,
      '--headless',
      '--disable-gpu',
      '--disable-extensions',
      // A profile of its own: runs at once neither share nor lock one.
      '--user-data-dir=${dir.path}/profile',
      '--no-pdf-header-footer',
      '--print-to-pdf=$pdf',
      html.uri.toString(),
    ], timeout: const Duration(seconds: 30));
    if (!result.successful) {
      throw StateError('Chrome could not print: ${result.errorOutput}');
    }
    return await File(pdf).readAsBytes();
  } finally {
    await dir.delete(recursive: true);
  }
}

/// At most two browsers at once in this isolate, whoever asks.
final chromePool = Pool(2);

Future<Uint8List> minutesPdf(ExamSession session) =>
    chromePool.withResource(() => printWithChrome(minutesView(session)));
```

- **Install.** A browser on the server: Chromium from the system's
  packages, Google Chrome, or `chrome-headless-shell` (Chrome's old
  headless mode as a binary of its own since Chrome 132), with the fonts
  your documents use: hundreds of megabytes, measure yours. In a
  container image, add it and the fonts to the image.
- **`CHROME_BIN` is an absolute path.** `env -i` leaves a `PATH` of
  `/usr/bin:/bin` only, and browsers live elsewhere too: Google Chrome's
  package installs `/opt/google/chrome/chrome`, others are in
  `/usr/local/bin`. Snap's Chromium (`/snap/bin`) is not supported this
  way: it cannot use a `HOME` under `/tmp`. `env -i` is Linux and macOS
  only.
- **Font cache.** Fontconfig keeps its cache under `XDG_CACHE_HOME`, by
  default in `HOME`, which is new for each call: it would rebuild the
  cache every time. `CHROME_CACHE_DIR` names a directory that lasts,
  writable by the user that runs the browser.
- **CPU and memory.** Each call starts a browser, which takes time and
  memory of its own while it runs; measure a typical document on your
  server before sizing the pool. It runs in another
  process, so the isolate only waits; but many at once can exhaust the
  server. Make them in a queued job, where the number of workers caps
  them, or share one pool, as `chromePool` above
  ([`package:pool`](https://pub.dev/packages/pool), BSD-3-Clause, from
  the Dart team; `dart pub add pool`): a `Pool` made per call caps
  nothing. With
  `serve --isolates=N`, each isolate has its own pool.
- **Timeouts.** `Process.run`'s `timeout` kills the browser's main
  process; the renderer and other processes it started may outlive it.
  Run the browser where a limit holds them all: a container with memory
  and CPU limits, or a cgroup (`systemd-run --scope`), so a page that
  hangs or grows cannot take the server with it.
- **Tests.** `Process.fake` answers the call without a browser
  ([Helpers](helpers.md)).

### Security

A browser printing a page does what the page says. When any part of it
comes from a user (a name, a note, an uploaded description), treat the
page as untrusted:

- **Local files.** The page is a `file://` page, and markup on it can
  load other local files: an `iframe`, `img`, `link` or `object` pointing
  at `file:///etc/passwd` or the application's `.env` prints them into
  the PDF.
- **Requests from the server.** Markup that names a URL makes the server
  fetch it: a cloud's metadata service (`http://169.254.169.254/`), an
  admin panel or a database on the internal network, and the answer can
  end up in the PDF (server-side request forgery).
- **Escape every user value.** Put user text only in the children and
  attributes of the typed HTML helpers, which escape it. Never pass it
  to `raw()`, never into `style()` or `script(content: ...)`, and never
  as a URL attribute (`src`, `href`, `data`) unless checked against the
  schemes and hosts you allow.
- **Isolate the browser.** Escaping is one layer; the second is a
  browser that has nothing to reach. Run it without network access (a
  container with `--network none`, or a network namespace), where the
  only files are its temporary directory and its fonts. Web fonts and
  images must then be local files (installed fonts, or files beside the
  page), since nothing can be fetched. Run it as a user
  that is not root, with Chrome's sandbox on (never `--no-sandbox`), with
  `--disable-extensions` and a `--user-data-dir` in the temporary
  directory, as above. Start it with an empty environment, as `env -i`
  does above: a child process inherits the application's, secrets
  included.

## A view printed by Gotenberg

[Gotenberg](https://gotenberg.dev) (MIT) is Chromium (and LibreOffice for
office files) behind an HTTP API, in a container:

```bash
docker run --rm -p "127.0.0.1:3000:3000" gotenberg/gotenberg:9
```

Send the view as a file named `index.html` in the `files` part of a
`multipart/form-data` POST to `/forms/chromium/convert/html`; the answer
is the PDF:

```dart
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/html.dart';

Future<Uint8List> printWithGotenberg(HtmlDocument view) async {
  final response = await Http.timeout(const Duration(seconds: 60))
      .attach('files', view.render(),
          filename: 'index.html', contentType: 'text/html')
      .post(
        '${env('GOTENBERG_URL', 'http://127.0.0.1:3000')}'
        '/forms/chromium/convert/html',
        form: {
          'paperWidth': '210mm',
          'paperHeight': '297mm',
          'marginTop': '2cm',
          'marginBottom': '2cm',
        },
      );
  if (!response.successful) {
    throw StateError('Gotenberg answered ${response.status}');
  }
  return response.bodyBytes;
}
```

Nothing is installed beside the application, and the CPU is spent in the
container, which can run on another machine. CSS files and images go in
the same request as more `files` parts. `Http.fake` answers it in tests
([HTTP client](http-client.md)).

The [Security](#security) of the Chrome recipe holds here too, since
Gotenberg's Chromium prints the page. Keeping Gotenberg on a private
address protects Gotenberg, not what its Chromium fetches. For a page
that carries what a user wrote:

- set `CHROMIUM_DENY_PRIVATE_IPS=true`, so its Chromium refuses
  loopback, private and link-local addresses (`169.254.169.254`), or an
  allow list (`--chromium-allow-list`) of what pages may load;
- keep `file:` out: a deny list you set (`--chromium-deny-list`)
  replaces the default `^file:(?!//\/tmp/).*`, which keeps pages from
  reading files outside its working directory, so keep that rule in it;
- run the container on a network that has no route to internal hosts.

See Gotenberg's documentation on outbound requests for the details of
your version.

## Hashes and byte-stable documents

None of the three ways makes the same bytes twice from the same input:
`package:pdf` writes the time it made the document (`/CreationDate`), and
Chrome (so Gotenberg too) writes the times it printed. A hash of a PDF
made again later will not match one recorded earlier.

For a document whose hash is recorded, such as signed minutes:

- **Store the file once and hash the stored bytes.** The hash then
  belongs to that file, which is what is signed, archived and sent.
  Serve and attach the stored file, never a copy made again.
- **Record what it was made from as well:** a hash of the data (a
  canonical JSON of the record) and the template's version. A document
  made again can then be checked against its source, even though its
  bytes differ.

## Choosing

Start with Gotenberg or Chrome when the document already exists as a view
or needs CSS layout. Use `package:pdf` when it is made only as a PDF
(cards, labels, tickets), or when nothing beside the Dart process can be
installed. A pure-Dart HTML-to-PDF renderer does not exist: it would need
a browser's layout engine.
