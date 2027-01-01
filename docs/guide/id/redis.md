<!-- source: redis.md -->
<!-- sha256:c067d9dde823 -->
# Redis

Di satu server, Daravel tidak membutuhkan Redis: coordinator, di main
isolate, menyimpan cache store `process`, lock-nya, dan rate limit untuk
semua worker isolate di memori, dan queue database bersifat ACID. `daravel_redis` ditujukan untuk beberapa
server, saat state itu harus dibagi dan database menjadi bottleneck.

| Setup Anda | Pakai |
| :-- | :-- |
| Satu VPS atau satu container | `CACHE_STORE=process` dan queue database. Jangan tambahkan Redis |
| Beberapa server, trafik kecil, sudah ada PostgreSQL atau MySQL | `CACHE_STORE=database`, queue database, `REVERB_SCALING_ENABLED` lewat database. Tetap tanpa Redis |
| Beberapa server dengan latensi ketat, rate limit yang ketat, banyak job atau WebSocket lintas server, atau aplikasi Laravel yang sudah memakai Redis | `daravel_redis` |

Paket ini bekerja dengan Redis 6.2 ke atas dan dengan Valkey, di satu
server, di belakang Sentinel, maupun sebagai Redis Cluster, dan berbicara
protokolnya sendiri (tanpa library native).

## Instalasi
<!-- sha256:7681d6ee9d1a -->

```bash
dartisan redis:install --docker   # atau: dart pub add daravel_redis
```

`redis:install` menambahkan paketnya, `.withRedis()` dan command `redis:*`,
key `.env` di `.env.example`, dan dengan `--docker` sebuah service Valkey di
file compose (`--server=redis` untuk Redis).

```dart
// bootstrap/app.dart
import 'package:daravel_redis/daravel_redis.dart';

Application createApp() => Application.configure(basePath: basePath)
    .withRedis()
    // ...
    .create();
```

`withRedis()` mendaftarkan semua yang dijelaskan di bawah; tidak ada yang
terhubung sampai sesuatu memakai Redis, jadi tidak ada biayanya selama
`.env` tidak memintanya.

## Memilihnya di `.env`
<!-- sha256:3b6df970dfdd -->

```dotenv
REDIS_HOST=10.0.0.15
REDIS_PASSWORD=secret
# atau REDIS_URL=rediss://user:secret@redis.example.com:6380/0

CACHE_STORE=redis          # cache, lock, denylist JWT
CACHE_LIMITER=redis        # rate limit, masing-masing satu round trip
QUEUE_CONNECTION=redis     # job diambil begitu di-push

REVERB_SCALING_ENABLED=true
REVERB_SCALING_DRIVER=redis  # server broadcasting berbagi client Echo
```

