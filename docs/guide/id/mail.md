<!-- source: mail.md -->
<!-- sha256:25c0e156754b -->
# Mail dan notifikasi

`Mail` mengirim email lewat SMTP (atau transport lain) dan `Notifications`
mengirim notifikasi ke beberapa channel sekaligus: mail, database, atau
channel buatan Anda. Keduanya membaca pengaturan Laravel, dan notifikasi
yang disimpan memakai tabel `notifications` dari Laravel, sehingga aplikasi
Laravel di database yang sama juga bisa menampilkannya.

## Konfigurasi
<!-- sha256:765902c1ce74 -->

Key-nya sama dengan `config/mail.php` di Laravel 12:

```dotenv
MAIL_MAILER=smtp              # smtp, log (default), array, atau transport Anda sendiri
MAIL_SCHEME=smtp              # smtp (STARTTLS bila ditawarkan) atau smtps (TLS, dengan MAIL_PORT=465)
MAIL_HOST=smtp.example.com
MAIL_PORT=587
MAIL_USERNAME=postmaster@example.com
MAIL_PASSWORD=secret
MAIL_FROM_ADDRESS=hello@example.com
MAIL_FROM_NAME="${APP_NAME}"
```

- `log` menulis setiap pesan, lengkap dengan MIME-nya, ke log alih-alih
  mengirimnya. Seperti di Laravel, ini default-nya, jadi tidak ada yang
  terkirim secara tidak sengaja.
- `array` menyimpan pesan di memori. Ini default saat `APP_ENV=testing`.
- `MAIL_ENCRYPTION` dari file `.env` Laravel 10 juga dibaca: `ssl` berarti
  smtps, dan `tls` mewajibkan STARTTLS. `MAIL_EHLO_DOMAIN` menetapkan nama
  EHLO (host dari `APP_URL` secara default) dan `MAIL_TIMEOUT` batas waktu
  setiap langkah SMTP (30s).
- `MAIL_SCHEME` mengenal `smtp` dan `smtps`. Nilai lain, misalnya `tls`,
  dianggap `smtp`: mail terkirim tanpa TLS bila server tidak menawarkannya.
  Peringatan saat boot dan di `dartisan doctor` menyebutkannya, juga untuk
  `MAIL_ENCRYPTION` selain `ssl` dan `tls`.

SMTP sudah tertanam (Dart murni): EHLO, STARTTLS, `AUTH PLAIN`/`LOGIN`,
satu koneksi per pesan. Seperti di Laravel, login hanya dilakukan kalau
server menawarkan `AUTH`; server yang tidak menawarkannya menerima pesan
tanpa login, juga saat `MAIL_USERNAME` diisi, dan server yang
mewajibkannya menolak pesan itu. Untuk API HTTP milik penyedia layanan,
daftarkan sebuah transport:

```dart
.withMailTransport('postmark', (config) => PostmarkTransport(apiKey))
```

Transport mengimplementasikan dua method `MailTransport`:
`send(MailMessage message, String mime)`, dan `close()`, yang dijalankan
saat aplikasi berhenti. Pesannya berisi penerima dan bagian-bagiannya, dan
`mime` adalah teks RFC 5322 yang sudah dirender.

## Mailable
<!-- sha256:a72d59090654 -->

<!-- dartisan make:mail OrderShipped -->
```dart
final class OrderShipped extends Mailable {
  OrderShipped(this.order);
  final Order order;

  @override
  Envelope envelope() => Envelope(
    subject: 'Order ${order.id} shipped',
    replyTo: [MailAddress('support@example.com', 'Support')],
  );

  @override
  MailContent content() => MailContent(
    html: '<p>Your order <b>${escapeHtml(order.number)}</b> is on its way.</p>',
    text: 'Your order ${order.number} is on its way.',
  );

  @override
  List<MailAttachment> attachments() => [
    MailAttachment.file(
      'storage/app/invoices/${order.id}.pdf',
      as: 'invoice.pdf',
    ),
  ];
}
```

`dartisan make:mail OrderShipped` menulisnya di `lib/app/mail/`. Escape
nilai yang Anda masukkan ke HTML dengan `escapeHtml`. Sertakan bagian teks
selain HTML bila bisa, karena aplikasi email dan filter spam lebih menyukai
pesan yang punya keduanya.

Gambar yang ditampilkan HTML disematkan dengan `embed`, yaitu
`$message->embed()` di Laravel: dipanggil di `content`, ia memasukkan filenya
ke dalam pesan dan memberikan alamat `cid:` untuk `src`, baik di `html` maupun
di `markdown`.

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#mail-embed -->
```dart
@override
MailContent content() {
  final logo = embed(MailAttachment.file('public/images/logo.png'));
  return MailContent(html: '<img src="$logo" alt="Example Ltd">');
}
```
<!-- /include -->

