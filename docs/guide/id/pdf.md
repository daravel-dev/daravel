<!-- source: pdf.md sha256:ad618b1ce058 -->
# PDF

Daravel tidak membuat PDF sendiri. Daravel menyajikan dan menyimpan byte
yang dibuat library PDF, browser, atau layanan. Halaman ini menunjukkan
tiga cara membuatnya, dari controller atau job antrean, dan cara menyimpan
dokumen yang harus ditandatangani, diarsipkan, atau dilampirkan.

| Cara | Masukan | Ketepatan | Instalasi | CPU |
| --- | --- | --- | --- | --- |
| [`package:pdf`](#pdf-dari-dart-packagepdf) | kode tata letak Dart | persis, tanpa CSS | sebuah paket Dart | server ini, di isolate worker |
| [Chrome headless](#view-dicetak-chrome-headless) | view HTML | setara browser | browser di server | server ini, proses lain |
| [Gotenberg](#view-dicetak-gotenberg) | view HTML | setara browser | sebuah container | mesin atau container lain |

Aplikasi Laravel memakai `barryvdh/laravel-dompdf` (dompdf, CSS 2.1 di
PHP) atau `spatie/laravel-pdf` (Chromium lewat Browsershot, Gotenberg,
dan lainnya). Cara kedua dan ketiga di sini adalah cara
`spatie/laravel-pdf`.

## Menyajikan, menyimpan, dan mengirim PDF

Apa pun cara pembuatannya, `Response.pdf` menyajikan byte-nya sebagai
`application/pdf`, yang ditampilkan browser:

```dart
router.get('/sessions/{id}/minutes.pdf', (request) async {
  final session = await ExamSession.findOrFail(request.param<int>('id'));
  final pdf = await minutesPdf(session);
  return Response.pdf(pdf, filename: 'minutes-${session.id}.pdf');
});
```

`inline: false` mengunduhnya. `filename` menjadi `Content-Disposition`
dari `contentDisposition`, sehingga nama non-ASCII ikut terbawa dan nama
yang berisi path melempar `ArgumentError`. Tanpa `filename`, PDF inline
tidak punya disposition, dan unduhan mendapat `attachment` saja.
`content-disposition` di `headers` menang.

Untuk menyimpan file bersama record-nya, atau melampirkannya ke email:

```dart
await Storage.put('minutes/${session.id}.pdf', pdf);

final class MinutesMail extends Mailable {
  MinutesMail(this.session, this.pdf);

  final ExamSession session;
  final List<int> pdf;

  // envelope() dan content() seperti mailable lain.

  @override
  List<MailAttachment> attachments() => [
    MailAttachment.bytes(pdf, 'minutes-${session.id}.pdf',
        contentType: 'application/pdf'),
  ];
}
```

Batch malam hari, atau kartu hasil untuk satu kelas, tempatnya di job
antrean ([Antrean](background.md#queue)): job membuat setiap PDF lalu
menyimpannya, dan request yang memintanya langsung menjawab. Job yang
menyimpan file lalu mengirim path-nya lewat email menjaga payload antrean
tetap kecil, alih-alih membawa byte-nya.

## PDF dari Dart: `package:pdf`

[`package:pdf`](https://pub.dev/packages/pdf) (Apache-2.0) menyusun PDF
dari widget tata letak di Dart: teks, tabel, gambar, dan font TrueType.
Paket ini tidak membaca HTML atau CSS, jadi dokumennya ditulis dalam Dart,
terpisah dari view yang ditampilkan browser. Tambahkan ke aplikasi Anda
(`dart pub add pdf`); Daravel tidak bergantung padanya.

Menyusun dokumen panjang adalah kerja CPU yang menahan isolate beserta
setiap request di atasnya, jadi jalankan di isolate worker dengan
`Concurrency.runBytes` ([Concurrency](background.md#concurrency)). Task
menerima data biasa (string, angka, list, dan map), bukan model atau
koneksi, karena ia berjalan di isolate lain:

```dart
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

// Di controller atau job:
final data = {'name': student.name, 'scores': await scoresOf(student)};
final [pdf] = await Concurrency.runBytes([() => resultCard(data)]);
return Response.pdf(pdf, filename: 'result-${student.id}.pdf');
```

Font PDF standar hanya mencakup Latin-1. Untuk karakter lain, muat font
TrueType (`pw.Font.ttf(...)`) dan berikan di text style.

## View dicetak Chrome headless

Chrome mencetak halaman HTML ke PDF seperti dialog cetaknya, termasuk CSS
(flexbox, grid, web font). Render view dengan
[HTML bertipe](responses.md#html) Daravel, tulis ke file sementara, lalu
biarkan Chrome mencetaknya. Atur kertas dan margin dengan CSS `@page`:

```dart
import 'dart:io';

import 'package:daravel/html.dart';
import 'package:daravel/process.dart';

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
      env('CHROME_BIN', 'chromium')!,
      '--headless',
      '--disable-gpu',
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
```

- **Instalasi.** Browser di server: Chromium dari paket sistem, Google
  Chrome, atau `chrome-headless-shell` (mode headless lama Chrome sebagai
  binary tersendiri, untuk Chrome 132 ke atas), sekitar 300 MB beserta
  font yang dipakai dokumen Anda. Di image container, tambahkan browser
  dan font-nya ke image.
- **CPU dan memori.** Setiap panggilan menjalankan browser, yang butuh
  sekitar satu detik dan beberapa ratus megabyte selama berjalan. Ia
  berjalan di proses lain, jadi isolate hanya menunggu; tetapi banyak
  panggilan sekaligus bisa menghabiskan sumber daya server. Buat di job
  antrean, tempat jumlah worker membatasinya, atau batasi di request
  dengan pool seperti [`package:pool`](https://pub.dev/packages/pool)
  (BSD-3-Clause): `Pool(2).withResource(() => printWithChrome(view))`.
- **Masukan.** Halaman memuat apa yang ditautkannya. Simpan CSS dan
  gambarnya inline atau di file lokal: halaman yang disusun dari masukan
  pengguna tidak boleh membuat browser server mengambil URL pilihan
  pengguna.
- **Tes.** `Process.fake` menjawab panggilan tanpa browser
  ([Helper](helpers.md)).

## View dicetak Gotenberg

[Gotenberg](https://gotenberg.dev) (MIT) adalah Chromium (dan LibreOffice
untuk file office) di balik API HTTP, dalam container:

```bash
docker run --rm -p "127.0.0.1:3000:3000" gotenberg/gotenberg:9
```

Kirim view sebagai file bernama `index.html` di part `files` dari POST
`multipart/form-data` ke `/forms/chromium/convert/html`; jawabannya
adalah PDF:

```dart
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

Tidak ada yang dipasang di samping aplikasi, dan CPU-nya terpakai di
container, yang bisa berjalan di mesin lain. Request-nya melintasi
jaringan, jadi tempatkan Gotenberg di alamat privat. File CSS dan gambar
ikut di request yang sama sebagai part `files` tambahan. `Http.fake`
menjawabnya di tes ([HTTP client](http-client.md)).

## Hash dan dokumen yang stabil per byte

Tidak satu pun dari ketiga cara itu menghasilkan byte yang sama dua kali
dari masukan yang sama: `package:pdf` menulis waktu dokumen dibuat
(`/CreationDate`), dan Chrome (begitu juga Gotenberg) menulis waktu
pencetakannya. Hash PDF yang dibuat ulang belakangan tidak akan cocok
dengan hash yang dicatat sebelumnya.

Untuk dokumen yang hash-nya dicatat, seperti berita acara yang
ditandatangani:

- **Simpan file sekali dan hitung hash dari byte yang tersimpan.** Hash
  itu lalu milik file tersebut, yaitu yang ditandatangani, diarsipkan,
  dan dikirim. Sajikan dan lampirkan file yang tersimpan, jangan salinan
  yang dibuat ulang.
- **Catat juga dari apa file itu dibuat:** hash datanya (JSON kanonis
  dari record-nya) dan versi template-nya. Dokumen yang dibuat ulang lalu
  bisa diperiksa terhadap sumbernya, walaupun byte-nya berbeda.

## Memilih

Mulailah dengan Gotenberg atau Chrome bila dokumennya sudah ada sebagai
view atau butuh tata letak CSS. Pakai `package:pdf` bila dokumen itu hanya
dibuat sebagai PDF (kartu, label, tiket), atau bila tidak ada yang bisa
dipasang di samping proses Dart. Renderer HTML-ke-PDF murni Dart tidak
ada: ia akan membutuhkan mesin tata letak sebuah browser.
