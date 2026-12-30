<!-- source: pdf.md -->
<!-- sha256:64f6a7118d3b -->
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
<!-- sha256:b6bec060c028 -->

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
dari `contentDisposition`, sehingga nama non-ASCII ikut terbawa, dan nama
kosong, nama yang berisi path, atau karakter kontrol (pindah baris)
melempar `ArgumentError`. Tanpa `filename`, PDF inline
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
<!-- sha256:fa9c8566c7af -->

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

// Fungsi tersendiri: closure yang dibuat di controller bisa ikut membawa
// request, yang tidak bisa dikirim ke isolate lain.
Future<List<Uint8List>> printResultCard(Map<String, Object?> card) =>
    Concurrency.runBytes([() => resultCard(card)]);

// Di controller atau job:
final data = {'name': student.name, 'scores': await scoresOf(student)};
final [pdf] = await printResultCard(data);
return Response.pdf(pdf, filename: 'result-${student.id}.pdf');
```

Font PDF standar hanya mencakup Latin-1. Untuk karakter lain, muat font
TrueType (`pw.Font.ttf(...)`) dan berikan di text style.

## View dicetak Chrome headless
<!-- sha256:a1246779fa81 -->

Chrome mencetak halaman HTML ke PDF seperti dialog cetaknya, termasuk CSS
(flexbox, grid, web font). Render view dengan
[HTML bertipe](responses.md#html) Daravel, tulis ke file sementara, lalu
biarkan Chrome mencetaknya. Atur kertas dan margin dengan CSS `@page`.
Baca [Keamanan](#keamanan) di bawah sebelum halaman membawa tulisan
pengguna.

```dart
import 'dart:io' hide Process; // package:daravel/process.dart punya sendiri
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
      // Environment kosong: rahasia aplikasi tidak ikut.
      'env', '-i', 'PATH=/usr/bin:/bin', 'HOME=${dir.path}',
      'XDG_CACHE_HOME=${env('CHROME_CACHE_DIR', '/var/cache/app-chrome')}',
      env('CHROME_BIN', '/usr/bin/chromium')!,
      '--headless',
      '--disable-gpu',
      '--disable-extensions',
      // Profil sendiri: run yang bersamaan tidak berbagi atau mengunci profil.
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

/// Paling banyak dua browser sekaligus di isolate ini, siapa pun yang meminta.
final chromePool = Pool(2);

Future<Uint8List> minutesPdf(ExamSession session) =>
    chromePool.withResource(() => printWithChrome(minutesView(session)));
```

- **Instalasi.** Browser di server: Chromium dari paket sistem, Google
  Chrome, atau `chrome-headless-shell` (mode headless lama Chrome sebagai
  binary tersendiri sejak Chrome 132), beserta font yang dipakai dokumen
  Anda: ratusan megabyte, ukur milik Anda. Di image container, tambahkan
  browser dan font-nya ke image.
- **`CHROME_BIN` adalah path absolut.** `env -i` hanya menyisakan `PATH`
  `/usr/bin:/bin`, padahal browser juga ada di tempat lain: paket Google
  Chrome memasang `/opt/google/chrome/chrome`, yang lain di
  `/usr/local/bin`. Chromium dari snap (`/snap/bin`) tidak didukung
  dengan cara ini: ia tidak bisa memakai `HOME` di bawah `/tmp`. `env -i`
  hanya untuk Linux dan macOS.
- **Cache font.** Fontconfig menyimpan cache-nya di `XDG_CACHE_HOME`,
  default-nya di `HOME`, yang baru di setiap panggilan: cache akan
  dibangun ulang setiap kali. `CHROME_CACHE_DIR` menunjuk direktori yang
  bertahan, yang bisa ditulisi user yang menjalankan browser.
- **CPU dan memori.** Setiap panggilan menjalankan browser, yang memakai
  waktu dan memorinya sendiri selama berjalan; ukur dokumen yang umum di
  server Anda sebelum menentukan ukuran pool. Ia
  berjalan di proses lain, jadi isolate hanya menunggu; tetapi banyak
  panggilan sekaligus bisa menghabiskan sumber daya server. Buat di job
  antrean, tempat jumlah worker membatasinya, atau pakai satu pool
  bersama, seperti `chromePool` di atas
  ([`package:pool`](https://pub.dev/packages/pool), BSD-3-Clause, dari
  tim Dart; `dart pub add pool`): `Pool` yang dibuat per panggilan tidak
  membatasi apa pun.
  Dengan `serve --isolates=N`, setiap isolate punya pool sendiri.
- **Timeout.** `timeout` dari `Process.run` mematikan proses utama
  browser; renderer dan proses lain yang dijalankannya bisa tetap hidup.
  Jalankan browser di tempat yang batasnya berlaku untuk semuanya:
  container dengan batas memori dan CPU, atau cgroup (`systemd-run
  --scope`), sehingga halaman yang macet atau membengkak tidak ikut
  menjatuhkan server.
- **Tes.** `Process.fake` menjawab panggilan tanpa browser
  ([Helper](helpers.md)).

### Keamanan
<!-- sha256:e15138fd893d -->

Browser yang mencetak halaman melakukan apa yang diperintahkan halaman
itu. Bila ada bagian yang berasal dari pengguna (nama, catatan,
deskripsi yang diunggah), perlakukan halaman itu sebagai tidak
tepercaya:

- **File lokal.** Halamannya adalah halaman `file://`, dan markup di
  dalamnya bisa memuat file lokal lain: `iframe`, `img`, `link`, atau
  `object` yang menunjuk `file:///etc/passwd` atau `.env` aplikasi akan
  mencetaknya ke PDF.