```dart
await Mail.to(user).send(OrderShipped(order));
await Mail.to('Ops <ops@example.com>')
    .cc(['a@example.com'])
    .bcc(auditor)
    .send(report);
```

Penerima bisa berupa alamat, string `Name <address>`, model dengan atribut
`email` (dan `name`), atau list dari semua itu. Pengirimnya adalah `from` di
envelope, atau `MAIL_FROM_ADDRESS` / `MAIL_FROM_NAME`. Mailable yang dikirim ke
satu penerima lalu ke penerima lain, misalnya dalam loop, sampai ke masing-masing
saja; di Laravel penerimanya menumpuk, jadi mailable harus dibuat baru untuk tiap
penerima.

Pesannya berupa MIME standar: teks dan HTML sebagai
`multipart/alternative`, HTML beserta file yang disematkannya sebagai
`multipart/related`, body quoted-printable, lampiran base64, dan encoding
RFC 2047 / 2231 untuk subjek, nama, dan nama file non-ASCII. Penerima Bcc
menerima pesan tanpa tercantum di dalamnya. Subjek, nama, alamat, dan header
yang mengandung pemisah baris, dan alamat dengan karakter kontrol apa pun,
ditolak dengan `ArgumentError`, karena tanpa itu input user di sebuah header bisa dipakai untuk menambahkan penerima.

### Markdown mail dan tema
<!-- sha256:3d7069e8eb49 -->

`MailContent(markdown: ...)` adalah mailable markdown ala Laravel: markdown
menjadi bagian HTML di dalam tema mail (header dengan `APP_NAME`, kartu
putih, footer), sekaligus menjadi bagian teks kecuali `text:` diberikan.
Komponen Laravel ditulis seperti di Blade, atau dengan `mailButton` dan
`mailPanel`, yang meng-escape apa yang diberikan. Di dalam `mailPanel`
markdown tetap berlaku (`**tebal**`, juga link dan gambar), dan HTML
ditampilkan apa adanya sebagai teks; untuk HTML atau tombol di dalam panel,
tulis tag `<x-mail::panel>` seperti di bawah dan escape sendiri teks dari orang
lain. Seperti di Laravel, link atau gambar markdown ke `javascript:`,
`vbscript:`, `file:`, atau `data:` (kecuali gambar PNG, GIF, JPEG, atau WebP)
tidak mendapat alamat:

```dart
@override
MailContent content() => MailContent(
  markdown:
      '''
# Order ${escapeHtml(order.number)} shipped

It is on its way.

${mailButton('Track your order', order.trackingUrl, color: 'success')}

<x-mail::panel>
Delivery **tomorrow** between 9 and 12.
</x-mail::panel>

Thanks,<br>
${escapeHtml(appName)}
''',
);
```

Temanya adalah tema default Laravel 12 (`default.css`), dengan style-nya
di-inline ke setiap elemen seperti yang dilakukan Laravel sebelum mengirim,
karena banyak aplikasi email mengabaikan `<style>`. Button menerima
`primary`, `success`, atau `error`. Ubah warna, logo, atau footer sekali
untuk semua mail:

```dart
Application.configure(basePath: '.')
    .withMailTheme(
      (theme) => theme.copyWith(
        primary: '#4f46e5',
        logoUrl: 'https://example.com/logo.png',
      ),
    )
```

Escape nilai yang Anda masukkan ke markdown dengan `escapeHtml`, seperti
`{{ }}` di Blade; sintaks markdown di dalamnya tetap berlaku, seperti di
Laravel.

## Notifikasi
<!-- sha256:4f31f2c6b923 -->

<!-- dartisan make:notification InvoicePaid -->
```dart
final class InvoicePaid extends Notification {
  const InvoicePaid(this.invoice);
  final Invoice invoice;

  @override
  List<String> via(Object notifiable) => ['mail', 'database'];

  @override
  NotificationMail toMail(Object notifiable) => NotificationMail()
      .subject('Invoice paid')
      .line('We received your payment of ${invoice.total}.')
      .action('View invoice', 'https://example.com/invoices/${invoice.id}')
      .line('Thank you!');

  @override
  Map<String, Object?> toDatabase(Object notifiable) => {
    'invoice_id': invoice.id,
    'total': invoice.total,
  };
}

final paid = InvoicePaid(invoice);
await user.notify(paid); // model apa pun
await Notifications.send(admins, paid); // sebuah list
await Notifications.route('mail', 'billing@example.com').notify(paid);
```