| Pengaturan | Yang dikerjakan Redis |
| :-- | :-- |
| `CACHE_STORE=redis` | `Cache` dan `Cache.lock` di semua server. Logout (`Auth.jwtGuard().invalidate()`) juga sampai ke semua server, karena denylist JWT disimpan di store default |
| `CACHE_STORE=tiered` | Sama, dengan memori setiap isolate di depan Redis ([di bawah](#cache-di-setiap-isolate)) |
| `CACHE_LIMITER=redis` | Setiap percobaan adalah satu skrip Lua; percobaan yang diblokir tidak dihitung |
| `QUEUE_CONNECTION=redis` | Job di Redis; worker yang menganggur menunggu dengan `BLPOP` dan langsung menjalankan job yang di-push, tidak menunggu `--sleep`. Lock unique job serta `queue:restart` / `queue:pause` juga masuk ke Redis (`QUEUE_UNIQUE_LOCK_STORE=redis`) |
| `REVERB_SCALING_DRIVER=redis` | Frame antarserver lewat Pub/Sub; anggota presence, API channels, dan channel cache di Redis ([Broadcasting](broadcasting.md#beberapa-server)) |
| `SESSION_DRIVER=redis` | Session di Redis dengan susunan key Laravel, di koneksi `default` kecuali `SESSION_CONNECTION` menyebut koneksi lain (butuh `withSession()`, [Session](sessions.md#driver-redis-dan-cache)) |

Cache memakai koneksi `cache` (`REDIS_CACHE_DB`, default 1), sehingga
`dartisan cache:clear` hanya menghapus key cache itu sendiri (`SCAN` dan
`UNLINK` pada prefix-nya, tidak pernah `FLUSHDB`) dan tidak pernah
menyentuh job yang sedang antre. Lock tetap ada: tempatnya di koneksi
`default` (`REDIS_CACHE_LOCK_CONNECTION`), dan `cache:clear --locks`
melepasnya tanpa menyentuh session di sebelahnya. Di Redis Cluster, atau bila
kedua koneksi memakai satu database, lock dan nilai berdampingan dan
dibedakan dari isinya. Di sana, lock dengan owner pilihan Anda sendiri yang
terbaca seperti nilai (`owner: '42'`) disimpan sebagai `owner:42`: Laravel
melihat bahwa lock itu dipegang, tetapi tidak bisa melepasnya lewat owner-nya.
Dengan `CACHE_PREFIX` kosong, setiap key di bawah `REDIS_PREFIX` pada kedua
koneksi itu dianggap milik cache, sehingga `cache:clear --locks` juga menghapus
teks lain di sana: pakailah prefix bila Anda menyimpan key sendiri di situ.

Bila cache dan queue memakai satu database, `cache:clear` juga menghapus job
yang mengantre jika nama key queue (`daravel:queue:…`, setelah
`REDIS_PREFIX`) berawalan prefix key cache: prefix kosong, atau `daravel`.
Prefix itu adalah `CACHE_PREFIX` apa adanya, dan dengan
`COMPAT_LARAVEL_VERSION=10` atau lebih rendah `CACHE_PREFIX` ditambah `:` di
belakangnya, sehingga `dar` tidak mengenai job di sana. Boot
memperingatkannya bila `CACHE_STORE` dan `QUEUE_CONNECTION` sama-sama
`redis`; yang dibandingkan adalah nama key sampai sebelum nama queue, jadi
tidak ada peringatan untuk prefix yang berlanjut ke nama queue
(`daravel:queue:{default}`), padahal prefix itu mengenai job queue tersebut.
Prefix default (`<app>_cache_`) tidak mengenai job.

`php artisan cache:clear` milik Laravel tidak sehati-hati itu: store Redis-nya
mengosongkan seluruh database cache (`RedisStore::flush()` adalah
`$this->connection()->flushdb();` di Laravel 13). Bila keduanya memakai Redis
yang sama, entri cache Daravel ikut terhapus (database cache memang dipakai
bersama). Queue dan Horizon berada di `REDIS_DB` dan tidak tersentuh, kecuali
cache memakai database yang sama: `REDIS_CACHE_DB` sama dengan `REDIS_DB`,
atau Redis Cluster, yang hanya punya database 0. Dalam keadaan itu, kosongkan
cache dari Daravel (`dartisan cache:clear`), bukan dari Laravel.

## Konfigurasi
<!-- sha256:98ff3bc1b5a8 -->

| Variabel | Default | Kegunaan |
| :-- | :-- | :-- |
| `REDIS_URL` | tidak ada | `redis://` atau `rediss://` (TLS), `user:password@host:port/database`; `redis+sentinel://` dan `redis+cluster://` mendaftar beberapa host ([di bawah](#sentinel-dan-cluster)). Menggantikan `REDIS_HOST`, `REDIS_PORT`, `REDIS_USERNAME`, `REDIS_PASSWORD`, `REDIS_TLS`, `REDIS_MODE`, `REDIS_NODES`, `REDIS_SENTINEL_SERVICE`, dan `REDIS_DB`, bukan variabel lain di bawah: cache tetap memakai `REDIS_CACHE_DB` (1), juga jika URL-nya menyebut database. Di Laravel database itu juga milik cache, jadi untuk berbagi cache isi `REDIS_CACHE_DB` dengan nomor yang sama |
| `REDIS_HOST`, `REDIS_PORT` | `127.0.0.1`, `6379` | Server |
| `REDIS_USERNAME`, `REDIS_PASSWORD` | tidak ada | User ACL (Redis 6+) dan password |
| `REDIS_DB`, `REDIS_CACHE_DB` | `0`, `1` | Database koneksi `default` dan `cache`, seperti di Laravel |
| `REDIS_PREFIX` | `<app>-database-` | Ditaruh di depan setiap key, default Laravel 12 |
| `REDIS_CACHE_LOCK_CONNECTION` | `default` | Tempat lock cache disimpan, seperti `lock_connection` dari Laravel |
| `REDIS_TLS` | `false` | TLS tanpa `rediss://`; boot memberi peringatan bila host publik dijangkau tanpanya |
| `REDIS_COMMAND_TIMEOUT`, `REDIS_CONNECT_TIMEOUT` | `1s`, `2s` | Perintah yang timeout menutup koneksinya, yang dibuka lagi pada perintah berikutnya. Timeout koneksi juga mencakup handshake TLS, dan `close()` milik client mengakhiri koneksi yang masih dibuka begitu alamatnya sudah di-resolve (lookup DNS tidak bisa disela) |
| `REDIS_MAX_IN_FLIGHT` | `1024` | Perintah yang menunggu balasan di satu koneksi; selebihnya langsung ditolak |
| `REDIS_MODE` | `standalone` | `sentinel` atau `cluster`, bersama `REDIS_NODES` |
| `REDIS_NODES` | `REDIS_HOST:REDIS_PORT` | `host:port,host:port`: para Sentinel, atau node cluster tempat memulai |
| `REDIS_SENTINEL_SERVICE` | `mymaster` | Nama master di Sentinel |
| `REDIS_SENTINEL_USERNAME`, `REDIS_SENTINEL_PASSWORD` | tidak ada | Kredensial Sentinel itu sendiri |
| `REDIS_SERIALIZER` | `json` | `php` menulis nilai cache seperti `serialize()` dari Laravel; keduanya selalu bisa dibaca |
| `REDIS_TIERED_MAX_KEYS`, `REDIS_TIERED_TTL` | `10000`, `60s` | Entri store `tiered` per isolate dan umur terpanjangnya |
| `REDIS_HEALTH_CRITICAL` | menurut pemakaian | `true` membuat `/up/ready` gagal selama Redis mati, `false` tidak pernah lagi setelah Redis pernah tercapai; bila tidak di-set, ditentukan oleh apa yang disimpan di Redis (di bawah) |
| `QUEUE_REDIS_ENGINE` | `list` | `stream` menyimpan job di stream dengan consumer group |
| `QUEUE_REDIS_NAMESPACE` | `daravel` | Ruang key untuk queue, terpisah dari `queues:` dari Laravel |

User ACL Redis juga membutuhkan channel, bukan hanya key dan perintah: `&*`,
seperti di `ACL SETUSER app on >secret ~* &* +@all`. Mulai Redis 7, user baru
tidak boleh memakai channel apa pun kecuali diberi, sehingga broadcasting
antarserver serta `Redis.publish` atau `Redis.subscribe` gagal dengan `NOPERM`,
padahal cache dan queue berjalan.

`/up/ready` mendapat pengecekan `redis` (`PING` di koneksi `default`, dan di
koneksi yang menyimpan hal-hal berikut). Kegagalannya mengeluarkan
sebuah instance dari rotasi hanya bila tidak ada request yang bisa
diautentikasi tanpa Redis: session disimpan di sana (`SESSION_DRIVER=redis`,
atau `cache` di store `redis` atau `tiered`), atau ada guard JWT dengan
`CACHE_STORE=redis` atau `tiered`, yang denylist-nya ada di sana. Tanpa
aturan ini, semua instance keluar dari load balancer sekaligus karena cache
yang sebenarnya tidak mutlak diperlukan; sekarang jawabannya tetap `200`
dengan `"status": "degraded"`. Server yang belum pernah mencapai Redis sejak
dijalankan tetap dianggap belum siap, sehingga `REDIS_URL` yang salah tidak
lolos deployment. Queue di Redis tidak dihitung: hanya request yang mem-push
job yang gagal. `REDIS_HEALTH_CRITICAL=true` atau `false` menggantikan
aturan ini. Password tidak pernah muncul di log maupun error.

Redis yang `maxmemory`-nya tercapai menghapus key bila `maxmemory-policy`-nya
bukan `noeviction`, tanpa memberi tahu siapa pun: job yang antre tidak pernah
berjalan, pengguna keluar dari session-nya, lock bebas sementara pemegangnya
masih bekerja. Layanan terkelola sering memasang policy seperti itu, karena
cocok untuk cache. `dartisan doctor` memperingatkan bila Redis dengan batas dan
policy seperti itu menyimpan queue bawaan, session, atau lock (dengan
`--production` berupa catatan). Policy `volatile-*` hanya mengambil key yang
kedaluwarsa: session dan lock, bukan job. Beri cache Redis tersendiri, dan yang lain Redis
dengan `noeviction`: push yang menemukannya penuh lalu gagal, di tempat yang
terlihat.

Redis yang tidak menyimpan berkas (`appendonly no` tanpa `save`, seperti sering
dipakai untuk cache) kembali dalam keadaan kosong setelah crash atau restart, dan
juga tidak memberi tahu siapa pun: job yang menunggu hilang, termasuk milik
request yang sudah dijawab, session dan jawaban
[`.idempotent()`](routing.md#percobaan-ulang-yang-aman) terlupakan, dan lock bebas sementara
pemegangnya masih bekerja. Pasang `appendonly yes` untuk Redis yang menyimpan
lebih dari sekadar cache. Dengan `appendfsync everysec`, bawaannya, proses yang
dimatikan paksa hampir tidak kehilangan apa pun (hanya yang ditahannya paling
lama dua detik karena disk sedang sibuk), dan listrik padam menghilangkan
kira-kira detik terakhir. Job yang tidak boleh hilang tempatnya di queue
`database`, dalam transaksi baris yang diurusnya (`beforeCommit()`), atau
biarkan task terjadwal mencari baris yang job-nya belum berjalan lalu
men-dispatch-nya lagi.

## Sentinel dan Cluster
<!-- sha256:b8d7b82ed848 -->

```dotenv
# Master yang disebut Sentinel, ditemukan lagi setelah failover
REDIS_URL=redis+sentinel://:secret@10.0.0.21:26379,10.0.0.22:26379/mymaster/0

# Redis Cluster, dari node mana pun
REDIS_URL=redis+cluster://:secret@10.0.0.31:6379,10.0.0.32:6379
```

Dengan Sentinel, setiap koneksi menanyakan master ke para Sentinel lalu
mengecek `ROLE`-nya. Setelah failover, master lama memutus client-nya, yang
kemudian menyambung ke master baru; penulisan yang ditolak master yang
sudah diturunkan (`READONLY`) tidak sempat berjalan dan dikirim ulang ke
master baru. Penulisan yang diterima master lama sesaat sebelum Sentinel
menurunkannya bisa hilang: jendela itu berasal dari replikasi asinkron
Redis.

Tanpa Sentinel, alamat yang berpindah ke master baru (endpoint primary milik
layanan terkelola, sebuah proxy) bekerja dengan cara yang sama: saat dijawab
`READONLY` atau `MASTERDOWN`, client menyambung lagi ke alamat itu dan
mengirim perintahnya sekali lagi, paling banyak satu koneksi baru per detik.

Di cluster, setiap perintah dikirim ke master hash slot key-nya, berdasarkan
slot map yang dibaca dengan `CLUSTER SLOTS` dan dikoreksi oleh `MOVED` dan
`ASK` saat slot berpindah. `MGET`, `DEL`, `UNLINK`, `EXISTS`, dan `TOUCH`
atas key dari beberapa slot dipecah per slot; `SCAN` (dan dengan demikian
`cache:clear`) mendatangi setiap master. Semua yang dijalankan Daravel
sebagai satu skrip berbagi hash tag (`{default}` untuk sebuah queue),
sehingga tetap di satu slot; skrip Anda sendiri atas beberapa key juga
membutuhkannya (`{user:7}:a`, `{user:7}:b`), atau server menjawab
`CROSSSLOT`. Cluster hanya punya database 0, jadi `REDIS_CACHE_DB` tidak
berlaku di sana.

## Cache di setiap isolate
<!-- sha256:0cba6c7b019b -->

`CACHE_STORE=tiered` menyimpan apa yang dibaca setiap isolate di memorinya
sendiri (L1) di depan Redis (L2), dan Redis memberi tahu setiap server saat
salah satu key itu ditulis (`CLIENT TRACKING` dalam mode broadcast, RESP3).
Pembacaan dari L1 tidak pernah lebih lama dari penulisan terakhir yang
diberitahukan ke server itu; yang memisahkannya hanyalah perjalanan singkat
pemberitahuan tersebut.

```dart
final user = await Cache.store('tiered').remember('user:7', null, loadUser);
```

Nilainya disimpan di bawah prefix tersendiri (`tiered:`), sehingga hanya
nilai-nilai itu yang di-broadcast; lock dan rate limit tetap ke store
`redis` seperti biasa. Selama tracking belum berjalan, dan di server yang
tidak mendukungnya, setiap pembacaan langsung ke Redis. Sebuah entri hidup
paling lama `REDIS_TIERED_TTL` dan mengikuti time to live key-nya sendiri;
paling banyak `REDIS_TIERED_MAX_KEYS` yang disimpan, dan yang paling lama
tidak dibaca keluar lebih dulu. Pembacaan dari L1 memberi objek yang disimpan
di sana, objek yang sama bagi setiap pemanggil di isolate itu: salin list atau
map sebelum mengubahnya.

## Cache tags
<!-- sha256:699fef3ada84 -->

```dart
await Cache.tags(['people', 'artists']).put('John', john, ttl: 60.minutes);
await Cache.tags(['people']).flush();
```

Entri yang diberi tag disusun seperti Laravel 12 menyusunnya di Redis:
nilainya di `<cache prefix><sha1 dari tag>:<key>`, dan key setiap tag di
sorted set `<cache prefix>tag:<name>:entries` dengan skor waktu
kedaluwarsanya. Flush menghapus key yang didaftar tag-nya, sehingga
masing-masing framework bisa mem-flush apa yang diberi tag oleh yang lain.
Key yang sudah kedaluwarsa tetap ada di daftar sampai
`dartisan cache:prune-stale-tags` (padanan command Laravel dengan nama yang
sama, layak dijadwalkan) membuangnya. Store `tiered` juga bisa memberi tag,
dengan id tag seperti array store dari Laravel.

## Engine queue
<!-- sha256:480e18dcbcea -->

`QUEUE_REDIS_ENGINE=list` (default) menyimpan job di list dan sorted set.
`stream` menyimpannya di Redis stream yang dibaca oleh consumer group:
server sendiri yang mencatat job yang sedang berjalan (`XPENDING`), dan job
yang worker-nya mati diambil worker lain setelah `QUEUE_RETRY_AFTER`
(`XAUTOCLAIM`, menurut jam server). Keduanya membangunkan worker yang
menganggur dengan cara yang sama, dan payload-nya tetap persis seperti yang
di-push. Ganti engine saat queue kosong: masing-masing menyimpan job di
key-nya sendiri.

## Algoritma rate limit
<!-- sha256:d01a04fc5db0 -->

Fixed window dari Laravel bisa meloloskan sampai dua kali batas di sekitar
reset. Dengan `CACHE_LIMITER=redis`, dua algoritma lain masing-masing cukup
satu skrip, memakai jam server Redis:

```dart
limiter.define('login', (request) => Limit.perMinute(5).by(request.ip).gcra());
limiter.define('search', (request) => Limit.perMinute(60).slidingWindow());
```

| Algoritma | Yang dihitung |
| :-- | :-- |
| `fixedWindow` (default) | Cara Laravel: hit sejak hit pertama di jendela itu |
| `slidingWindow()` | Jendela saat ini ditambah jendela sebelumnya, ditimbang menurut seberapa banyak bagiannya masih dalam decay |
| `gcra()` | Satu percobaan setiap decay / batas, seluruh batas sebagai burst setelah periode sepi |

`Retry-After` menyebutkan kapan percobaan berikutnya akan lolos di
masing-masing algoritma.

## Event yang bisa dilanjutkan
<!-- sha256:74cc379f04ad -->

```dart
router.get(
  '/orders/events',
  (request) => Response.sse(Redis.events('orders').since(request)),
);

await Redis.events('orders').publish({'id': 7}, event: 'created');
```

Setiap event masuk ke sebuah stream (`<REDIS_PREFIX>sse:orders`, kira-kira
1000 terakhir disimpan) dan id stream-nya menjadi `id:` event tersebut.
Browser yang menyambung ulang mengirim `Last-Event-ID`; ia lebih dulu
menerima yang terlewat, lalu event live, tanpa ada yang terkirim dua kali
maupun hilang di antaranya. Semua listener sebuah channel dalam satu isolate
berbagi satu koneksi `XREAD BLOCK`.

## Facade `Redis`
<!-- sha256:3dc4b2111ffa -->

```dart
await Redis.set('greeting', 'halo', ttl: 5.minutes);
final greeting = await Redis.get('greeting');
await Redis.command(['HSET', 'user:7', 'name', 'Ana']);
final [name, ttl] = await Redis.connection().pipeline([
  ['HGET', 'user:7', 'name'],
  ['TTL', 'user:7'],
]);

final script = RedisScript("return redis.call('INCRBY', KEYS[1], ARGV[1])");
await Redis.eval(script, keys: ['visits'], args: [1]);

await Redis.publish('orders', '{"id":7}');
Redis.subscribe(['orders']).messages.listen((message) {
  // ...
});
```

`publish(..., sharded: true)` dan `subscribe([...], sharded: true)` memakai
Pub/Sub ber-shard (Redis 7): di cluster sebuah pesan tetap di dalam shard
channel-nya, dan subscription mengikuti shard itu saat slot-nya berpindah.
Channel ber-shard harus berbagi hash slot (`{orders}:created`,
`{orders}:paid`).

```dart
// Paling banyak 10 per menit, satu hitungan dengan Redis::throttle Laravel
await Redis.throttle('reports')
    .allow(10)
    .every(60.seconds)
    .then(sendReport, (_) => releaseLater());

// Paling banyak 3 sekaligus (Redis::funnel dari Laravel)
await Redis.funnel('imports').limit(3).block(5.seconds).then(runImport);
```

`throttle` dan `funnel` memakai skrip dan key dari Laravel (dengan
`REDIS_PREFIX`), sehingga kedua framework menghitung terhadap satu batas
yang sama. Seperti di Laravel, jendela `throttle` berjalan dari satu detik
bulat sampai detik itu ditambah periodenya. Keduanya menghitung dalam detik
bulat: pecahan detik pada `every` atau `releaseAfter` dihitung satu detik. `funnel` di cluster membutuhkan
hash tag di namanya (`{imports}`), karena slot-slotnya adalah key
tersendiri.

Setiap isolate memegang satu koneksi per server, dan perintah yang dikirim
tanpa saling menunggu berbagi round trip-nya (pipelining). Perintah
blocking dan subscription mendapat koneksi sendiri; subscription akan
subscribe ulang setelah koneksinya terputus, dan sekitar satu menit setelah
servernya hilang tanpa kabar
([Saat server database mati](database.md#saat-server-database-mati)). Perintah
blocking yang dikirim lewat `command` (`BLPOP`, `BRPOP`, `BLMOVE`, `BZPOPMIN`,
`XREAD`/`XREADGROUP` dengan `BLOCK`) menunggu selama perintah itu
memblok ditambah `REDIS_COMMAND_TIMEOUT`, dan tanpa batas bila perintahnya
memblok tanpa batas (`0`):

```dart
// Waits up to 2 s for new entries, although the command timeout is 1 s.
final entries = await Redis.command([
  'XREADGROUP',
  'GROUP',
  'workers',
  'w1',
  'COUNT',
  100,
  'BLOCK',
  2000,
  'STREAMS',
  'answers',
  '>',
]);
```

`WAIT` dan `WAITAOF` menanyakan apakah replika (atau disk) sudah memegang
tulisan dari koneksi tempat keduanya dikirim. Bila dikirim sendirian,
keduanya melempar `UnsupportedError`; di belakang tulisannya dalam satu
pipeline, jawabannya berlaku untuk tulisan itu. Tulisan yang dikirim sebelum
pipeline itu lewat koneksi lain, dan jawabannya tidak mencakup tulisan
tersebut, jadi masukkan tulisannya ke dalam pipeline:

```dart
final [_, replicas] = await Redis.connection().pipeline([
  ['SET', 'order:7', 'paid'],
  ['WAIT', 1, 1000],
]);
```

Di cluster, kirim keduanya lewat koneksi dari `dedicated(key: 'order:7')`.

Pipeline yang berisi perintah blocking berjalan utuh di koneksinya sendiri,
sesuai urutannya. Begitu juga transaksi, yang dikirim sebagai satu pipeline:

```dart
final replies = await Redis.connection().pipeline([
  ['MULTI'],
  ['DECRBY', 'stock:7', 1],
  ['RPUSH', 'orders', '7'],
  ['EXEC'],
]);
final [stock, orders] = replies.last! as List;
```

Di setiap isolate, paling banyak delapan transaksi, atau pipeline dengan
`SELECT`, berjalan bersamaan, sehingga lonjakan request tidak membuka satu
koneksi untuk masing-masing. Yang berikutnya mengantre sesuai urutan datang.
Waktu tunggunya termasuk dalam `REDIS_COMMAND_TIMEOUT`: bila terlewati,
pipeline gagal dengan `RedisConnectionException` yang menyatakan bahwa tidak
ada yang dikirim. Pipeline yang memblok tidak ikut antrean ini.

Bila dikirim sendiri, `Redis.command(['MULTI'])` melempar
`UnsupportedError`: semua pemanggil di satu isolate berbagi koneksinya,
sehingga perintah dari request lain akan ikut berjalan di dalam transaksi.
`EXEC`, `DISCARD`, `WATCH`, `UNWATCH`, dan `SELECT` ditolak dengan alasan
yang sama. Untuk membaca di antara `WATCH` dan `MULTI`, buka koneksi sendiri
lalu tutup setelah selesai; di cluster, semua transaksi memakai cara ini,
dengan `dedicated(key: 'stock:7')`:

```dart
final own = await Redis.connection().dedicated();
try {
  await own.send(['WATCH', 'stock:7']);
  final stock = int.parse(await own.send(['GET', 'stock:7']) as String? ?? '0');
  if (stock > 0) {
    await own.send(['MULTI']);
    await own.send(['DECRBY', 'stock:7', 1]);
    final done = await own.send(['EXEC']); // null: someone else changed it
  }
} finally {
  await own.close();
}
```

`SUBSCRIBE` dan sejenisnya (pakai `Redis.subscribe`), `MONITOR`, `SYNC`,
`CLIENT REPLY`, `HELLO` dengan versi, `AUTH`, `RESET`, dan `QUIT` juga
ditolak di dalam pipeline. Database dipilih dengan `REDIS_DB`,
`REDIS_CACHE_DB`, atau di URL.

Sebuah perintah mengirim argumennya sebagaimana adanya saat perintah itu
diminta. Nilainya berupa teks, angka, atau byte (`List<int>`); selain itu,
yang dikirim adalah hasil `toString()`-nya.

## Perintah
<!-- sha256:08799172fb03 -->

```dart
// bootstrap/commands.dart
import 'package:daravel_redis/commands.dart';
import 'package:dartisan_cli/dartisan_cli.dart';

final List<CommandFactory> commands = [...redisCommands];
```

Perintah-perintah ini berasal dari library tersendiri, sehingga server
tidak ikut mengompilasi CLI.

| Perintah | Kegunaan |
| :-- | :-- |
| `redis:ping [--connection]` | Server, versinya, mode, dan round trip |
| `redis:stats [--connection]` | `INFO` setiap master (memori, client, hit) dan apa yang dikerjakan client (koneksi, redirect, failover) |
| `redis:keys-audit [--connection] [--match] [--limit]` | Key per tipe di bawah `REDIS_PREFIX`, dan key cache yang tidak pernah kedaluwarsa |
| `redis:cli [--connection] [--write] [command ...]` | Satu perintah, atau prompt; tanpa `--write` hanya perintah baca yang dijalankan (`KEYS` juga tidak: pakai `SCAN`) |
| `redis:inspect <key> [--connection]` | Isi sebuah key: tipe, time to live, encoding, ukuran, memori, dan item pertamanya (nilai disembunyikan di production). Juga tersedia sebagai tool MCP `redis_inspect` ([dartisan](dartisan.md#agen-ai-coding-mcp)) |
| `cache:prune-stale-tags [--store]` | Membuang key yang sudah kedaluwarsa dari daftar tag |

## Jaminan
<!-- sha256:39dc3f6899e9 -->

- **Pembacaan cache fail-open:** saat Redis mati, pembacaan dianggap miss
  dan aplikasi menjawab dari sumber aslinya. `Cache.remember`,
  `rememberForever`, dan `flexible` menghitung tanpa lock dan tidak menyimpan
  apa pun: satu per satu per isolate untuk sebuah key, jadi beban sumbernya
  lebih besar dari biasanya. Penulisan Anda sendiri (`Cache.put`), juga lock
  dan job yang di-push, melempar exception. Request yang tidak menangkapnya
  dijawab `503` dengan `Retry-After` dan `{"message": "Service
  Unavailable"}` (dengan `APP_DEBUG=true`, halaman error yang menyebutkan
  penyebabnya), dan log mendapat paling banyak satu baris per detik.
  `exceptions.unavailable<SearchDown>()` di `withExceptions` melakukan hal
  yang sama untuk error Anda sendiri.
  Bila sebuah miss menentukan sesuatu (apakah token ini sudah dicabut?),
  baca dengan `Cache.store().getStrict(key)` atau `manyStrict(keys)`, yang
  melempar exception; denylist JWT memakainya, dan guard-nya lalu menjawab
  `503` ([Autentikasi](auth.md#jwt)). Store buatan sendiri yang membungkus
  store lain mengimplementasikan `StrictReadCacheStore` untuk meneruskannya.
- **Redis yang menjawab tetapi tidak bisa melayani juga dianggap mati.**
  Selama ia memuat data setelah restart (`LOADING`), menjadi replica dan
  tetap begitu (`READONLY` untuk penulisan dan lock, `MASTERDOWN`), atau
  cluster-nya mati (`CLUSTERDOWN`), perintah melempar
  `RedisUnavailableException`, dan semua yang di atas berlaku seperti pada
  koneksi yang putus. Jawaban error lain (`WRONGTYPE`, `NOAUTH`, `OOM`)
  tetap error, juga untuk pembacaan.
- **Lock fail-closed** dan dimiliki pemiliknya, seperti `RedisLock` dari
  Laravel. Ini lock satu instance, bukan Redlock: failover dengan replikasi
  asinkron bisa menghilangkannya. Untuk pekerjaan yang tidak boleh berjalan
  dua kali (penagihan), gunakan lock di database.
- **Job berjalan minimal sekali,** selama Redis
  [menyimpan datanya](#konfigurasi): job yang di-reserve worker yang mati akan
  berjalan lagi setelah `QUEUE_RETRY_AFTER`. Handler sebaiknya idempoten,
  seperti di Laravel. Payload job tetap persis seperti yang di-push.
- **Pub/Sub paling banyak sekali:** event yang terbit saat sebuah server
  sedang menyambung ulang tidak sampai ke client di server itu.

## Bersama Laravel di Redis yang sama
<!-- sha256:0fa0ad6f4181 -->

| | |
| :-- | :-- |
| Lock | Dibagi bila keduanya memakai `REDIS_PREFIX` dan `CACHE_PREFIX` yang sama: key yang sama di koneksi yang sama, `SET NX PX`, dan skrip pelepasan yang sama. `dartisan adopt` memberi Daravel prefix cache sendiri, jadi samakan `CACHE_PREFIX` dengan prefix dari Laravel untuk berbagi lock |
| Angka di cache | Dibagi: disimpan sebagai digit biasa |
| Nilai cache lainnya | Dibagi dengan `REDIS_SERIALIZER=php`: Daravel menulis `serialize()` dari PHP untuk string, boolean, list, dan map, serta membaca nilai dari Laravel, dengan object menjadi map berisi property-nya. Dengan `json`, Laravel tidak bisa membaca nilai dari Daravel |
| Tag | Dibagi: key dan daftar tag yang sama; flush dari salah satunya sampai ke apa yang diberi tag oleh yang lain |
| Session (`SESSION_DRIVER=redis`) | Dibagi dengan `APP_KEY`, cookie session, dan prefix yang sama: `<REDIS_PREFIX><CACHE_PREFIX><id>` berisi `serialize($payload)`, apa pun nilai `REDIS_SERIALIZER` ([Session](sessions.md#driver-redis-dan-cache)) |
| `Redis.throttle`, `Redis.funnel` | Dibagi dengan `Redis::throttle` dan `Redis::funnel` dengan nama yang sama: skrip dan key dari Laravel |
| Queue | Dipisah (namespace `daravel:`): worker Laravel tidak bisa menjalankan job Daravel, begitu pula sebaliknya |

Untuk berbagi cache dengan aplikasi Laravel 10 (atau lebih lama), set `COMPAT_LARAVEL_VERSION=10`: sampai 10.x, `RedisStore` dari Laravel menaruh `:` setelah `CACHE_PREFIX` yang tidak kosong (`<REDIS_PREFIX><CACHE_PREFIX>:<key>`), dan sejak 11 tidak lagi.

`bench/interop/redis.sh` mengecek semua ini terhadap Laravel 12 dengan
predis: lock yang diambil salah satunya ditolak bagi yang lain dengan
pemilik yang sama, angka di cache bertambah dari kedua sisi, masing-masing
membaca array dan entri ber-tag dari sisi lainnya serta mem-flush tag milik
sisi lain, dan satu throttle menghitung keduanya.

## Belum tersedia
<!-- sha256:feccf4cbce82 -->

`REDIS_TOPOLOGY=coordinator`, yang akan menyalurkan perintah semua isolate
lewat satu set koneksi per server untuk layanan terkelola dengan batas
koneksi rendah, sudah direncanakan. Sampai saat itu setiap isolate membuka
koneksinya sendiri.

## Padanan Laravel
<!-- sha256:d9eb5839246e -->

Bagian lain dari Laravel yang ikut didukung, beserta API yang bisa dicari di pub.dev.

| Laravel | Daravel | API | Catatan |
| :-- | :-- | :-- | :-- |
| `CACHE_STORE=redis` | `CACHE_STORE=redis with .withRedis()` | `RedisStore` | Angka disimpan apa adanya; cache:clear menghapus key cache, bukan seluruh database (tanpa FLUSHDB). |
| `Cache::lock('report')->get(...) on Redis` | `Cache.lock('report') on CACHE_STORE=redis` | `RedisStore.acquireLock` | RedisLock dari Laravel: key dan skrip release yang sama. |
| `QUEUE_CONNECTION=redis` | `QUEUE_CONNECTION=redis` | `RedisQueue` | BLPOP membangunkan worker yang menganggur; key di bawah `daravel:`, terpisah dari `queues:` milik Laravel. |
| `REVERB_SCALING_ENABLED=true (Redis)` | `REVERB_SCALING_DRIVER=redis (with REVERB_SCALING_ENABLED=true)` | `RedisBroadcastRelay` | Pub/Sub antar-server; anggota presence dibagi di antara semuanya. |
