<!-- source: payments.md -->
<!-- sha256:7faea4d5f55c -->
# Pembayaran

`daravel_payments` menerima pembayaran lewat Midtrans, Xendit, atau Stripe
di balik satu API, dan menerapkan notifikasinya tepat sekali: hanya dari
gateway, hanya untuk jumlah yang dipesan, tidak pernah dua kali, dan tidak
pernah mundur.

```bash
dartisan pub:add payments
```

```dart
// bootstrap/app.dart
import 'package:daravel_payments/daravel_payments.dart';

Application createApp() => Application.configure(basePath: basePath)
    .withPayments()          // POST /payments/webhook/{gateway}
    // ...
    .create();
```

Tambahkan `CreatePaymentTables()` ke `bootstrap/migrations.dart` lalu
jalankan migrate. Migrasi ini membuat `payment_transactions` (satu baris
per pesanan dan gateway) dan `payment_webhook_logs` (satu baris per
notifikasi yang ditangani).

```dotenv
PAYMENT_GATEWAY=midtrans          # gateway default
MIDTRANS_SERVER_KEY=SB-Mid-server-...
MIDTRANS_IS_PRODUCTION=false
XENDIT_SECRET_KEY=xnd_development_...
XENDIT_WEBHOOK_TOKEN=...          # Dashboard → Webhooks → verification token
STRIPE_SECRET=sk_test_...
STRIPE_WEBHOOK_SECRET=whsec_...
```

Key tidak pernah muncul di response atau log: konfigurasi hanya
menampilkan apakah setiap gateway sudah dikonfigurasi.

## Menerima pembayaran
<!-- sha256:6694a6664951 -->

<!-- include: packages/daravel_payments/test/guide_examples_test.dart#payments-checkout -->
```dart
// routes/api.dart
void checkoutRoutes(Router router) {
  router.post('/checkout', (request) async {
    final user = await request.user<User>() ?? abort(401);
    final data = await request.validate({
      'order_id': Rules.required().integer(),
    });
    final order = await Order.findOrFail(data.integer('order_id'));
    final checkout = await Payment.checkout(
      PaymentRequest(
        orderId: order.number, // unique: gateways key on it
        amount: order.total, // 150000 rupiah, 19.99 dollars
        items: [PaymentItem(name: order.title, price: order.total)],
        customer: PaymentCustomer(name: user.name, email: user.email),
        methods: ['qris', 'gopay'], // the gateway's own names
        successUrl: 'https://shop.example/thanks',
      ),
      gateway: 'midtrans', // PAYMENT_GATEWAY when left out
    );
    return checkout.toJson(); // redirect_url, token (Snap.js)
  });
}
```
<!-- /include -->

`amount` ditulis dalam satuan utama mata uangnya; setiap gateway
mengonversinya sesuai API-nya (unit terkecil untuk Stripe, rupiah bulat
untuk Midtrans). Tidak ada yang dibulatkan: `amount` atau harga item dengan
desimal lebih banyak daripada yang diterima mata uang atau gateway-nya menjadi
`ArgumentError` yang menyebut namanya (dua desimal, tanpa desimal untuk mata
uang seperti JPY, dan rupiah bulat di Midtrans). Jumlah semua `items` harus sama dengannya, termasuk ongkos
kirim: Stripe menagih jumlah `items`, sehingga `amount` yang lain menjadi
`ArgumentError` sebelum Stripe ditanya (tanpa `items`, seluruh `amount` menjadi satu
baris), dan Midtrans menolaknya. Pembayaran dicatat sebagai
`pending` sebelum gateway ditanya, lalu dilengkapi dengan jawabannya. Tamu mendapat
401, dan `order_id` yang tidak dikirim atau tidak menunjuk order apa pun
mendapat 422 atau 404, sebelum gateway mana pun dipanggil.

| Gateway | Yang dibuat | Pelanggan membayar di |
|---|---|---|
| Midtrans | transaksi Snap | `redirect_url`, atau Snap.js dengan `token` dan client key Anda |
| Xendit | invoice (`/v2/invoices`) | `redirect_url` (halaman invoice) |
| Stripe | Checkout Session | `redirect_url` (Stripe Checkout) |