`NotificationMail` adalah `MailMessage` notifikasi dari Laravel. Isinya
salam pembuka ("Hello!", atau "Whoops!" setelah `.error()`), baris-baris
teks, tombol opsional, dan salam penutup ("Regards," dan `APP_NAME`),
dirender di tema mail dari markdown yang sama dengan template
`notifications::email` Laravel, lengkap dengan subcopy "If you're having
trouble clicking..." di bawah tombol, dan sebagai teks. Subjek default-nya
nama kelas yang dipecah menjadi kata (`Invoice Paid`). `toMail` juga boleh mengembalikan `Mailable`.
Facade-nya bernama `Notifications` karena `Notification` adalah kelas
dasarnya.

| Channel | Mengirim | Penerima |
| :-- | :-- | :-- |
| `mail` | `toMail` | `email` dan `name` milik model, atau alamat dari `Notifications.route('mail', ...)` |
| `database` | `toDatabase` (atau `toArray`) ke `notifications` | sebuah model |
| `broadcast` | `toBroadcast` (atau `toArray`) sebagai event Laravel, melalui `BROADCAST_CONNECTION` ([Broadcasting](broadcasting.md)) | channel private milik model, atau `Notifications.route('broadcast', 'channel')` |
| buatan Anda | `withNotificationChannel('sms', SmsChannel())` | `routeNotificationFor('sms', ...)` |

Model menentukan rutenya sendiri dengan mengimplementasikan
`RoutesNotifications`:

```dart
final class User extends Model implements RoutesNotifications {
  // ...
  @override
  Object? routeNotificationFor(String channel, Notification n) =>
      channel == 'sms' ? this['phone'] : null; // null: pakai default
}
```

### Tabel notifications
<!-- sha256:83e8c33c5f96 -->

Tambahkan `CreateNotificationsTable()` ke `bootstrap/migrations.dart`. Ini
tabel yang dibuat `make:notifications-table` di Laravel (`id` UUID, `type`,
`notifiable_type`/`notifiable_id`, `data`, `read_at`, timestamp), dan hanya
dibuat bila belum ada, jadi database yang sudah dimigrasi Laravel bisa
dipakai apa adanya. Rollback menghapusnya hanya bila kosong: tabel yang berisi
baris dibiarkan, sebab baris itu bisa milik Laravel, dan keluarannya menyebut
perintah untuk menghapusnya. PostgreSQL mengunci tabel sebelum memeriksanya; di
MySQL dan MariaDB, dan di koneksi PostgreSQL dengan `REPEATABLE READ` atau lebih
tinggi, hentikan aplikasinya dulu, sebab baris yang ditulis di antara
pemeriksaan dan penghapusan ikut terhapus. Baris ditulis seperti Laravel
menulisnya:

- `type` adalah `App\Notifications\InvoicePaid` (timpa `databaseType`);
- `notifiable_id` adalah kolom bilangan bulat, seperti di migrasi Laravel. Bila
  key modelnya berupa teks (UUID, ULID, `0007`), ubah dulu menjadi teks lewat
  migrasi, supaya `0007` tidak membaca kiriman untuk `7`:
  `table.string('notifiable_id', length: 36).change()`;
- `notifiable_type` adalah alias model di `Relation.morphMap`, atau bila tidak
  ada, `morphClass`-nya (`App\Models\User`);
- `data` berupa JSON;
- setiap penerima mendapat UUID-nya sendiri.

```dart
// terbaru lebih dulu
final unread = await user.notifications(unreadOnly: true);
// atau semuanya: markAsRead(user)
await Notifications.markAsRead(user, [unread.first.id]);
final count = await Notifications.unreadCount(user);
```

### Broadcast
<!-- sha256:1c12a2ff1570 -->

Channel `broadcast` mengirim event `BroadcastNotificationCreated` dari
Laravel melalui `BROADCAST_CONNECTION` ([Broadcasting](broadcasting.md)):
di channel private milik notifiable, `private-App.Models.User.1`
(`morphClass` dengan titik, lalu key-nya), dengan

```json
{"invoice_id": 7, "total": 120000, "id": "<uuid>", "type": "App\\Notifications\\InvoicePaid"}
```

dari `toBroadcast`, atau `toArray` (seperti di Laravel, `toDatabase` tidak
dipakai), dan `id` yang sama dengan baris notifikasi di database. Laravel
Echo menerimanya seperti di Laravel:

```js
Echo.private(`App.Models.User.${userId}`).notification((notification) => {
  console.log(notification.type, notification.total);
});
```

`broadcastOn`, `broadcastAs`, dan `broadcastType` mengubah channel, nama
event, dan type-nya; `Notifications.route('broadcast', 'channel')` mengirim
ke sebuah channel tanpa model.