- **Request dari server.** Markup yang menyebut URL membuat server
  mengambilnya: layanan metadata cloud (`http://169.254.169.254/`), panel
  admin, atau database di jaringan internal, dan jawabannya bisa masuk ke
  PDF (server-side request forgery).
- **Escape setiap nilai pengguna.** Taruh teks pengguna hanya di children
  dan atribut helper HTML bertipe, yang meng-escape-nya. Jangan pernah
  memberikannya ke `raw()`, ke `style()` atau `script(content: ...)`,
  dan jangan sebagai atribut URL (`src`, `href`, `data`) kecuali sudah
  diperiksa terhadap skema dan host yang Anda izinkan.
- **Isolasi browser.** Escape adalah satu lapisan; lapisan kedua adalah
  browser yang tidak bisa menjangkau apa pun. Jalankan tanpa akses
  jaringan (container dengan `--network none`, atau network namespace),
  di tempat yang filenya hanya direktori sementaranya dan font-nya. Web
  font dan gambar lalu harus berupa file lokal (font yang terpasang, atau
  file di samping halamannya), karena tidak ada yang bisa diambil.
  Jalankan sebagai user yang bukan root, dengan sandbox Chrome menyala
  (jangan pernah `--no-sandbox`), dengan `--disable-extensions` dan
  `--user-data-dir` di direktori sementara, seperti di atas. Jalankan
  dengan environment kosong, seperti `env -i` di atas: proses anak
  mewarisi environment aplikasi, termasuk rahasianya.

## View dicetak Gotenberg
<!-- sha256:ca8b052ef0e7 -->

[Gotenberg](https://gotenberg.dev) (MIT) adalah Chromium (dan LibreOffice
untuk file office) di balik API HTTP, dalam container:

```bash
docker run --rm -p "127.0.0.1:3000:3000" gotenberg/gotenberg:9
```

Kirim view sebagai file bernama `index.html` di part `files` dari POST
`multipart/form-data` ke `/forms/chromium/convert/html`; jawabannya
adalah PDF:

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

Tidak ada yang dipasang di samping aplikasi, dan CPU-nya terpakai di
container, yang bisa berjalan di mesin lain. File CSS dan gambar ikut di
request yang sama sebagai part `files` tambahan. `Http.fake` menjawabnya
di tes ([HTTP client](http-client.md)).

[Keamanan](#keamanan) resep Chrome berlaku juga di sini, karena
Chromium milik Gotenberg-lah yang mencetak halamannya. Menempatkan
Gotenberg di alamat privat melindungi Gotenberg, bukan apa yang diambil
Chromium-nya. Untuk halaman yang membawa tulisan pengguna:

- set `CHROMIUM_DENY_PRIVATE_IPS=true`, sehingga Chromium-nya menolak
  alamat loopback, privat, dan link-local (`169.254.169.254`), atau
  pakai allow list (`--chromium-allow-list`) berisi apa yang boleh
  dimuat halaman;
- jauhkan `file:`: deny list yang Anda set (`--chromium-deny-list`)
  menggantikan default `^file:(?!//\/tmp/).*`, yang mencegah halaman
  membaca file di luar direktori kerjanya, jadi pertahankan aturan itu
  di dalamnya;
- jalankan container di jaringan yang tidak punya rute ke host internal.

Lihat dokumentasi Gotenberg tentang request keluar untuk rincian versi
Anda.

## Hash dan dokumen yang stabil per byte
<!-- sha256:35ddd22be168 -->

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
<!-- sha256:3f25d3892899 -->

Mulailah dengan Gotenberg atau Chrome bila dokumennya sudah ada sebagai
view atau butuh tata letak CSS. Pakai `package:pdf` bila dokumen itu hanya
dibuat sebagai PDF (kartu, label, tiket), atau bila tidak ada yang bisa
dipasang di samping proses Dart. Renderer HTML-ke-PDF murni Dart tidak
ada: ia akan membutuhkan mesin tata letak sebuah browser.
