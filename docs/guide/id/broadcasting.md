<!-- source: broadcasting.md -->
<!-- sha256:13389ee7fc0d -->
# Broadcasting

Daravel berbicara dengan protokol Pusher, seperti Laravel Reverb, di port
yang sama dengan HTTP-nya. Laravel Echo terhubung ke sana tanpa perubahan,
Laravel bisa mem-broadcast lewat Daravel, dan Daravel bisa mem-broadcast
lewat Reverb (atau Pusher Channels). Satu `.env` dipakai kedua framework:
key-nya sama dengan Laravel.

## Melayani Echo
<!-- sha256:1e1b2ea2963c -->

```dotenv
REVERB_APP_ID=my-app
REVERB_APP_KEY=my-key            # publik: Echo terhubung dengannya
REVERB_APP_SECRET=my-secret      # menandatangani otorisasi channel dan request API
```

<!-- include: packages/daravel/test/docs/security_examples_test.dart#broadcast-channels -->
```dart
// routes/channels.dart
void channelRoutes(ChannelRegistry channels) {
  channels.channel(
    'App.Models.User.{id}',
    (user, params) => '${user.authIdentifier}' == params['id'],
  );
  channels.channel('orders.{orderId}', (user, params) async {
    final {'orderId': orderId} = params;
    final order = await Order.find(int.parse(orderId));
    return order?.userId == user.authIdentifier;
  });
  channels.channel(
    'chat.{room}',
    (user, _) => user is User ? {'id': user.id, 'name': user.name} : false,
  );
}
```
<!-- /include -->

`channelRoutes`, yang dilayani `.withBroadcasting(channels: channelRoutes)`
di `bootstrap/app.dart`, adalah `routes/channels.php` milik Laravel: pola
tanpa prefix `private-` atau `presence-`, `{placeholder}` yang cocok sampai
titik berikutnya dan tiba sebagai string
(`final {'orderId': orderId} = params;` adalah
`['orderId' => $orderId] = $params;` di PHP), dan callback yang
mengembalikan `false` untuk menolak, `true` untuk channel private, atau data
publik user untuk channel presence. Seperti di Laravel, jawaban kosong
(`null`, `0`, `'0'`, atau teks, list, atau map kosong) tidak menerima siapa
pun: pola berikutnya yang cocok yang ditanya. `Set` kosong, atau hasil
`where` tanpa yang cocok, di sini dihitung sebagai list kosong; di Laravel,
`Collection` kosong tetap menerima. Data itu boleh berisi tanggal, enum, dan
`Set`. Nilai yang tidak punya bentuk JSON menjadi `500`, dan log menyebut
channel serta tipe nilainya. Route-nya:

| Route | Kegunaan |
| :-- | :-- |
| `GET /app/{key}` | Endpoint WebSocket tempat Echo terhubung (protokol Pusher 7) |
| `POST /broadcasting/auth` | Menandatangani channel private dan presence, di belakang `authMiddleware` (`['auth']` secara default) |
| `POST /apps/{id}/events`, `/apps/{id}/batch_events` | Penerbitan event, untuk Laravel dan client HTTP Pusher lain; dengan `info` (`user_count,subscription_count`) jawabannya memuat jumlah di channel-channel itu |
| `GET /apps/{id}/channels`, `/channels/{channel}`, `/channels/{channel}/users` | Informasi channel, dengan `info=user_count,subscription_count` beserta jumlahnya |
| `GET /apps/{id}/connections` | Jumlah koneksi yang mengikuti suatu channel |
| `POST /apps/{id}/users/{userId}/terminate_connections` | Menutup koneksi pengguna yang berada di channel presence, di semua server; server yang saat itu terputus dari Redis, atau dari database selama lebih dari semenit bila database yang menjadi relay, tidak mendengarnya. Client akan tersambung lagi dan diotorisasi ulang, seperti di Reverb, jadi tolak dulu pengguna itu di `/broadcasting/auth` |

Front end-nya sama dengan Laravel:

```js
import Echo from 'laravel-echo';
import Pusher from 'pusher-js';

window.Echo = new Echo({
  broadcaster: 'reverb',
  key: import.meta.env.VITE_REVERB_APP_KEY,
  wsHost: 'api.example.com',
  wsPort: 443,
  forceTLS: true,
  enabledTransports: ['ws', 'wss'],
  authEndpoint: 'https://api.example.com/broadcasting/auth',
  auth: { headers: { Authorization: `Bearer ${token}` } },
  Pusher,
});

Echo.private(`orders.${orderId}`).listen('OrderShipped', (e) => { /* ... */ });
Echo.join(`chat.${room}`).here(users).joining(user).leaving(user);
Echo.private(`App.Models.User.${userId}`).notification((n) => { /* ... */ });
```