## Queue
<!-- sha256:8795c17830de -->

Mengirim lewat SMTP butuh bolak-balik ke server lain. Masukkan pesan ke
queue agar request tidak perlu menunggunya:

```dart
await Mail.to(user).queue(OrderShipped(order));
await Mail.to(user).later(10.minutes, Reminder(order));

// Atau jadikan kelasnya sendiri masuk queue, seperti ShouldQueue di Laravel:
final class OrderShipped extends Mailable with ShouldQueue {
  @override
  String? get queue => 'mail'; // opsional; juga connection dan delay
  // ...
}
await Mail.to(user).send(OrderShipped(order)); // di-queue; hasilnya null
```

`queue` dan `later` juga mengikuti `queue`, `connection`, dan `delay` milik
kelas itu, kecuali pemanggilannya menyebut sendiri: `queue(mail, queue: 'high')`.

Notifikasi memakai mixin yang sama:
`final class InvoicePaid extends Notification with ShouldQueue`.

- Channel `mail` memasukkan mail yang sudah dirender ke queue, `broadcast`
  event-nya.
- Channel `database` memasukkan baris yang akan di-insert ke queue. Id dan
  timestamp-nya adalah saat notifikasi dikirim.
- Channel buatan sendiri bisa mengimplementasikan
  `QueueableNotificationChannel`: `prepare` berjalan saat notifikasi dikirim
  dan mengembalikan JSON, dan `deliver` menerima JSON itu kembali di worker.
- Channel yang tidak mengimplementasikannya langsung mengirim.

Pekerjaan di queue berjalan di job milik framework sendiri (`daravel:mail`,
`daravel:notification`), jadi tidak ada yang perlu ditambahkan ke
`bootstrap/jobs.dart`. `dartisan queue:work` mengirimnya, dengan
`--queue=default,mail` untuk `queue` bernama `mail` seperti di atas. Dengan
`QUEUE_CONNECTION=sync`, yaitu default-nya, request itu sendiri yang langsung
mengirimnya. Job mail dicoba 3 kali, dengan jeda 10 detik lalu 1 menit di
antara percobaan.

Di dalam `DB.transaction`, job di-push saat transaksi di-commit dan dibuang
bila di-rollback (`QUEUE_AFTER_COMMIT`, aktif secara default), jadi pesanan
yang di-rollback tidak mengirim mail "pesanan dikonfirmasi".

Satu perbedaan dengan Laravel: pesan dirender saat dimasukkan ke queue,
bukan di worker. Laravel men-serialize mailable beserta model-modelnya dan
merendernya belakangan. Daravel tidak punya reflection untuk membangun ulang
objek sembarang, jadi job membawa pesan yang sudah jadi, termasuk
lampirannya. Mail menampilkan data seperti saat dimasukkan ke queue, yang
biasanya memang diinginkan, dan worker tidak butuh apa pun selain pengaturan
mail.

## Testing
<!-- sha256:249260815a94 -->

```dart
final mail = Mail.fake();
await client.post('/register', json: {'email': 'teo@example.com'});
mail.assertSent<WelcomeMail>((m) => m.hasTo('teo@example.com'));
mail.assertNotSent<OrderShipped>();
mail.assertQueued<OrderShipped>((m) => m.hasTo('teo@example.com'));
// hanya yang terkirim; assertNothingOutgoing() mengecek keduanya
mail.assertNothingSent();

final notifications = Notifications.fake();
await order.ship();
notifications.assertSentTo<InvoicePaid>(
  user,
  (_, channels) => channels.contains('mail'),
);
notifications.assertSentOnDemand<InvoicePaid>();
notifications.assertSentTimes<InvoicePaid>(1);
```

`Mail.restore()` dan `Notifications.restore()` membatalkan fake-nya. Tanpa
fake pun test tidak mengirim apa-apa: `APP_ENV=testing` memakai transport
`array`, yang `messages`-nya menyimpan apa yang dikirim.

## Padanan Laravel
<!-- sha256:cfd10e74e2db -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `class OrderShipped extends Mailable (envelope, content, attachments)` | `final class OrderShipped extends Mailable` | `Mailable.envelope` |  |
| `MAIL_MAILER=smtp / log / array` | `MAIL_MAILER=smtp / log / array` | `SmtpTransport` | Key yang sama dengan config/mail.php; MAIL_ENCRYPTION dari Laravel 10 juga dibaca. |
| `via() => ['broadcast'] (BroadcastNotificationCreated)` | `via() => ['broadcast']` | `BroadcastChannel` | Event, data, dan channel yang sama (private-App.Models.User.1): `.notification()` dari Echo menerimanya. |