Invoice Xendit adalah yang kini disebut Xendit sebagai payment link legacy,
di samping Payment Session; invoice tetap didukung penuh.

Panggil `Payment.checkout` setelah transaksi. Di dalam transaksi, di koneksi mana
pun, `Payment.checkout` melempar `StateError` sebelum gateway ditanya: gateway
tidak ikut dalam rollback, jadi pelanggan bisa membayar order yang tidak ada.
Simpan order di `DB.transaction`, lalu mulai pembayaran setelah transaksi itu
selesai:

```dart
final order = await DB.transaction(() => placeOrder(cart));
final checkout = await Payment.checkout(
  PaymentRequest(orderId: order.number, amount: order.total),
);
```

Kode yang mungkin berjalan di dalam transaksi pemanggilnya bisa menunggu commit
dengan `DB.afterCommit(() async { ... })`. Callback itu mengikuti
transaksi tempat ia dipanggil, di koneksi mana pun, dan error dari checkout
sampai ke pemanggil
transaksi yang sudah di-commit. Pekerjaan yang masih berjalan setelah transaksinya
berakhir tanpa commit (`timeout`-nya lewat, atau dibatalkan) juga ditolak. Transaksi milik test `refreshDatabase` tidak
dihitung.

Yang terjadi pada checkout yang tidak berakhir baik:

- **Gateway tidak menjawab, atau prosesnya berakhir lebih dulu.** Catatannya
  tetap ada, `pending` dengan `starting` bernilai true dan tanpa referensi, dan
  notifikasi untuk order itu diterapkan padanya. Biarkan pelanggan mencoba lagi
  dengan order yang sama: Stripe menerima `Idempotency-Key` yang sama dan
  memberikan sesi yang sudah dibuatnya, invoice yang sudah ada di Xendit dicari
  lewat order-nya (bila invoice itu sudah dibayar, pembayarannya dicatat `paid`,
  invoice lain tidak dibuat, dan percobaan itu ditolak seperti untuk order yang
  sudah dibayar; invoice yang uangnya dikembalikan tetap terlihat dibayar di
  Xendit), dan Midtrans mengganti token sebuah order selama metode
  pembayaran belum dipilih. Di route dengan
  [`.idempotent()`](routing.md#percobaan-ulang-yang-aman), 5xx yang sudah dijawab
  aplikasi Anda tetap menjadi jawaban untuk `Idempotency-Key` itu: client
  mengirim key baru untuk percobaan tersebut.
- **Gateway menolak pembayaran** (4xx selain 408, 409, dan 425): tidak ada catatan
  yang tertinggal, kecuali percobaan sebelumnya untuk order itu tidak mendapat
  jawaban.
- **Pelanggan meminta lagi** setelah checkout yang berhasil: `redirect_url` yang
  sama selama sehari, tanpa bertanya ke gateway, juga bila item, metode, atau
  URL-nya sekarang berbeda. Klik kedua saat gateway masih ditanya menunggu
  jawaban itu, paling lama 40 detik (80 bila panggilan itu lebih dulu mencari
  invoice sebelumnya di Xendit). Panggilan yang satu
  request-nya lebih lama dari 40 detik bisa didahului: hasilnya checkout dari panggilan yang lain,
  atau `DaravelException` bila yang lain itu tidak punya checkout dengan jumlah
  yang sama. Bila order sudah dibayar atau
  berakhir, bila sehari itu sudah lewat, atau bila jumlahnya berbeda,
  `UniqueConstraintViolationException` dilempar sebelum gateway ditanya: pakai id
  order baru. Percobaan yang belum mendapat jawaban boleh diulang dengan jumlah
  lain; bila halaman yang pertama ternyata sempat dibuat dan dibayar, hasilnya
  `PaymentAmountMismatch`.
- **Timeout route habis lebih dulu.** Nilai bawaan `HTTP_REQUEST_TIMEOUT` adalah
  30 detik, jadi klik yang menunggu lebih lama mendapat `503`, baik yang pertama
  maupun yang kedua. Panggilan pertama tetap berjalan dan mencatat jawaban gateway.
  Minta pelanggan mencoba lagi sebentar kemudian dengan order yang sama: begitu
  gateway sudah menjawab, mereka mendapat halaman dari panggilan pertama. Di route
  dengan `.idempotent()`, percobaan itu memerlukan key baru, seperti di atas. Bila
  klik boleh menunggu, beri route itu waktu lebih lama,
  `.timeout(const Duration(seconds: 90))`, begitu juga proxy di depannya.
- **Anda beralih ke gateway lain** setelah satu gateway tidak menjawab: masing-masing
  punya catatan sendiri, dan `Payment.find` memberikan yang sudah mendapat jawaban.
- **Database gagal setelah gateway menjawab.** Bila sudah lewat 40 detik,
  panggilan lain mungkin sudah memberikan halamannya, jadi `DaravelException`
  dilempar. Selain itu Anda tetap menerima checkout-nya,
  dan error di log, `Payment started, but the answer of the gateway is not
  recorded`, memuat gateway, id order, dan referensi dari gateway. Catatan yang
  dibuat sebelum gateway ditanya tetap menemukan ordernya.

## Notifikasi
<!-- sha256:3dc02e5479e1 -->

Atur URL notifikasi setiap gateway ke `https://<aplikasi Anda>/payments/webhook/<gateway>`:
`/payments/webhook/midtrans`, `/xendit`, atau `/stripe`. Setiap notifikasi:

1. **Diverifikasi.** Midtrans: `signature_key` harus sama dengan
   `SHA512(order_id + status_code + gross_amount + server key)`. Xendit:
   header `x-callback-token` harus sama dengan verification token Anda.
   Stripe: salah satu signature `v1` di `Stripe-Signature` harus sama
   dengan HMAC-SHA256 dari `<timestamp>.<body>` dengan endpoint secret,
   dan timestamp-nya paling jauh lima menit. Perbandingannya memakai waktu
   konstan. Selain itu dijawab 401 dan tidak mengubah apa pun. Setiap
   notifikasi Midtrans yang terverifikasi memicu pencarian
   [API status](https://docs.midtrans.com/reference/get-transaction-status)
   berdasarkan `order_id` terautentikasi. Jawaban tidak ditemukan (kode
   404 tanpa status transaksi) memicu satu pencarian lagi berdasarkan
   `transaction_id` notifikasi, termasuk untuk DANA dan BI SNAP. Kedua
   jalur tetap mensyaratkan jawaban tentang order terautentikasi, id dan
   status transaksi berupa teks tak kosong, serta kode 2xx atau 407 dengan
   `expire`. Id event, status, jumlah, mata uang, waktu, dan payload mentah
   berasal dari API. Jawaban tidak sah, jawaban lunas tanpa `gross_amount`
   yang terbaca, atau dua jawaban tidak ditemukan menghasilkan 5xx tanpa
   menerapkan maupun mencatat event, sehingga Midtrans mengirim ulang
   notifikasinya. Pemanggilan langsung `status(orderId, reference:)`
   mencari order lewat `reference` bila Midtrans tidak mengenalnya lewat
   id-nya, dan menghasilkan `pending` bila keduanya tidak ditemukan; jawaban
   lunas tanpa jumlah yang terbaca juga melempar `PaymentGatewayException`
   di sana, sehingga rekonsiliasi tidak pernah melunaskan tanpa
   membandingkan jumlah. Notifikasi tanpa `transaction_id`, dengan
   `transaction_id` lebih dari 255 karakter, dengan `.` atau `..` sebagai
   id order atau transaksinya, atau dengan medan yang seharusnya teks
   tetapi bukan teks, dijawab 400 sebelum pencarian apa pun.
   Per order satu batch pencarian berjalan dan satu menunggu: notifikasi
   yang tiba selama sebuah batch masuk ke batch yang menunggu. Sebuah batch
   mencari order sekali dan, bila Midtrans tidak mengenalnya lewat id-nya,
   tiap `transaction_id` berbeda di batch itu bergiliran, sehingga tiap
   notifikasi menerima jawaban untuk transaksinya sendiri: paling banyak
   1 + 4 panggilan keluar per batch. `transaction_id` berbeda kelima saat
   batch yang menunggu penuh dijawab 429 dengan `Retry-After: 1`, yang
   diulang Midtrans. Tiap notifikasi untuk order lain membuat panggilannya
   sendiri; `HTTP_MAX_IN_FLIGHT` (tanpa batas sebelum Anda men-set-nya)
   membatasi jumlah yang berjalan serentak.
   Jawaban yang selesai tidak disimpan sebagai cache. Pengirim yang
   memegang satu notifikasi bertanda tangan sah untuk sebuah order bisa
   terus mengisi keempat tempat itu dengan transaction id palsu: terukur
   dengan delapan pengirim, pengiriman sah berjarak 150 ms semuanya dijawab
   429 selama banjir berlangsung dan diterapkan begitu banjir berhenti
   (Midtrans mengulang 429). Atur pembatasan laju masuk melalui
   `withPayments(middleware: ...)` dan perhitungkan panggilan
   status keluar serta ketersediaan gateway; bila `throttle` dipasang di
   sana, jawaban 429 itu ikut memakan kuotanya seperti permintaan lain.
   Izinkan HTTPS keluar ke `api.midtrans.com` dan, untuk checkout,
   `app.midtrans.com` pada produksi, atau `api.sandbox.midtrans.com` dan
   `app.sandbox.midtrans.com` pada sandbox.
2. **Diterapkan sekali.** Id-nya masuk ke `payment_webhook_logs` (unik per
   gateway) dalam transaksi yang sama dengan perubahannya. Setelah sebuah
   notifikasi menggerakkan pembayaran, pengiriman ulangnya dijawab
   `{"status": "duplicate"}` dan tidak melakukan apa pun. Notifikasi yang
   tidak menggerakkan apa pun (`unknownOrder`, `unchanged`, `ignored`,
   `amountMismatch`) diperiksa lagi saat dikirim ulang, sehingga notifikasi
   yang tiba sebelum order-nya tersimpan diterapkan pada pengiriman ulang
   oleh gateway. Id Midtrans memuat order, transaksi, status, dan
   `fraud_status`: `capture` kartu yang ditahan untuk ditinjau
   (`challenge`) dan `capture` yang sama setelah diterima adalah dua
   notifikasi, dan notifikasi satu order tidak pernah dianggap milik order
   lain.
3. **Diperiksa.** Baris pembayaran dikunci; notifikasi dengan mata uang
   lain atau jumlah lain tidak mengubah apa pun, mengirim event
   `PaymentAmountMismatch`, dan meninggalkan error di log. Tanpa mata uang,
   hanya jumlahnya yang dibandingkan.
4. **Hanya bergerak maju.** `pending` → `paid`, `failed`, `expired`, `refunded`;
   `failed` atau `expired` → `paid` (pelunasan yang terlambat); `paid` →
   `refunded`. `pending` yang terlambat setelah `paid` diabaikan. Hanya Midtrans
   yang memberitahukan refund, untuk seluruh jumlah: refund di Stripe atau Xendit,
   atau refund sebagian, tidak mengubah apa pun di sini dan tidak mengirim
   `PaymentRefunded`.
5. **Dicocokkan dengan pembayaran di catatan.** Satu order bisa punya dua
   pembayaran di Stripe atau Xendit, misalnya karena jawaban checkout pertama
   hilang. Bila pembayaran yang lain dibayar lebih dulu, pembayaran itu
   menggantikan yang ada di catatan. Bila yang lain itu `failed` atau `expired`,
   tidak ada yang berubah, kecuali catatannya belum punya jawaban gateway: saat
   itu hanya order yang menentukan. Bila keduanya dibayar, catatannya tetap,
   `PaymentPaidTwice` dikirim, dan sebuah error masuk ke log: kembalikan uang
   salah satunya. Event ini bisa datang lebih dari sekali untuk satu pembayaran
   kedua, jadi listener yang mengembalikan uang harus melakukannya sekali saja
   untuk tiap `event.checkoutReference`. Midtrans menamai pembayaran secara berbeda saat checkout dan di
   notifikasinya, jadi di sana hanya order yang menentukan. Begitu juga gateway
   buatan Anda sendiri, kecuali event-nya mengisi `checkoutReference`.

Id order dan event dibatasi 255 karakter Unicode. Webhook yang melampaui
batas dijawab 400; `Payment.checkout` dan `Payment.manager.apply` dari
aplikasi melempar `ArgumentError` sebelum gateway atau basis data
dihubungi. Id event Midtrans memuat id order, id transaksi, dan status,
sehingga dengan Midtrans id order tetap jauh di bawah batas itu: Midtrans
sendiri mengizinkan 50 karakter untuk id order Snap
(`transaction_details.order_id`,
https://docs.midtrans.com/reference/json-objects). Pada MySQL dan
MariaDB, id event dari satu order yang hanya berbeda huruf besar-kecil dianggap satu
event menurut kolasi bawaan, sedangkan PostgreSQL dan SQLite membedakannya. Di
sana, id order pada satu gateway harus berbeda lebih dari huruf besar-kecil, aksen,
atau spasi di akhir: `Payment.checkout` menolak yang kedua dengan
`DaravelException`, dan notifikasi untuknya menjadi `unknownOrder` dengan error di
log. Payload JSON log disimpan utuh
hingga 65.535 byte UTF-8; selebihnya hanya menyimpan
`{"truncated":true,"bytes":N}`. Event untuk listener aplikasi tetap membawa
payload mentahnya. Tidak diperlukan migrasi skema.

Event dikirim setelah commit, sehingga listener melihat pembayaran yang
sudah tersimpan. Event hanya dikirim sekali dan tidak disimpan: bila proses
berakhir di antara commit dan listener Anda, bila jawaban database atas commit
hilang, atau bila listener gagal, pembayarannya `paid` dan tidak ada notifikasi
yang membawa event itu lagi. Buat job terjadwal, misalnya setiap jam, yang mencari
pembayaran di `payment_transactions` yang `paid` sementara order-nya belum, lalu
melakukan hal yang sama dengan listener:

<!-- include: packages/daravel_payments/test/guide_examples_test.dart#payments-listeners -->
```dart
// bootstrap/app.dart: .withEvents(paymentListeners)
void paymentListeners(EventDispatcher events) {
  events
    ..listen<PaymentPaid>((paid) async {
      await Order.where(Order.cols.number.eq(paid.payment.orderId))
          .update({'status': 'paid'});
    })
    ..listen<PaymentAmountMismatch>(
      (e) =>
          Log.error('Amount mismatch', context: {'order': e.payment.orderId}),
    );
}
```
<!-- /include -->

Notifikasi untuk order yang belum tersimpan (`unknownOrder`) dijawab 409:
Stripe, Midtrans, dan Xendit hanya mengirim ulang notifikasi sesudah
jawaban non-2xx, sehingga notifikasi itu diterapkan begitu order-nya ada.
Pada akun gateway yang dipakai bersama sistem lain, notifikasi untuk
order sistem itu lalu dikirim ulang sampai gateway menyerah dan tampil
gagal di dasbornya; gunakan `withPayments(unknownOrderStatus: 200)` untuk
menjawabnya 200 seperti sebelumnya. Pada semua kasus lain jawabannya 200
(`applied`, `duplicate`, `unchanged`, `ignored`, `amountMismatch`).
Notifikasi `amountMismatch` yang dikirim ulang diperiksa lagi dan mengirim
`PaymentAmountMismatch` lagi, jadi listener-nya sebaiknya idempoten. Order
yang dibayar dua kali dijawab `unchanged`.

Notifikasi dari gateway yang kuncinya belum lengkap di `.env` dijawab 503,
yang dikirim ulang oleh gateway (Midtrans empat kali), dan log menyebut
setelan yang belum ada: `The stripe gateway needs STRIPE_WEBHOOK_SECRET in
.env.`

## Rekonsiliasi
<!-- sha256:915b292fd9b2 -->

Notifikasi bisa saja hilang. `dartisan payment:check ORDER-42` menanyakan
status pembayaran ke gateway lalu menerapkannya dengan cara yang sama.

Midtrans baru membuat transaksi setelah pelanggan memilih metode pembayaran di
halaman Snap. Tentang pelanggan yang pergi sebelum itu Midtrans tidak tahu apa pun:
tidak ada notifikasi, `payment:check` tidak menemukan perubahan, dan pembayarannya
tetap `pending`. `PaymentExpired` tidak akan datang, jadi kembalikan stoknya
sendiri, tetapi baru setelah tidak ada lagi yang bisa membayar: lama halaman itu
bisa dibayar adalah pengaturan akun Midtrans Anda, dan metode yang dipilih pada
menit terakhir masih punya batas waktunya sendiri setelah itu. Pembayaran bisa juga
`pending` karena sebab lain, misalnya notifikasi yang hilang: jalankan dulu
`payment:check` untuk order itu. Bila akhirnya tetap dibayar, `PaymentPaid` datang
untuk order yang sudah Anda akhiri: periksa order itu di listener-nya, dan
kembalikan uang untuk yang tidak bisa Anda kirim.

Dengan Midtrans, order dicari lewat id-nya dan, bila Midtrans tidak
mengenalnya, lewat referensi yang tersimpan: untuk order Snap yang belum
pernah menerima notifikasi, referensi itu adalah token Snap, yang berarti
satu panggilan tambahan yang dijawab 404. Id event Midtrans hasil
rekonsiliasi adalah `status:<order>:<transaction>:<status>[:<fraud_status>]`,
paling banyak 255 karakter, sehingga id order boleh 238 karakter bila
Midtrans tidak mengenal order-nya, 200 dengan id transaksi 36 karakter dan
`settlement`, dan 193 bila diikuti status fraud.
Tambahkan `...paymentCommands` dari `package:daravel_payments/commands.dart`
ke `bootstrap/commands.dart`.

`dartisan payment:check --starting` memeriksa setiap pembayaran yang dimulai
lebih dari 15 menit lalu dan belum mendapat jawaban gateway: jalankan setiap jam
lewat cron atau schedule. Pembayaran yang dikenal gateway lewat id order-nya
langsung diperbarui. Selebihnya tetap `pending` selama 25 jam, yaitu selama
halamannya masih mungkin dibayar, lalu menjadi `failed` dengan event
`PaymentFailed`, kecuali gateway lain punya pembayaran untuk order itu; bila ternyata tetap dibayar, notifikasinya menjadikannya
`paid`. Stripe hanya bisa mencari sesi lewat id sesi itu sendiri, jadi di sana
pembayaran tanpa jawaban hanya diperbarui oleh notifikasinya.

## Testing
<!-- sha256:c7b7e6199632 -->

<!-- include: packages/daravel_payments/test/guide_examples_test.dart#payments-testing -->
```dart
final fake = Payment.fake();
(await client.post('/checkout', json: {'order_id': 42})).assertOk();
fake.assertCreated((request) => request.amount == 150000);

// What the application does once paid:
await Payment.manager.apply(
  fake.named('midtrans').event('ORDER-42', PaymentStatus.paid),
);
```
<!-- /include -->

Di sini `client` adalah `TestClient` untuk user yang sudah login:
`/checkout` menjawab 401 kepada tamu.

Tes paket ini sendiri memeriksa signature terhadap nilai yang dihitung
dengan `sha512sum` dan `openssl`, dan berjalan terhadap sandbox Midtrans
bila `MIDTRANS_SERVER_KEY` berisi key sandbox (`dart test --tags integration`).

Tes yang mengirim bentuk webhook Midtrans harus menyediakan fake
`api.sandbox.midtrans.com/v2/*/status` selain pembuatan checkout Snap.
Fake tersebut mengembalikan order yang diminta, id transaksi, status,
kode, dan jumlah. Gunakan `Payment.fake()` untuk menguji perilaku aplikasi saja.