Koneksi, langganan, dan anggota presence dibagi oleh semua worker isolate
melalui coordinator, sehingga `APP_ISOLATES=4` berperilaku seperti satu
server. Beberapa server (mesin, atau proses di belakang load balancer)
berbagi semua itu melalui database, seperti Reverb berbagi melalui Redis;
lihat [Beberapa server](#beberapa-server).

### Tanpa langkah build (htmx, Alpine)
<!-- sha256:e78bf98bfee3 -->

Halaman yang dirender Daravel dengan htmx atau Alpine.js tidak punya bundler
untuk meng-`import` Echo. Halaman seperti itu memuat build browser lewat tag
script, dari CDN dengan versi yang dipatok atau disalin ke `public/`.
Halaman itu mengotorisasi channel dengan cookie session dan token CSRF, lalu
mengubah event menjadi request htmx.

`/broadcasting/auth` secara default menjalankan `['auth']`, yaitu guard
default (`AUTH_GUARD`, `token`), yang cocok untuk bearer token. Halaman yang
login dengan [session](sessions.md) memerlukan session, pemeriksaan CSRF,
dan guard session di sana, seperti yang diberikan `Broadcast::routes()`
milik Laravel dengan middleware `web`-nya:

```dart
.withBroadcasting(
  channels: channelRoutes,
  authMiddleware: ['web', 'auth:web'],
)
```

`auth:web` juga menjadikan `web` guard untuk request itu, sehingga callback
channel dan `Auth.id()` melihat user dari session (`auth` biasa juga begitu
dengan `AUTH_GUARD=web`).

Layout ([Respons](responses.md#layout-dan-komponen)) menaruh key aplikasi,
token CSRF, dan id user di tag meta, lalu memuat script secara berurutan:
Pusher, Echo, `echo.js` milik halaman, lalu htmx dan Alpine. Hash
`integrity` adalah milik versi yang disebut, dan berubah bersama versinya:

<!-- include: packages/daravel_session/test/echo_no_build_test.dart#echo-layout -->
```dart
const String cdn = 'https://cdn.jsdelivr.net/npm';

/// What `echo.js` reads: the public key of the application, the CSRF token
/// of the session and the user's id. For the layout's `head`.
Future<List<Object?>> echoMeta(Request request) async => [
  meta(name: 'reverb-key', content: env('REVERB_APP_KEY')),
  meta(name: 'csrf-token', content: request.session.token),
  meta(name: 'user-id', content: '${await Auth.id()}'),
];

/// The scripts, after the page's content, in this order: Echo needs
/// `window.Pusher`, `echo.js` needs both, and Alpine starts once
/// `window.Echo` is there.
List<Object?> echoScripts() => [
  script(
    src: '$cdn/pusher-js@8.6.0/dist/web/pusher.min.js',
    integrity: 'sha384-yz6oLe92Sren05O3WPhu8DK05E9PEkh7kTQJ819acmwKwcCMwJXGu9Kta5wYhfaJ',
    crossorigin: 'anonymous',
  ),
  script(
    src: '$cdn/laravel-echo@2.6.3/dist/echo.iife.js',
    integrity: 'sha384-vcnRnwaK69JM9Rnaqb99zix6y3Do2m7sQtvqCWlS1Ky6CukP9rmdEYMmhLhRHDvt',
    crossorigin: 'anonymous',
  ),
  // public/js/echo.js, served by withStatic('public', prefix: '/assets').
  script(src: asset('js/echo.js')),
  script(
    src: '$cdn/htmx.org@2.0.11/dist/htmx.min.js',
    integrity: 'sha384-2OatzQy1H+Zd/IIrjr1TcuDGqLXeHhbooAyJY1KdQMKnr4LZ22k31GBLdYKHmVjg',
    crossorigin: 'anonymous',
  ),
  script(
    src: '$cdn/alpinejs@3.17.6/dist/cdn.min.js',
    defer: true,
    integrity: 'sha384-xIMl+lkjsDN8G/RIDBscY4bn6EwDgUiYfxXAt02gtaARqjJCvekwd9j1fMnY6n5x',
    crossorigin: 'anonymous',
  ),
];
```
<!-- /include -->

`public/js/echo.js`, yang disajikan dengan
`withStatic('public', prefix: '/assets')` ([File statis](responses.md#file-statis)),
terhubung ke host yang menyajikan halaman itu:

```js
const meta = (name) => document.querySelector(`meta[name="${name}"]`).content;
const secure = location.protocol === 'https:';

// Build browser laravel-echo adalah objek modul: class-nya adalah default
// export-nya.
window.Echo = new Echo.default({
  broadcaster: 'reverb',
  key: meta('reverb-key'),
  wsHost: location.hostname,
  wsPort: Number(location.port) || 80,
  wssPort: Number(location.port) || 443,
  forceTLS: secure,
  enabledTransports: ['ws', 'wss'],
  // Cookie session ikut terkirim; token-nya lolos pemeriksaan CSRF.
  authEndpoint: '/broadcasting/auth',
  auth: { headers: { 'X-CSRF-TOKEN': meta('csrf-token') } },
});

// Echo menambahkan X-Socket-ID ke request axios, jQuery, dan Turbo, bukan
// ke request htmx: toOthers() memerlukannya di request yang mem-broadcast.
document.addEventListener('htmx:configRequest', (event) => {
  event.detail.headers['X-Socket-ID'] = Echo.socketId();
});

// Channel private: saat ada event, htmx mengambil baris yang disebutnya,
// dan respons menukar dirinya sendiri ke tempatnya (hx-swap-oob).
Echo.private(`inbox.${meta('user-id')}`).listen('MessageReceived', (e) => {
  htmx.ajax('GET', `/inbox/conversations/${e.conversationId}/row`, {
    swap: 'none',
  });
});
```

`new Echo(...)` gagal di sini: `echo.iife.js` milik `laravel-echo` adalah
objek modul, jadi class-nya adalah `Echo.default`. Echo menemukan Pusher
sebagai `window.Pusher`. Echo menambahkan `X-Socket-ID` ke request axios,
jQuery, dan Turbo, tetapi tidak ke request htmx, jadi listener
`htmx:configRequest` yang menambahkannya, dan `toOthers()` lalu tidak
menyertakan tab yang mengirim request. Channel presence cocok untuk Alpine,
yang menyimpan anggotanya di state-nya:

```html
<ul x-data="{ users: [] }"
    x-init="Echo.join('lobby')
      .here((list) => users = list)
      .joining((user) => users.push(user))
      .leaving((user) => users = users.filter((u) => u.id !== user.id))">
  <template x-for="user in users" :key="user.id">
    <li x-text="user.name"></li>
  </template>
</ul>
```

Di server, channel mengotorisasi user dari session. Event hanya membawa id
percakapan, dan barisnya diambil dari route tersendiri: query-nya memeriksa
user seperti halaman lain, dan tidak ada HTML yang melewati socket, yang
pesannya dibatasi Pusher sampai 10 KB. Karena `hx-swap-oob`, htmx mengganti
elemen dengan id itu di mana pun ia berada di halaman, apa pun `target`
request-nya:

<!-- include: packages/daravel_session/test/echo_no_build_test.dart#echo-server -->
```dart
// routes/channels.dart: the user's own inbox, and a presence channel.
void channelRoutes(ChannelRegistry channels) {
  channels.channel(
    'inbox.{userId}',
    (user, params) => '${user.authIdentifier}' == params['userId'],
  );
  channels.channel(
    'lobby',
    (user, _) => user is User ? {'id': user.id, 'name': user.name} : false,
  );
}

/// Broadcast when a message arrives: the id only, and the page asks for
/// the row.
final class MessageReceived with ShouldBroadcast {
  MessageReceived(this.conversation);
  final Conversation conversation;

  @override
  List<String> broadcastOn() => [
    Channels.private('inbox.${conversation.userId}'),
  ];

  @override
  Map<String, Object?> broadcastWith() => {'conversationId': conversation.id};
}

/// One row of the inbox. With [oob], htmx swaps it in wherever the row
/// with its id is, whatever the request's target.
Element conversationRow(Conversation conversation, {bool oob = false}) => tr(
  id: 'conv-${conversation.id}',
  attributes: {'hx-swap-oob': oob ? 'true' : null},
  [
    td([conversation.title]),
    td(classes: 'last', [conversation.lastMessage ?? '']),
  ],
);

/// The user's conversation [id], or a 404 for anyone else's.
Future<Conversation> ownConversation(Request request) async =>
    await Conversation.query()
        .where('user_id', await Auth.id())
        .where('id', request.param<int>('id'))
        .first() ??
    (throw const HttpException(404, 'Not Found'));

void webRoutes(Router router) {
  router.group((router) {
    router.get('/inbox', (request) async {
      final conversations = await Conversation.query()
          .where('user_id', await Auth.id())
          .orderBy('id')
          .get();
      return document(
        title: 'Inbox',
        head: await echoMeta(request),
        // htmx sends the token with its own requests too.
        bodyAttributes: {
          'hx-headers': jsonEncode({'X-CSRF-TOKEN': request.session.token}),
        },
        [
          table([
            tbody(id: 'inbox', [
              for (final conversation in conversations)
                conversationRow(conversation),
            ]),
          ]),
          // The presence list of the guide, the Alpine HTML above.
          raw(presenceList),
          ...echoScripts(),
        ],
      );
    });

    // What the event makes htmx fetch: the row, swapped in out of band.
    router.get(
      '/inbox/conversations/{id}/row',
      (request) async =>
          conversationRow(await ownConversation(request), oob: true),
    );

    // A new message: stored, then broadcast to the inbox of its user.
    router.post('/inbox/conversations/{id}/messages', (request) async {
      final conversation = await ownConversation(request);
      await conversation.update({
        'last_message': await request.input<String>('body'),
      });
      await Broadcast.event(MessageReceived(conversation).toOthers());
      return Response.noContent();
    });
  }, middleware: ['auth:web']);
}
```
<!-- /include -->

`packages/daravel_session/test/echo_no_build_test.dart` menyajikan halaman
ini, dengan `echo.js` di halaman bahasa Inggris persis seperti tertulis di
sana. Halaman ini juga dijalankan di Chromium headless dengan versi yang
disebut. Channel private diotorisasi lewat session dan token CSRF, dan
channel milik user lain ditolak. Sebuah event menukar baris itu masuk. Pesan
yang dikirim lewat htmx tidak kembali ke tab pengirimnya (`toOthers()`).
Daftar presence mengikuti user kedua yang bergabung lalu keluar.

## Mem-broadcast event
<!-- sha256:484c4c7260ab -->

<!-- include: packages/daravel/test/docs/security_examples_test.dart#broadcast-event -->
```dart
final class OrderShipped with ShouldBroadcast {
  OrderShipped(this.order);
  final Order order;

  @override
  List<String> broadcastOn() => [Channels.private('orders.${order.id}')];

  @override
  Map<String, Object?> broadcastWith() => {'id': order.id, 'status': 'shipped'};
}
```
<!-- /include -->

Dispatch sebagai event, atau broadcast tanpa event:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#broadcast-dispatch -->
```dart
// The listeners, then the broadcast:
await Event.dispatch(OrderShipped(order));
// Laravel's broadcast($event)->toOthers():
await Broadcast.event(OrderShipped(order).toOthers());
// An event without a class:
await Broadcast.send('price.updated', ['prices'], {'sku': 'A1', 'price': 12});
```
<!-- /include -->

- Nama channel memakai prefix Pusher, seperti yang ditulis `PrivateChannel`
  dan `PresenceChannel` di Laravel: `Channels.private('orders.7')` adalah
  `private-orders.7`, `Channels.presence('chat.1')` adalah
  `presence-chat.1`, dan `Channels.encrypted` menulis `private-encrypted-`.
- Nama event adalah `App\Events\<Class>` kecuali `broadcastAs` menentukan
  lain; itulah yang diharapkan `.listen('OrderShipped')` di Echo. Nama
  kustom didengarkan dengan titik di depan (`.listen('.shipped')`).
- Dart tidak punya reflection, jadi `broadcastWith` menentukan apa yang
  dikirim (Laravel mengirim property publik secara default).
  `broadcastWhen` bisa melewatinya.
- `toOthers()` membaca header `X-Socket-ID` dari Echo di request saat ini
  dan tidak mengirim ke tab browser itu.
- Broadcast terjadi saat event di-dispatch, bukan lewat queue
  (`ShouldBroadcastNow` di Laravel).
- Channel notifikasi `broadcast` mengirim `BroadcastNotificationCreated`
  dari Laravel di `private-App.Models.User.1`, yang diterima
  `.notification()` di Echo ([Mail dan notifikasi](mail.md#broadcast)).

## Tujuan event
<!-- sha256:9e2e138f7132 -->

`BROADCAST_CONNECTION` memilih tujuannya:

| Nilai | Event dikirim ke |
| :-- | :-- |
| `daravel` (default) | koneksi di server ini, di semua isolate |
| `reverb` | Laravel Reverb (atau Daravel lain) di `REVERB_HOST`, `REVERB_PORT`, `REVERB_SCHEME`, melalui API HTTP-nya |
| `pusher` | Pusher Channels: `PUSHER_APP_ID`, `PUSHER_APP_KEY`, `PUSHER_APP_SECRET`, `PUSHER_APP_CLUSTER` (atau `PUSHER_HOST`) |
| `log` | log |
| `null` | tidak ke mana pun |

Dengan `daravel`, broadcast bersifat usaha terbaik: bila coordinator
server tidak bisa menerimanya (ia menolak broadcast saat banjir, atau tidak
menjawab tepat waktu), request yang mengirimnya tidak gagal. Broadcast itu
dilepas, dicatat di log (warning paling banyak sekali per detik), dihitung
di `broadcast_shed_total{reason}`, dan dipancarkan sebagai event
`BroadcastShed` (berisi event, channel, dan alasannya), misalnya untuk
meminta klien di channel itu memuat ulang. Di dalam job yang dijalankan
worker, galatnya justru dilempar sehingga job di-retry: aplikasi yang
tidak boleh kehilangan event sebaiknya mengirimnya dari job di queue
sungguhan (job `sync` berjalan langsung di pemanggilnya dan tidak pernah
di-retry, jadi di sana broadcast-nya dilepas seperti pada request). Galat lain, dan koneksi
lainnya, berperilaku seperti sebelumnya.

Broadcast yang dilepas berarti "beri jeda atau buang". Kode yang memanggil
`Broadcaster.publish` sendiri dan menangkap `CoordinatorOverloaded` tidak
boleh langsung mengirim lagi di dalam loop. Penolakan yang diputuskan di
worker (buffer bulk penuh, coordinator jenuh) datang pada giliran event
loop berikutnya, bukan seketika, sehingga loop seperti itu tetap memberi
kesempatan pada timer dan socket isolate, tetapi tidak menghasilkan apa-apa.

Laravel mem-broadcast lewat Daravel dengan cara yang sama:
`BROADCAST_CONNECTION=reverb` dengan `REVERB_HOST` menunjuk ke server
Daravel, dan app id, key, serta secret yang sama. Daravel mengecek tanda
tangan request seperti Pusher, dan juga menolak request yang timestamp-nya
meleset lebih dari sepuluh menit, sehingga request yang tersadap tidak bisa
diputar ulang (Laravel Reverb 1.15 punya batas yang sama).

## Channel cache dan channel terenkripsi
<!-- sha256:cf0861eea482 -->

Channel yang namanya diawali `cache-` (atau `private-cache-`,
`presence-cache-`) menyimpan event terakhirnya selama 30 menit, seperti
Pusher Channels: client yang berlangganan belakangan langsung menerimanya
setelah `subscription_succeeded`, atau `pusher:cache_miss` bila belum ada.
Event yang dikirim selama ia berlangganan menyusul sesuai urutannya; event yang
dikirim tepat saat event terakhir dibaca bisa datang dua kali, sebagai event
terakhir dan sebagai event itu sendiri.

```dart
await Broadcast.send(
  'price.updated',
  ['cache-prices'],
  {'sku': 'A1', 'price': 13},
);
```

```js
Echo.channel('cache-prices').listen('.price.updated', (e) => { /* harga terakhir */ });
```

Channel `private-encrypted-` dienkripsi end-to-end, seperti di Pusher:
isi `REVERB_ENCRYPTION_MASTER_KEY_BASE64` (32 byte acak dalam base64:
`openssl rand -base64 32`) dan dengarkan dengan `Echo.encryptedPrivate`.
Kunci setiap channel diturunkan dari master key, `/broadcasting/auth`
memberikannya kepada client yang diizinkan channel itu, dan event disegel
dengan `secretbox` dari libsodium sebelum keluar dari aplikasi, sehingga
server WebSocket hanya meneruskan ciphertext. Client tidak bisa mengirim
whisper di channel ini.

```dart
await Broadcast.send(
  'secret',
  ['private-encrypted-orders.7'],
  {'code': '4821'},
);
```

```js
Echo.encryptedPrivate('orders.7').listen('.secret', (e) => { /* sudah didekripsi */ });
```

Kunci yang sama berlaku untuk `BROADCAST_CONNECTION=reverb`, dan untuk
`pusher` sebagai `PUSHER_ENCRYPTION_MASTER_KEY_BASE64`: Laravel (dengan `encryption_master_key_base64`) dan Daravel mengenkripsi
dengan cara yang sama.

## Beberapa server
<!-- sha256:86921ef20851 -->

```dotenv
REVERB_SCALING_ENABLED=true
# REVERB_SCALING_CONNECTION=pgsql   # koneksi selain koneksi default
```

Tambahkan `CreateBroadcastingTables()` ke `bootstrap/migrations.dart` lalu
jalankan `dartisan migrate`. Setelah itu setiap server menulis frame yang
dikirimnya ke `broadcast_messages`, dan setiap server membaca frame dari
server lain lalu meneruskannya ke client-nya sendiri, sehingga event yang
diterbitkan di satu server (lewat API HTTP, `Broadcast.send`, atau whisper)
sampai ke client yang terhubung ke server mana pun. Di PostgreSQL server
saling membangunkan dengan `NOTIFY`; di MySQL dan MariaDB server membaca
setiap `REVERB_SCALING_POLL` (`100ms`) selama ada frame yang mengalir, dan
melambat sampai sekali per detik saat tidak ada, sehingga isolate worker
yang menganggur tidak melakukan query sepuluh kali per detik masing-masing.
Event yang dikirim di dalam transaksi (`afterCommit: false`) sampai ke server
lain saat transaksi itu commit, paling lama semenit setelah event yang dikirim
sesudahnya. Sebuah event tetap ada di tabel sedikitnya semenit sejak bisa
dibaca, jadi server yang tidak membaca apa pun lebih lama dari itu (prosesnya
tersendat, database-nya tidak terjangkau) kehilangan event.
Aplikasi dari `REVERB_APPS`, dari tabel `reverb_apps`, dan dari
`withBroadcasting(apps:)` dibagi antarserver dengan cara yang sama
([Beberapa aplikasi](#beberapa-aplikasi)).

`CreateBroadcastingTables` membuat tabelnya di `REVERB_SCALING_CONNECTION`;
tabel `migrations` tetap di koneksi default. Di sana rollback hanya menghapus
tabel yang kosong. Tabel yang berisi baris dibiarkan, dan log menyebut nama
tabel, koneksinya, dan perintah untuk menghapusnya. Aplikasi yang menjalankan
migrasi ini sebelum memilih koneksi tersebut punya tabelnya di koneksi default
dan migrasinya sudah tercatat, sehingga `migrate` tidak mengerjakan apa pun,
dan log menyebut bahwa tabelnya tidak ada. Jalankan `delete from migrations
where migration = '0001_01_01_000003_create_broadcasting_tables'` di koneksi
default, lalu `dartisan migrate`. Tabel lama tetap ada sampai Anda
menghapusnya.

Event yang dikirim satu server ke sebuah channel, satu demi satu, sampai
dengan urutan itu di semua server. Antara event dari server yang berbeda tidak
ada urutan, dan Pusher Channels pun tidak menjanjikannya: server langsung
meneruskan event-nya sendiri ke client-nya dan baru sesaat kemudian membaca
event server lain, sehingga dua client bisa menerima dua event yang sama dengan
urutan terbalik. Bila urutan itu penting, kirimkan nomor atau keadaan lengkapnya
bersama event. Tentang user yang keluar di satu server dan bergabung di server
lain pada saat yang sama, client menerima keduanya dengan urutan itu lewat
Redis. Dengan database, dan di channel dengan
`REVERB_APP_MAX_PRESENCE_MEMBERS`, urutannya bisa terbalik sampai anggotanya
dibandingkan (lihat di bawah).

Anggota presence juga dibagi, berbeda dengan Reverb yang `here`-nya hanya
memuat anggota di server yang sama: `here`, `member_added` (sekali per
user, di server mana pun tab user itu berada), serta `channels`, `channel`,
dan `users` dari API HTTP menjawab untuk seluruh cluster, begitu pula event
terakhir sebuah channel cache. Setiap isolate worker di setiap server
mengirim heartbeat setiap sepuluh detik. Anggota dari isolate yang diam
selama 30 detik (karena crash) tidak dihitung lagi. Dalam dua menit server
lain menghapusnya, dan client di semua server menerima `member_removed` untuk
setiap user yang tidak punya koneksi lain; worker yang dijalankan ulang dengan
nama yang sama melakukan hal itu saat mulai. Setelah database atau Redis
sempat mati, tidak ada server yang menganggap server lain mati sebelum ia
sendiri mengirim heartbeat selama 30 detik. Koneksi yang subscribe lagi ke
channel yang sudah diikutinya tetap dihitung satu anggota.

Server yang diam bisa saja ternyata masih hidup: prosesnya tersendat, atau
database-nya tidak terjangkau. Bila server lain sudah menghapus anggotanya, ia
mengetahuinya pada heartbeat berikutnya, paling lama sepuluh detik setelah
pulih, lalu mencatat lagi anggota yang masih terhubung. Client di server lain
menerima `member_added` untuk mereka. Paling lama sepuluh detik kemudian mereka
juga menerimanya untuk user yang tadi diberitakan keluar karena koneksinya di
server yang diam itu tidak dihitung. Dengan cara yang sama anggota kembali
setelah Redis kehilangan datanya. Bila hanya sebagian yang hilang, misalnya
karena satu node Redis Cluster kehilangan datanya, server yang mencatat anggota
itu mengetahuinya saat membandingkan. Di cluster, join hanya bisa memeriksa
heartbeat server-nya dalam langkah yang sama bila `REDIS_PREFIX` memuat hash tag
(`{app}-`), yang menempatkan semua key aplikasi di satu node. Tanpa itu, server
yang mencatat anggota tepat setelah Redis kehilangan heartbeat-nya, lalu
dimatikan paksa sebelum mengirim yang berikutnya, meninggalkan anggota itu
sampai ada yang join ke channel tersebut atau menanyakan anggotanya.

`member_added` dan `member_removed` memberi tahu client apa yang berubah, dan
salah satunya bisa tidak pernah datang: server sempat kehilangan koneksinya ke
Redis, atau dimatikan paksa setelah mencatat seorang anggota di database tetapi
sebelum memberi tahu yang lain. Karena itu setiap isolate worker membandingkan
anggota channel presence yang diikuti client-nya dengan apa yang sudah
diberitahukannya kepada setiap client, setiap `REVERB_SCALING_RECONCILE` (`30s`,
`0` untuk tidak pernah) dan segera setelah koneksinya ke Redis pulih. Client
yang menampilkan sesuatu yang lain menerima `member_added` atau `member_removed`
yang belum diterimanya; client lain tidak menerima apa-apa. Isolate itu membaca
sampai 100 channel sekaligus, dengan sampai 10.000 anggota seluruhnya atau satu
channel yang lebih besar, untuk semua client-nya di channel itu, dan menyebar
pembacaannya sepanjang waktu tersebut; dengan lebih dari 3.000 channel seperti
itu, atau 300.000 anggota di dalamnya, satu putaran berlangsung lebih lama. Yang
dibandingkan adalah siapa yang hadir: `user_info` yang berubah tidak dikirim
lagi. Setelah Redis kehilangan datanya ia menunggu empat heartbeat, selama
server-server mencatat lagi anggotanya.

Daftar yang diterima client saat subscribe (`here`) dan `users` dari API HTTP
dibaca dari state bersama. Pakailah event itu untuk memperbarui daftar di layar,
dan tanyakan ke server bila sesuatu bergantung pada siapa yang sedang hadir.

Server yang berhenti membawa serta anggotanya: ia menunggu koneksinya
tertutup (`REVERB_DRAIN_SPREAD`) sebelum menutup Redis atau database,
sehingga client di server lain menerima `member_removed` untuk setiap anggota
itu. Server yang dimatikan paksa, atau yang Redis atau database-nya sedang
mati ketika ia berhenti, tidak bisa melakukannya: anggotanya dihapus server
lain seperti di atas, dan sampai saat itu client yang sudah berada di channel
itu masih menampilkannya. Penantian itu berakhir 10 detik
sebelum `SHUTDOWN_TIMEOUT` habis, atau pada setengahnya bila itu lebih lama,
supaya Redis dan database sempat ditutup: jaga `REVERB_DRAIN_SPREAD` jauh di
bawah batas itu.

Dengan [daravel_redis](redis.md), `REVERB_SCALING_DRIVER=redis` membagi
hal yang sama lewat Redis: frame lewat Pub/Sub, anggota dan channel cache
di Redis, sehingga database tidak menanggungnya sama sekali. Selama sebuah
server kehilangan koneksi tempat ia mendengar server lain, client yang subscribe
ke channel presence di sana menunggu sampai koneksi itu pulih, paling lama lima
detik.

Beri setiap server `REVERB_SERVER_ID` yang tetap bila nama host dan id
proses tidak cukup membedakannya. Load balancer tidak perlu sticky session:
client tetap di server yang dijangkau WebSocket-nya.

## Origin dan batas
<!-- sha256:276cd040e965 -->

| Variabel | Default | Kegunaan |
| :-- | :-- | :-- |
| `REVERB_ALLOWED_ORIGINS` | `*` | Pola host yang boleh terhubung, dipisah koma (`app.example.com,*.example.com`), besar kecil huruf tidak berpengaruh; pola dengan port (`app.example.com:8443`) hanya mengizinkan port itu, pola tanpa port mengizinkan semua port |
| `REVERB_APP_ACTIVITY_TIMEOUT` | `30` | Detik tanpa aktivitas sebelum client mengirim ping; server juga mengirim ping |
| `REVERB_APP_MAX_MESSAGE_SIZE` | `10000` | Ukuran pesan terbesar yang boleh dikirim client, dalam byte |
| `REVERB_MAX_BUFFERED_BYTES` | `1048576` | Berapa banyak yang boleh menunggu dikirim ke satu client; lewat dari itu client ditutup dengan `4100` (over capacity) dan tersambung ulang setelah backoff |
| `REVERB_APP_MAX_CHANNELS_PER_CONNECTION` | `100` | Jumlah channel yang boleh diikuti satu koneksi sekaligus (`0`: tanpa batas); lewat dari itu `pusher:error` `4300`, koneksi tetap terbuka |
| `REVERB_APP_CLIENT_EVENTS_PER_SECOND` | `10` | Client event yang boleh dikirim satu koneksi per detik, seperti Pusher Channels (`0`: tanpa batas); lewat dari itu event dibuang dengan `pusher:error` `4301` |
| `REVERB_APP_MAX_PRESENCE_MEMBERS` | tidak ada | Jumlah user yang boleh ada di satu presence channel (Reverb tidak membatasi; `100`, sesuai dokumentasi Pusher Channels, disarankan untuk aplikasi publik); user baru lewat dari itu mendapat `pusher:error` `4300` "Presence channel is full", koneksinya tetap terbuka, dan koneksi lain dari member yang sudah ada tetap bisa bergabung. Batasnya berlaku di semua server dan isolate: state Redis menghitung dan menulis dalam satu script, state database di bawah kunci pada channel (advisory lock di PostgreSQL, row lock di MySQL dan MariaDB, write lock di SQLite) |
| `REVERB_APP_MAX_PRESENCE_USER_ID_LENGTH` | tidak ada | `user_id` terpanjang seorang member presence, dalam karakter (disarankan `128` seperti Pusher Channels); yang lebih panjang mendapat `pusher:error` `4300` |
| `REVERB_APP_MAX_PRESENCE_USER_INFO_BYTES` | tidak ada | `user_info` terbesar seorang member presence, dalam byte JSON (disarankan `1024` seperti Pusher Channels; info setiap member dikirim ke setiap member); yang lebih besar mendapat `pusher:error` `4300` |
| `REVERB_APP_VALIDATE_CHANNEL_NAMES` | `true` | Nama channel mengikuti aturan Pusher: paling banyak 164 karakter dari `A-Z a-z 0-9 _ - = @ , . ;`; nama lain mendapat `pusher:error` `4300` |
| `REVERB_APP_MAX_CONNECTIONS` | tidak ada | Jumlah koneksi yang boleh dibuka aplikasi di server ini, semua worker isolate dihitung (`max_connections` di Reverb); lewat dari itu `pusher:error` `4004` "Application is over connection quota" dan koneksi ditutup sebelum `connection_established` |
| `REVERB_APP_RATE_LIMITING_ENABLED` | `false` | Membatasi laju pesan tiap koneksi, seperti `rate_limiting` di Reverb: setiap pesan dihitung, termasuk `pusher:ping`; lewat dari batas `pusher:error` `4301` |
| `REVERB_APP_RATE_LIMIT_MAX_ATTEMPTS` | `60` | Jumlah pesan yang diizinkan per jendela waktu |
| `REVERB_APP_RATE_LIMIT_DECAY_SECONDS` | `60` | Panjang jendela waktu, dihitung dari pesan pertama koneksi di jendela itu |
| `REVERB_APP_RATE_LIMIT_TERMINATE` | `false` | Menutup koneksi yang melewati batas (kode `4301`), bukan hanya menolak pesannya |
| `REVERB_DRAIN_SPREAD` | `2s` | Saat shutdown, koneksi Pusher ditutup (`1001`) pada saat acak dalam rentang ini (paling lama sebesar shutdown timeout), sehingga client-nya tidak tersambung ulang bersamaan |
| `BROADCAST_AFTER_COMMIT` | `true` | Broadcast di dalam transaksi database dikirim saat transaksi commit dan dibuang saat rollback (`Broadcast.send(..., afterCommit: false)` langsung mengirim) |

Client event (`client-*`, `whisper` di Echo) hanya diteruskan di channel
private dan presence yang sudah diikuti pengirimnya, seperti yang
disyaratkan Pusher Channels. Di channel presence, yang lain juga menerima
`user_id` yang dipakai pengirim saat bergabung, dan pengirim tidak bisa
menentukannya sendiri (`metadata.user_id` di pusher-js). Client event untuk
channel yang belum diikuti pengirimnya ditolak dengan `pusher:error` `4009`,
dan yang untuk channel publik dibuang. Client event yang
`data`-nya bersarang lebih
dari 32 tingkat, atau memuat angka yang tidak bisa ditulis JSON (`1e999`),
ditolak dengan `pusher:error` `4200`; koneksinya tetap terbuka.

Subscription yang ditolak (karena batas di atas, atau tanda tangan yang salah)
juga diberitahukan ke channel-nya: setelah `pusher:error`, yang tidak menyebut
channel, menyusul `pusher:subscription_error` dengan `type` (`LimitReached`,
`AuthError`, atau `SubscriptionError`), `error`, dan `status`, yaitu kodenya.
Echo meneruskannya ke `.error()`:

```js
Echo.join('room').error((e) => { /* e.type === 'LimitReached' */ });
```

Rate limiting adalah pengecualian: pesan yang melewati batasnya ditolak tanpa
dibaca, sehingga subscription di antaranya hanya mendapat `pusher:error`
`4301`, tanpa keterangan channel mana yang ditolak.

Saat sebuah worker isolate crash, anggota presence yang semua koneksinya
ada di isolate itu diumumkan ke subscriber lain dengan
`pusher_internal:member_removed` (`leaving` di Echo), seolah-olah mereka
keluar. Stream server-sent event mendapat `retry:` acak 1 sampai 5 detik
sebelum berakhir saat shutdown, dengan alasan yang sama seperti drain
spread. `/metrics` menghitung penolakan di `reverb_rejected_total{reason}`
(`connection_quota`, `rate_limit`, `client_event_rate`, `channel_limit`,
`presence_limit`, `presence_user`) dan `reverb_rate_limited_total{app}`; client yang lambat ada di
`realtime_slow_clients_total`. `Channels.private('orders.7')`,
`Channels.presence(...)` dan `Channels.encrypted(...)` menuliskan prefix-nya.

Saat coordinator tidak bisa menjawab (kelebihan beban, atau penyimpanan
scaling mati) ketika client subscribe atau keluar dari channel, client
mendapat `pusher:error` dan koneksinya ditutup dengan `4100` (over
capacity), sehingga Echo tersambung ulang setelah backoff; channel yang
tertinggal karena `leave` gagal dicoba sekali lagi dan dicatat di log, dan
tidak pernah membuat channel lain dari koneksi itu tetap ter-subscribe.
Bila percobaan kedua pun gagal, driver `database` menghapus member itu pada
heartbeat berikutnya yang sampai ke database.
Hal yang sama terjadi bila penyimpanan itu tidak menjawab (menunggu kunci,
atau macet): setelah 30 detik, atau begitu event channel itu yang menunggu
subscription melebihi `REVERB_MAX_BUFFERED_BYTES`; untuk unsubscribe atau
client event, 30 detik setelah client mengirim pesan lain. Client yang pergi
sementara itu langsung dilepas. Relay yang gagal dijalankan (Redis atau
database mati) dijalankan lagi oleh client berikutnya; selama proses mulainya
macet, client ditolak dengan `4100` begitu proses itu sudah berjalan 30 detik.

## Beberapa aplikasi
<!-- sha256:b7fc370abad6 -->

Satu server dapat melayani beberapa aplikasi Pusher, seperti
`reverb.apps.apps` di Reverb: masing-masing punya key, secret, origin yang
diizinkan, kuota koneksi, ukuran pesan, dan rate limiting sendiri, dan nama
channel yang sama di dua aplikasi adalah dua channel yang berbeda.

```dart
.withBroadcasting(
  apps: ListAppProvider([
    BroadcastApp(id: '42', key: 'shop-key', secret: env.string('SHOP_SECRET')),
    BroadcastApp(
      id: '43',
      key: 'admin-key',
      secret: env.string('ADMIN_SECRET'),
      allowedOrigins: ['admin.example.com'],
      maxConnections: 200,
    ),
  ]),
)
```

Client tersambung dengan key aplikasinya (`/app/shop-key`), dan backend
mem-publish lewat `/apps/43/events` yang ditandatangani dengan secret
aplikasi itu; otorisasi channel yang ditandatangani aplikasi lain ditolak
dengan `4009`. Implementasikan `BroadcastAppProvider` (`byKey`, `byId`)
untuk membaca aplikasi dari tabel. Tanpa `apps:`, server melayani satu
aplikasi dari pengaturan `REVERB_APP_*` seperti sebelumnya, dan channel
serta state aplikasi itu tetap seperti semula. `/broadcasting/auth`
menandatangani untuk aplikasi `REVERB_APP_*`; aplikasi lain diotorisasi
oleh backend-nya sendiri. Nama channel tidak boleh berisi `:`, sehingga
aplikasi tetap terpisah bahkan dengan
`REVERB_APP_VALIDATE_CHANNEL_NAMES=false`.

Dengan [`daravel_reverb`](https://pub.dev/packages/daravel_reverb),
`.withReverb()` membaca aplikasi dari environment: `REVERB_APPS` berisi
entri `config/reverb.php` Reverb dalam JSON (`app_id`, `key`, `secret`,
`allowed_origins`, `max_connections`, `max_message_size`,
`activity_timeout`, `rate_limiting`), dilayani di samping aplikasi
`REVERB_APP_*`; dengan `REVERB_APPS_PROVIDER=database`, aplikasi dibaca dari
tabel `reverb_apps` (tambahkan `const CreateReverbAppsTable()` ke
`bootstrap/migrations.dart`, lalu migrate), dan setiap baris disimpan 60
detik di isolate yang membacanya (`REVERB_APPS_CACHE_TTL`). Pemeriksaan
konfigurasi menolak id atau key ganda dan origin yang bukan nama host, serta
memperingatkan secret di bawah 32 byte.

Setiap entri atau baris dibaca dengan aturan yang tersirat dari pengaturan
Reverb. Angka berupa bilangan bulat (`60`, atau `60.0` seperti PHP menulis
float), atau teksnya (`"60"`); `max_message_size` dan `activity_timeout`
minimal 1; `max_connections` bernilai 0 atau kurang berarti tanpa kuota.
`max_message_size` sebuah aplikasi boleh melebihi
`REVERB_APP_MAX_MESSAGE_SIZE`. Pesan di atas batas aplikasinya dijawab
dengan `pusher:error` `4200`; yang juga melebihi pengaturan itu menutup
koneksi dengan `1009` (dengan `REVERB_APPS`: yang melebihi batas terbesar
dari semua aplikasi).
`rate_limiting.enabled` bernilai `true` atau `false`, atau yang diterima
boolean environment (`1`, `0`, `"true"`, `"yes"`, `"on"`, `"false"`, `"no"`,
`"off"`), begitu pula `terminate_on_limit`; bila menyala, `max_attempts` dan
`decay_seconds` di dalam `rate_limiting` minimal 1. `rate_limiting` sendiri
berupa objek, atau tidak ada (tidak ditulis, `null`, `false`, `0`,
teks kosong, atau `[]`): `true` atau angka lain melanggar aturan, bukannya membiarkan
aplikasi itu tanpa batas laju. `encryption_master_key` berupa base64;
pemeriksaan konfigurasi memperingatkan key di `REVERB_APPS` yang bukan 32
byte (`openssl rand -base64 32`). Key itu hanya disimpan bersama aplikasinya:
broadcast Daravel sendiri dan `/broadcasting/auth` memakai
`REVERB_ENCRYPTION_MASTER_KEY_BASE64`, dan backend aplikasi itu mengenkripsi
dengan key di konfigurasinya sendiri. Membaca entri `REVERB_APPS` yang melanggar
aturan menghentikan boot dengan `ConfigException` yang menyebutkannya.

Baris `reverb_apps` yang melanggar aturan, atau yang `allowed_origins` atau
`rate_limiting`-nya bukan JSON, ditolak saat dibaca dan tetap ditolak selama
`REVERB_APPS_CACHE_TTL`, sama seperti baris disimpan. Penolakan itu dicatat
di level `warning` setiap kali baris itu dibaca: sekali per
`REVERB_APPS_CACHE_TTL` di setiap isolate selama kliennya terus datang, dan
sekali lagi untuk setiap pencarian yang sedang membacanya. Kliennya mendapat
`pusher:error` `4100` dan ditutup dengan `4100`, sehingga reconnect setelah
backoff dan kembali begitu baris itu diperbaiki; API HTTP menjawab `403`.
Gangguan pada database itu sendiri (koneksinya tidak ada atau mati) bukan
penolakan: klien ditutup dengan `1011` dan panggilan dijawab `500`, dan
panggilan berikutnya membaca tabel lagi.

## Server WebSocket tersendiri
<!-- sha256:5251370736b8 -->

`withBroadcasting()` melayani Echo di port HTTP, dan itu cukup untuk
kebanyakan aplikasi. Untuk tier WebSocket tersendiri, seperti
`php artisan reverb:start` di Laravel, pasang `daravel_reverb`
(`dartisan pub:add reverb`) dan jalankan `dartisan reverb:start` di samping
`dartisan serve`:

```bash
dartisan reverb:start --port=8080 --isolates=4   # REVERB_SERVER_PORT, REVERB_SERVER_ISOLATES
dartisan reverb:restart                         # setelah deploy
dartisan reverb:stats                           # koneksi per isolate, dari /metrics
```

`reverb:start` membangun aplikasi yang sama tetapi hanya melayani server
Pusher-nya (`/app/{key}`, `/apps/{id}/*`, di bawah `REVERB_SERVER_PATH` bila
di-set), `/up`, `/up/ready`, dan `/metrics`: tanpa route aplikasi, route
provider, atau file statis. `/broadcasting/auth` tetap dijawab aplikasi HTTP
(`REVERB_SERVER_AUTH=app`, `authEndpoint` Echo) kecuali
`REVERB_SERVER_AUTH=local`. `--debug` mencatat setiap frame yang masih di
dalam rate limit dan batas ukuran pesan, dengan signature `auth`,
`channel_data`, anggota channel presence, `user_data` sign-in, dan secret
disamarkan, juga di dalam `data` yang dikirim sebagai teks JSON; log itu
melihat sedalam 32 tingkat dan menampilkan `[deeper than 32 levels]` untuk
apa pun yang lebih dalam, tidak pernah nilainya, serta teks yang bukan JSON
sebagai panjangnya. `SERVER_EMBED_*` dan `APP_PROCESSES` aplikasi berlaku untuk
`serve`, bukan untuk server ini.

`reverb:restart` menulis waktu ke signal store queue (`QUEUE_SIGNAL_STORE`,
seperti `queue:restart`); isolate utama `reverb:start` membacanya tiap
detik, menunggu sesaat secara acak dalam `REVERB_DRAIN_SPREAD`, lalu
menjalankan ulang worker satu per satu: setiap worker menutup koneksinya
tersebar dalam rentang itu, dan yang berikutnya menyusul setelah yang
sebelumnya siap (tidak dihitung sebagai crash). Klien reconnect dengan
backoff masing-masing. Server dengan `--isolates=1` justru berhenti, agar process manager menjalankannya
lagi, seperti di Laravel. Sinyal ini hanya sampai ke server yang membaca
store yang sama: store `file` bawaan (dengan queue database) mencakup satu
mesin, sehingga server Reverb di beberapa mesin memerlukan store yang dipakai
bersama (`QUEUE_SIGNAL_STORE=database` atau `redis`); dengan store `process`,
`reverb:restart` tidak sampai ke mana pun, dan server mencatat peringatan
bila queue tidak punya signal store sama sekali. `reverb:stats` membaca
`reverb_connections`, `reverb_channels`, dan `reverb_messages_total` dari
`/metrics` server (`METRICS_ENABLED=true`; `--url`, `--token`, `--json`).

## Dashboard Reverb
<!-- sha256:d7a733797658 -->

`withReverb()` menyajikan dashboard di `/reverb` dari aplikasi HTTP (bukan
dari `reverb:start`):

```dart
.withReverb() // dashboard: '/reverb'
```

```dart
// bootstrap/policies.dart
gate.define('viewReverb', (user, _) => user is User && user.isAdmin);
```

Tab-nya: **Overview** (koneksi per aplikasi dan per isolate, channel per
tipe, pesan per detik masuk dan keluar, fan-out p50 dan p95), **Limits**
(slow consumer yang ditutup dengan `4100`, pesan yang terkena rate limit
`4301`, koneksi dan subscription yang ditolak per alasan), **Apps** (id, key,
origin, kuota, dan batas setiap aplikasi, tanpa secret-nya), dan **Workers**
(koneksi per worker isolate). Tombol **Restart servers** mengirim
`reverb:restart`. Angkanya berasal dari `/metrics`: dari aplikasi itu
sendiri bila Echo tersambung ke port HTTP-nya, atau, bila `reverb:start`
berjalan terpisah, dari server WebSocket bila `REVERB_METRICS_URL` diisi
alamatnya (misalnya `http://127.0.0.1:8080/metrics`, dengan `METRICS_TOKEN` bila di-set; hanya
http atau https, dibaca dalam 2 detik, dan ditampilkan sebagai "Metrics
unreachable" bila tidak menjawab, tanpa URL atau token).
Halaman ini diperbarui lewat server-sent events (`GET /reverb/api/stream`,
tiap detik); `GET /reverb/api/stats` sama dengan keluaran
`reverb:stats --json`, dan `GET /reverb/api/apps` mendaftar aplikasi yang
dilayani endpoint WebSocket aplikasi ini, sama seperti tab **Apps**.
Dari sebuah tabel, yang didaftar adalah 500 baris pertama, dan `note`
memberi tahu bila masih ada lagi; provider buatan sendiri
(`"provider": "custom"`) bisa menemukan aplikasi, tetapi tidak bisa
mendaftarnya.

Di luar `APP_ENV=local` (termasuk `testing`), setiap route dashboard,
termasuk restart, menjawab `403` kecuali `ReverbDashboard.auth` (per
request, untuk aplikasi tanpa session; panggil di dalam `createApp`) atau
gate `viewReverb` mengizinkan request itu. `middleware:` hanya berjalan
sebelum keputusan itu (bawaannya group `web` bila aplikasi punya session);
`withReverb(dashboard: '')` tidak menyajikan route apa pun. Halaman ini membawa
Content-Security-Policy sendiri dengan nonce baru, tidak memuat apa pun dari
origin lain, dan menulis setiap nilai sebagai teks. Kartu *Reverb* di Pulse
menautkan ke halaman ini. Request htmx untuk halaman ini (`HX-Request:
true`, yang dikirim link ber-`hx-boost`) dijawab `204` dengan `HX-Redirect`
ke URL yang sama, sehingga htmx memuatnya sebagai halaman utuh: bila
ditukar ke halaman lain, style-nya, yang ada di head, hilang (htmx 1.x dan
2.x hanya mengambil body), dan di bawah policy halaman itu script-nya tidak
berjalan.

## Mendeskripsikan channel
<!-- sha256:81d297b1dfd4 -->

`channels.channel()` menerima `type` channel (`private`, `presence`, atau
`encrypted`) dan `events` yang dibawanya, masing-masing dengan JSON Schema
datanya (opsional). Keduanya tidak mengubah apa pun saat runtime; tool yang
membacanya:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#broadcast-describe -->
```dart
channels.channel(
  'orders.{orderId}',
  (user, params) async {
    final {'orderId': orderId} = params;
    final order = await Order.find(int.parse(orderId));
    return order?.userId == user.authIdentifier;
  },
  type: 'private',
  events: [
    BroadcastEventSchema(
      'OrderShipped',
      data: JsonSchema.object({'id': JsonSchema.integer().required()}),
    ),
  ],
);
```
<!-- /include -->

`dartisan route:list --channels` mendaftarnya (`--json` untuk keluaran yang
sama dengan `ChannelRegistry.describe()`), dan
`Application.broadcastChannels` memberikan registry itu ke tool Anda
sendiri.

## Menguji broadcast
<!-- sha256:6a4588ae44ab -->

`Broadcast.fake()` merekam broadcast alih-alih mengirimnya, dengan aturan
transaksi tetap berlaku: broadcast yang dibuat di dalam transaksi yang
di-rollback tidak terekam, karena memang tidak akan terkirim. Laravel
menguji hal yang sama dengan `Event::fake()`.

<!-- include: packages/daravel/test/docs/security_examples_test.dart#broadcast-fake -->
```dart
final broadcasts = Broadcast.fake();
await client.post('/orders/7/ship');
broadcasts
  ..assertBroadcasted<OrderShipped>(channel: 'private-orders.7')
  ..assertBroadcasted<OrderShipped>(where: (e) => e.order.id == 7)
  ..assertBroadcastedTimes<OrderShipped>(1)
  ..assertSent('price.updated', channel: 'prices') // Broadcast.send(...)
  ..assertNothingBroadcastedTo('private-admin');
Broadcast.restore();
```
<!-- /include -->

`assertNotBroadcasted<E>()` dan `assertNothingBroadcasted()` memeriksa
kebalikannya; `broadcasts.broadcasts` berisi setiap `BroadcastRecord`
(event, channel, data, koneksi yang dikecualikan, objek event).

## Memantau server
<!-- sha256:26893354f3ae -->

`/metrics` memuat, per aplikasi: `reverb_connections` (juga per worker
isolate), `reverb_channels` (subscription per tipe channel),
`reverb_messages_total` (`direction="in"` dari client, `"out"` ke client),
`reverb_fanout_seconds` (lama satu frame sampai ke setiap isolate dan
server lain), dan `reverb_rejected_total` (beserta `reason`-nya). Setiap
worker isolate juga melaporkan aktivitasnya ke coordinator setiap
`REVERB_PULSE_INGEST_INTERVAL` detik (15) selama ada koneksi, yang
ditampilkan Pulse sebagai kartu *Reverb*. `PusherServer(observer:)`
menerima `PusherObserver` buatan Anda sendiri.

## Kapasitas
<!-- sha256:9d944ad799f8 -->

`bench/interop/connections.sh` membuka koneksi Echo idle ke build AOT,
semuanya berlangganan satu channel, lalu mengukur waktu satu event sampai
ke semuanya. Dengan 10 000 koneksi, diukur dengan 1.11 pada Oktober 2026
(server 1.36 memakai sekitar 23 MB saat idle):

| | Memori (RSS) | Satu event ke semua |
| :-- | --: | --: |
| Daravel, 1 isolate | 11 MB idle, 189 MB terisi (sekitar 18 KB per koneksi) | 0,62 s |
| Daravel, 4 isolate | 12 MB idle, 188 MB terisi | 0,43 s |
| `dart:io` saja (server `WebSocket` polos) | 7 MB idle, 98 MB terisi (sekitar 9 KB per koneksi) | 0,63 s |
| Laravel Reverb 1.12 | 54 MB idle, sekitar 21 KB per koneksi (1 000 koneksi) | |

Sekitar separuh biaya tiap koneksi adalah WebSocket dari `dart:io` itu
sendiri. Reverb tanpa `ext-uv` atau `ext-event` berhenti di sekitar 1 000
koneksi (`stream_select` dari PHP). WebSocket berjalan tanpa
permessage-deflate, seperti di Reverb: mengompresi setiap frame untuk
setiap koneksi membuat event yang sama butuh 7,9 s.

## Diverifikasi dengan client sungguhan
<!-- sha256:c96fbe790b42 -->

`bench/interop/run.sh` (Linux dan Docker) mengecek semua ini terhadap
perangkat lunak yang harus didukungnya: `laravel-echo` dan `pusher-js` dari
npm terhadap Daravel (publik, private, `toOthers`, whisper, presence,
notifikasi, channel cache dan terenkripsi, otorisasi yang ditolak), dua server Daravel yang berbagi satu database, Laravel 12 yang mem-broadcast lewat
Daravel dengan `pusher/pusher-php-server`, dan Daravel yang mem-broadcast
lewat Laravel Reverb, dengan satu atau empat worker isolate
(`ISOLATES=4`).

## Tingkat bawah: channel milik Daravel sendiri
<!-- sha256:dedec98faf34 -->

`Broadcast.publish`, `subscribe`, dan `pipe` memindahkan pesan antar-worker
isolate tanpa protokol Pusher, untuk route WebSocket atau SSE Anda sendiri
([Respons](responses.md#broadcast-ke-semua-isolate)).

## Padanan Laravel
<!-- sha256:cd0447bf4498 -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `php artisan reverb:start (Laravel Reverb)` | `.withBroadcasting(...) with REVERB_APP_ID / _KEY / _SECRET` | `PusherServer` | Protokol Pusher di port HTTP; Laravel Echo dan pusher-js tersambung tanpa perubahan. |
| `Echo.channel('cache-prices') (Pusher cache channels)` | `Broadcast.send(..., ['cache-prices'], ...)` | `PusherServer.isCacheChannel` | Event terakhir disimpan 30 menit untuk subscriber baru. |
| `Echo.encryptedPrivate('orders.7') with encryption_master_key_base64` | `REVERB_ENCRYPTION_MASTER_KEY_BASE64` | `BroadcastConfig.encryptionMasterKey` | Channel `private-encrypted-`, disegel dengan secretbox dari libsodium. |
| `REVERB_SCALING_ENABLED=true (Reverb with Redis)` | `REVERB_SCALING_ENABLED=true (the database)` | `DatabaseBroadcastRelay` | Frame, anggota presence (termasuk di `here`), dan cache channel menjangkau semua server. PostgreSQL memakai `NOTIFY` dan MySQL memakai polling. |
