<!-- source: mcp.md -->
<!-- sha256:b5a26fb895b5 -->
# Server MCP (daravel_mcp)

[Model Context Protocol](https://modelcontextprotocol.io) memungkinkan
client AI (Claude, ChatGPT, Cursor, atau agent buatan Anda sendiri)
memanggil aplikasi Anda: tool yang melakukan sesuatu, resource yang
dibaca, dan prompt yang dipilih user. Daravel punya dua server MCP, untuk
dua kebutuhan:

| | Server aplikasi Anda | Server development |
| :-- | :-- | :-- |
| Paket | `daravel_mcp` (`laravel/mcp` di Laravel) | `dartisan_cli` (Laravel Boost) |
| Untuk | user Anda dan agent mereka | coding agent yang mengerjakan project |
| Menyediakan | tool, resource, dan prompt yang Anda tulis | route, schema, model, log, docs, `run_command` |
| Berjalan | Streamable HTTP di server, dan stdio | stdio, `dartisan mcp:serve` |

Halaman ini membahas yang pertama; yang kedua dijelaskan di
[dartisan](dartisan.md#agen-ai-coding-mcp). Keduanya tidak pernah memakai
nama class yang sama, jadi satu file boleh meng-import keduanya.

> [!TIP]
> **Panduan Daravel juga sebuah server MCP.** `https://mcp.daravel.dev/mcp`
> melayani panduan terbaru, dari branch main, dalam bahasa Inggris dan Indonesia:
> gratis, tanpa akun, read-only, dengan tool `docs_search`, `docs_read`,
> `docs_pages`, dan `conventions`. Untuk menambahkannya ke Claude Code:
>
> ```bash
> claude mcp add --scope user --transport http daravel-docs https://mcp.daravel.dev/mcp
> ```
>
> Client lain menerima URL-nya sebagai server remote (Streamable HTTP);
> [mcp.daravel.dev](https://mcp.daravel.dev) menjelaskan sisanya. Server
> itu dibangun dengan paket ini
> ([`apps/docs_mcp`](https://github.com/daravel-dev/daravel/tree/main/apps/docs_mcp)),
> dan `dartisan mcp:serve` adalah padanan lokalnya yang juga mengenal
> proyek Anda. Agent tanpa MCP bisa mulai dari
> [daravel.dev/llms.txt](https://daravel.dev/llms.txt), yang mendaftar
> setiap halaman sebagai Markdown.

```bash
dart pub add daravel_mcp          # atau: dartisan pub:add mcp
```

## Tool
<!-- sha256:33da735de4a6 -->

Tool adalah class dengan nama, deskripsi, rule validasi, dan handler. Rule
yang dipakai adalah rule Daravel: rule itu menjadi `inputSchema` tool
(`rulesToJsonSchema`), dan setiap pemanggilan divalidasi sebelum `handle`
berjalan, yang hanya menerima attribute yang sudah tervalidasi.

<!-- include: packages/daravel_mcp/test/guide_examples_test.dart#mcp-tool -->
```dart
final class SearchProducts extends McpServerTool {
  @override
  String get name => 'search_products';

  @override
  String get description => 'Finds products by name.';

  @override
  Map<String, Object> get rules => {
    'query': Rules.required().string().max(100),
    'in_stock': Rules.boolean(),
  };

  @override
  McpToolAnnotations get annotations =>
      const McpToolAnnotations(readOnlyHint: true, idempotentHint: true);

  @override
  Object? handle(ValidatedData input, McpContext context) {
    final query = input.string('query').toLowerCase();
    final inStock = input.maybeBoolean('in_stock') ?? false;
    return {
      'products': [
        for (final p in _products)
          if (p.name.toLowerCase().contains(query) && (!inStock || p.stock > 0))
            {'sku': p.sku, 'name': p.name},
      ],
    };
  }
}
```
<!-- /include -->

- **Yang dikembalikan handler**: string (teks), map (`structuredContent`
  beserta JSON-nya sebagai teks), `McpContent` atau list-nya (teks, gambar,
  audio, resource yang di-embed, tautan resource), atau `McpToolResult`.
  `McpToolResult.error('...')` adalah kegagalan yang dibaca model dan bisa
  diperbaikinya.
- **Validasi yang gagal** menjadi tool error yang menyebut field-nya
  (`isError: true`, pesannya sebagai teks dan di
  `structuredContent.errors`), bukan error protokol: model melihatnya lalu
  mencoba lagi. Request yang salah bentuk (tanpa `name`, `arguments` bukan
  object, tool yang tidak dikenal) menjadi `-32602`.
- **Nama ditulis eksplisit**: 1 sampai 128 huruf, angka, `_`, `-`, dan `.`;
  tidak ada reflection untuk menurunkannya dari nama class. Nama yang salah
  atau dobel, atau rule yang tidak ada, gagal saat boot.
- **`outputSchema`** mendeklarasikan bentuk hasil terstruktur (sejak MCP
  2025-06-18); `rulesToJsonSchema` bisa menuliskannya dari rule. Tool yang
  punya `outputSchema` harus mengembalikan map atau
  `McpToolResult.structured`.
- **`McpServerTool.from(name: ..., handle: ...)`** membuat tool kecil dari
  function.

### Zone request
<!-- sha256:e1a62b2005f9 -->

Handler berjalan di zone request HTTP (atau, lewat stdio, zone pesan):
`Auth.user()`, `Gate.authorize`, `DB.transaction`, `Cache`, dan `Log`
bekerja seperti di controller. `authorize` sebuah tool menyembunyikannya:
tool itu tidak muncul di `tools/list` dan tidak dikenal oleh `tools/call`
bagi user yang ditolaknya. `Gate.authorize` yang gagal di dalam `handle`
menjadi tool error dengan pesan policy; begitu juga 404 dari `findOrFail`.
Exception lain dicatat ke log beserta stack trace-nya, dan model membaca
`An internal error occurred.` (pesannya juga ikut jika `APP_DEBUG=true`).

### Progres, log, dan pembatalan
<!-- sha256:13ab52ef1114 -->

<!-- include: packages/daravel_mcp/test/guide_examples_test.dart#mcp-progress -->
```dart
final class RestockAll extends McpServerTool {
  @override
  String get name => 'restock_all';

  @override
  String get description => 'Orders stock for every empty product.';

  // Hidden from the users who may not restock.
  @override
  Future<bool> authorize(McpContext context) => Gate.allows('restock');

  @override
  Future<Object?> handle(ValidatedData input, McpContext context) async {
    final empty = [
      for (final p in _products)
        if (p.stock == 0) p,
    ];
    context.log(McpLogLevel.info, 'Restocking ${empty.length} products.');
    for (final (index, product) in empty.indexed) {
      context.throwIfCancelled(); // notifications/cancelled
      _restocked.add(product.sku);
      context.progress(index + 1, total: empty.length, message: product.sku);
    }
    return McpToolResult.text('Ordered ${empty.length} products.');
  }
}
```
<!-- /include -->

`context.progress` mengirim `notifications/progress` jika client
memintanya (`_meta.progressToken`); setiap nilai harus lebih tinggi dari
yang sebelumnya. `context.log` mengirim `notifications/message` pada atau
di atas level yang dipilih client dengan `logging/setLevel` (`info` sampai
client memilih); client 2026-07-28 menyebut levelnya di setiap request,
atau tidak mendapat pesan log. Lewat HTTP, notifikasi pertama mengubah
respons menjadi stream server-sent event: notifikasi dikirim begitu muncul,
lalu hasilnya.
Client harus menerima `application/json` dan `text/event-stream`, seperti
yang diminta spesifikasinya; kalau tidak, jawabannya 406. Endpoint dengan
`streaming: false` hanya menjawab dalam JSON, tanpa notifikasi.

`notifications/cancelled` membatalkan `context.cancellation`, yaitu
`CancellationToken` Daravel: `isCancelled` menjadi true,
`throwIfCancelled()` melempar exception, query baru tidak dijalankan, dan
`DB.transaction` di-rollback alih-alih di-commit. Request yang dibatalkan
tidak dijawab. Client 2026-07-28 membatalkan lewat HTTP dengan menutup
koneksinya. Hal yang sama terjadi pada panggilan yang request HTTP-nya
melewati timeout sebelum jawabannya dimulai, dengan
`HTTP_CANCEL_ON_TIMEOUT=enforce`; klien mendapat `503`. Jika pembatalan
sampai ke isolate lain dari isolate yang menjalankan tool, pembatalan itu
lewat session store dan terlihat dalam `MCP_STREAM_POLL`.

## Resource, template, dan prompt
<!-- sha256:8bc7b42aa301 -->

<!-- include: packages/daravel_mcp/test/guide_examples_test.dart#mcp-resources -->
```dart
final class CatalogOverview extends McpServerResource {
  @override
  String get uri => 'catalog://overview';

  @override
  String get name => 'overview';

  @override
  String get mimeType => 'text/markdown';

  @override
  Object? read(McpContext context) =>
      '# Catalog\n\n${_products.length} products.';
}

final class ProductPage extends McpServerResourceTemplate {
  @override
  String get uriTemplate => 'catalog://products/{sku}';

  @override
  String get name => 'product';

  @override
  String get mimeType => 'application/json';

  @override
  Map<String, Object> get rules => {'sku': Rules.required().alphaDash()};

  @override
  Object? read(String uri, ValidatedData params, McpContext context) {
    for (final p in _products) {
      if (p.sku == params.string('sku')) {
        return {'sku': p.sku, 'name': p.name, 'stock': p.stock};
      }
    }
    throw McpError.resourceNotFound(uri);
  }
}
```
<!-- /include -->

`read` mengembalikan string (teks dengan `mimeType`), byte (`List<int>`,
dikirim base64), `McpResourceContents` atau list-nya, atau nilai JSON lain.
Template mengikuti RFC 6570 level 1 dan 2: `{name}` cocok dengan satu nilai
tanpa `/` atau `\`, juga tidak sebagai `%2F` atau `%5C`, dan `{+name}` boleh
berisi keduanya. Variabelnya divalidasi dengan `rules` (`-32602` beserta
error-nya): beri variabel yang menjadi bagian dari sebuah path aturan
sendiri, karena `..` juga sebuah nilai. URI yang tidak cocok dengan apa pun,
atau 404, menjadi `-32002` (resource tidak ditemukan), dan `-32602` untuk
client 2026-07-28. Pencocokan tidak pernah backtrack, sehingga URI yang
direkayasa tidak bisa membuatnya lambat.

<!-- include: packages/daravel_mcp/test/guide_examples_test.dart#mcp-prompt -->
```dart
final class DescribeProduct extends McpServerPrompt {
  @override
  String get name => 'describe_product';

  @override
  String get description => 'Writes a product description.';

  @override
  Map<String, Object> get rules => {
    'sku': Rules.required().alphaDash(),
    'tone': Rules.inList(const ['playful', 'formal']),
  };

  @override
  Object? handle(ValidatedData arguments, McpContext context) => [
    McpPromptMessage.user(
      'Write a ${arguments.maybeString('tone') ?? 'formal'} description of '
      'the product catalog://products/${arguments.string('sku')}.',
    ),
  ];
}
```
<!-- /include -->

Argumen sebuah prompt adalah key tingkat atas dari rule-nya (wajib jika
rule-nya `required`), dijelaskan oleh `argumentDescriptions`.

## Melayani
<!-- sha256:9943a02bd6a3 -->

<!-- include: packages/daravel_mcp/test/guide_examples_test.dart#mcp-server -->
```dart
final McpServerDefinition shop = McpServerDefinition(
  name: 'shop',
  version: '1.0.0',
  instructions: 'Search the catalog before answering questions about it.',
  tools: [SearchProducts(), RestockAll()],
  resources: [CatalogOverview()],
  resourceTemplates: [ProductPage()],
  prompts: [DescribeProduct()],
);

Application createShopApp() => Application.configure(basePath: '.')
    .withMcp(servers: [shop]) // also `dartisan mcp:app shop`
    .withPolicies((gate) => gate.define('restock', (user, _) => user != null))
    .withRouting(
      api: (router) {
        router.mcp('/mcp/catalog', server: shop, stateless: true);
        router.mcp('/mcp', server: shop).middleware([
          Mw.auth(['token']),
        ]);
      },
    )
    .create();
```
<!-- /include -->

`router.mcp` mendaftarkan satu route untuk `POST`, `GET`, dan `DELETE`,
sehingga middleware-nya (`Mw.auth(['token'])`, `Mw.auth(['jwt'])`,
`Mw.throttle(...)`, atau milik Anda sendiri) menjaga seluruh endpoint, dan
user yang diautentikasinya adalah user yang dilihat handler.

- **Stateful** (default): `initialize` menjawab dengan `Mcp-Session-Id`
  (256 bit acak). Session disimpan di cache store `MCP_SESSION_STORE`
  (`process`, dipakai bersama oleh setiap isolate `serve --isolates=N`;
  `database` atau `redis` antar-server; `memory` menahan `APP_ISOLATES`
  yang tidak diisi pada satu isolate, dan server dengan beberapa isolate
  memberi warning, begitu pula untuk `sessionStore` milik endpoint yang
  disimpan di setiap isolate; dengan `APP_PROCESSES` di atas 1 server
  memberi warning untuk `process`, yang session-nya disimpan tiap proses;
  dibaca melewati salinan dekat `CACHE_PROCESS_L1_TTL`,
  sehingga session yang diakhiri di satu isolate langsung hilang di isolate
  lain) selama `MCP_SESSION_TTL` sejak
  request terakhirnya. Session terikat ke user yang memulainya: request user
  lain dengan session itu menjadi 403, dan request yang user-nya tidak bisa
  dibaca (store milik guard sedang mati) gagal dengan error dari guard,
  untuk JWT sebuah 503. Request tanpa header itu menjadi
  400, dengan session yang sudah kedaluwarsa menjadi 404 (client memulai
  lagi). Selama store-nya tidak bisa dihubungi (Redis mati), jawabannya
  503: session itu masih ada, dan client mencoba lagi nanti. Dalam sebuah batch,
  bila `logging/setLevel` tidak bisa disimpan, panggilan itu mendapat error dan
  yang lain mendapat hasilnya: kirim ulang yang gagal saja.
  `GET` membuka stream pesan server untuk session itu, `DELETE`
  mengakhirinya.
- **Stateless** (`stateless: true`): tidak ada yang disimpan, `GET` dan
  `DELETE` menjadi 405. Untuk server publik read-only di belakang CDN atau
  di beberapa mesin tanpa store bersama.
- **Hanya JSON** (`streaming: false`): client cukup menerima
  `application/json`; notifikasi dibuang dan `GET` menjadi 405.

Revisi protokol 2025-11-25, 2025-06-18, 2025-03-26, dan 2024-11-05
didukung; jawaban mengikuti revisi yang dinegosiasikan (`title`,
`structuredContent`, dan tautan resource sejak 2025-06-18, annotation dan
audio sejak 2025-03-26). Batch JSON-RPC hanya diterima di dua revisi yang
lebih lama, karena spesifikasinya menghapus batch di 2025-06-18, dan berisi
paling banyak `MCP_MAX_BATCH` pesan.

### Client 2026-07-28
<!-- sha256:a801ed79c522 -->

Revisi 2026-07-28 didukung di samping keempat revisi itu, di setiap endpoint
dan lewat stdio, tanpa pengaturan apa pun. Revisi ini tidak punya
`initialize` dan tidak punya session: setiap request menyebut di `_meta`-nya
revisi yang dipakainya, siapa client-nya, dan apa yang bisa dilakukannya.
`server/discover` memberi tahu client apa yang ditawarkan server, dan revisi
mana yang didukungnya tanpa handshake.

- **Tanpa session.** `context.session` berisi apa yang disebut request itu
  sendiri, dan tidak punya `id`; tidak ada yang disimpan untuk request
  berikutnya, juga di endpoint stateful. `GET` dan `DELETE` menjadi 405, dan
  `Mcp.notify` tidak bisa menjangkau client seperti ini.
- **Penjagaan yang sama.** Middleware route berjalan sebelum setiap request.
  Apa yang disebut `_meta` tentang client hanyalah pengakuannya sendiri:
  user-nya adalah user yang diautentikasi middleware.
- **Kemampuan client** ada di `context.session.clientCapabilities`. Tool yang
  butuh lebih melempar `McpError(-32021, ...)` dengan kemampuan yang kurang di
  `data`, di bawah `requiredCapabilities`, dan itu menjadi 400. Lakukan
  sebelum tool melaporkan progres atau memulai pekerjaan panjang: begitu
  jawabannya berupa stream, statusnya 200.
- **Kode error.** Revisi ini menyimpan `-32020` sampai `-32099` untuk dirinya
  sendiri. Jika `McpError` memakai kode yang tidak diberi arti di sana,
  misalnya `-32042` yang lama, client menerima `-32603`, dengan pesan dan
  `data` error itu.
- **Header.** Lewat HTTP, `MCP-Protocol-Version`, `Mcp-Method`, dan, untuk
  tool, prompt, atau resource, `Mcp-Name` mengulang isi body. Jika salah
  satunya tidak ada, datang dua kali, atau berbeda dari body, request itu
  menjadi 400 (`-32020`), jadi proxy harus meneruskannya apa adanya.
- **Pergi berarti membatalkan.** Server baru tahu bahwa client sudah menutup
  koneksi saat ia menulis ke koneksi itu. Karena itu panggilan yang belum
  mengirim apa pun selama `MCP_STREAM_AFTER` (`5s`) dijawab dengan event
  stream sejak saat itu, yang tidak punya request timeout dan menulis komentar
  setiap 15 detik sampai hasilnya ada. Saat server melakukan drain, stream
  berakhir dan panggilannya dibatalkan. Endpoint dengan `streaming: false`
  tidak tahu bahwa client-nya sudah pergi, begitu pula panggilan yang tidak
  mengirim apa pun dengan `HTTP_CANCEL_ON_TIMEOUT=enforce`: di sana timeout
  yang menghentikannya.
- **Stream mengakhiri route.** Saat stream dimulai, middleware di sekeliling
  route berjalan sampai selesai sementara panggilannya masih bekerja: lock
  yang dipegang salah satunya dilepas, begitu pula giliran
  `HTTP_MAX_CONCURRENCY`. Ambil lock seperti itu di dalam tool, atau biarkan
  panggilan yang diam ditunggu, dengan `MCP_STREAM_AFTER=0` atau, untuk satu
  endpoint, `streamAfter: Duration.zero`: panggilan seperti itu terkena
  request timeout, dan tidak tahu bahwa client-nya sudah pergi. Panggilan
  selalu ditunggu di dalam transaction yang dibuka middleware di sekeliling
  route, dan yang dilaporkannya datang bersama hasilnya; juga setelah server
  mulai drain, dan di sana laporannya tidak ikut. Meski begitu, tempat
  transaction adalah di dalam tool: tool yang melempar exception dijawab
  dengan kegagalannya, untuk client dari revisi mana pun, dan transaction di
  sekeliling route tetap di-commit.
- **Cache.** Daftar dan resource menyebut bahwa isinya tidak untuk di-cache
  (`ttlMs: 0`, `cacheScope: private`), karena `authorize` bisa menampilkan
  hal lain ke user berikutnya.

Revisi yang tidak dikenal server menjadi 400 dengan `-32022` dan daftar
revisi yang dikenalnya.

### Pesan ke session
<!-- sha256:13d414abc91f -->

`Mcp.notify(server, sessionId, method, params: ...)` mengantrekan notifikasi
untuk stream `GET` session itu dari mana saja (job di queue, listener),
isolate mana pun yang memegang stream-nya. Pesan diberi nomor: client yang
tersambung ulang dengan `Last-Event-ID` mendapat pesan yang terlewat
(`MCP_STREAM_REPLAY` terakhir). Stream baru dari session yang sama
menggantikan stream lama, sehingga tidak ada pesan yang terkirim dua kali,
dan stream berakhir saat server melakukan drain. Untuk endpoint dengan
`sessionStore` atau `sessionTtl` sendiri, berikan nilai yang sama sebagai
`store:` dan `sessionTtl:`. Sebuah pesan disimpan selama waktu itu sejak
diterbitkan, juga bila session-nya terus berjalan, dan dari pesan yang tidak
dibaca siapa pun, 1000 terakhir yang disimpan.

### stdio
<!-- sha256:75ac94922812 -->

Dengan `mcpAppCommands` (dari `package:daravel_mcp/commands.dart`) di
`bootstrap/commands.dart`,
`dartisan mcp:app [name]` melayani salah satu server yang diberikan ke
`withMcp` lewat stdin dan stdout, untuk client desktop, termasuk di bundle
AOT. stdout hanya berisi pesan protokol; log dan `print` dikirim ke
stderr. `--user=<id>` mengautentikasi setiap pesan sebagai user tersebut;
command berakhir dengan error saat tidak ada user dengan id itu, dan pesan
dijawab dengan error setelah user itu dihapus.

```json
{
  "mcpServers": {
    "shop": { "command": "dart", "args": ["run", "bin/dartisan.dart", "mcp:app", "shop"] }
  }
}
```

## Keamanan
<!-- sha256:574db31888b4 -->

- **Origin.** Request browser yang `Origin`-nya bukan origin `APP_URL`,
  tidak ada di `MCP_ALLOWED_ORIGINS` (`*` untuk semua), dan bukan
  `localhost` di `APP_ENV=local` atau `testing` menjadi 403: halaman web
  tidak bisa menjangkau server lokal lewat DNS rebinding. Request tanpa
  `Origin` (client desktop, server lain) diterima.
- **Batas.** Body di atas `MCP_MAX_BODY` (4 MiB) menjadi 413, JSON yang
  lebih dalam dari `MCP_MAX_JSON_DEPTH` (64) menjadi 400 sebelum di-decode,
  URI yang lebih panjang dari 4 096 karakter menjadi `-32602`, begitu juga
  `initialize` yang `clientInfo` dan `capabilities`-nya melebihi 64 KB.
  `dartisan mcp:app` memakai pengaturan yang sama: baris di atas batas body
  menjadi parse error tanpa disimpan utuh, sedangkan JSON yang lebih dalam
  atau batch yang lebih besar menjadi `-32600`.
- **Session** terikat ke user-nya, id-nya tidak pernah disimpan sebagai
  key cache (yang disimpan adalah SHA-256-nya), dan client stateless tidak
  bisa membatalkan request client lain.
- **Error** tidak membawa stack trace. Client membaca apa yang ditujukan
  kepadanya: `McpError`, pesan validasi, dan pesan exception berstatus 4xx,
  misalnya 403 dari `Gate.authorize`. Teks exception lain hanya dikirim jika
  `APP_DEBUG=true`.

Pasang rate limit di endpoint yang terautentikasi (`Mw.throttle('mcp')`
dengan `Limit` per user); session juga dihitung ke jumlah entri cache store
(`CACHE_PROCESS_MAX_ENTRIES`).

## Testing
<!-- sha256:97d9d66428d9 -->

`McpTestClient` (`package:daravel_mcp/testing.dart`) berbicara Streamable
HTTP lewat `TestClient`, sehingga test yang sama berjalan di dalam proses
atau lewat socket sungguhan (`DARAVEL_TEST_TRANSPORT=socket`), dengan
`actingAs` dan `withToken`:

<!-- include: packages/daravel_mcp/test/guide_examples_test.dart#mcp-test -->
```dart
final mcp = McpTestClient(TestClient(app), path: '/api/mcp/catalog');
await mcp.initialize();

(await mcp.listTools())
  ..assertToolExists('search_products')
  ..assertToolHidden('restock_all'); // a guest may not restock

(await mcp.callTool('search_products', {'query': 'tea', 'in_stock': true}))
  ..assertToolSucceeded()
  ..assertStructured({
    'products': [
      {'sku': 'TEA-01', 'name': 'Green tea'},
    ],
  });

(await mcp.callTool(
  'search_products',
  {},
)).assertToolValidationErrors(['query']);
```
<!-- /include -->

Dengan `protocolVersion: '2026-07-28'` client ini memakai revisi tersebut;
`initialize()` lalu memanggil `server/discover`, sehingga test yang sama
berjalan dengan keduanya. `assertToolFailed`, `assertTextContains`,
`assertError(code)`, dan `assertNotified('notifications/progress')`
memeriksa sisanya; notifikasi
dari respons yang di-stream ada di `notifications`. Aplikasi
[`mcp_demo`](https://github.com/daravel-dev/daravel/tree/main/apps/mcp_demo)
punya server publik stateless dan server workspace yang dilindungi token,
dengan policy, transaksi, dan progres, beserta test-nya.

Belum didukung: sampling, elicitation, roots, completions, dan subscription
resource; dari 2026-07-28 juga `subscriptions/listen`, input-required
result, parameter tool di header (`x-mcp-header`), dan extension seperti
tasks.
