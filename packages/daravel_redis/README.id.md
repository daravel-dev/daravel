<!-- source: README.md -->
<!-- sha256:9433ab33ba4a -->
<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_redis

[English](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_redis/README.md) · Bahasa Indonesia

Redis dan Valkey untuk [Daravel](https://pub.dev/packages/daravel) di
beberapa server: cache dan lock bersama, rate limit dalam satu round trip,
queue yang menjalankan job begitu di-push, dan broadcasting antarserver. Di
satu server Daravel tidak membutuhkan semua ini; coordinator-nya menyimpan
state tersebut di memori.

```bash
dartisan redis:install --docker   # atau: dart pub add daravel_redis
```

```dart
// bootstrap/app.dart
import 'package:daravel_redis/daravel_redis.dart';

Application createApp() => Application.configure(basePath: '.')
    .withRedis()
    // ...
    .create();
```

```dotenv
REDIS_HOST=127.0.0.1       # atau REDIS_URL=rediss://user:secret@host:6380/0
REDIS_PASSWORD=
CACHE_STORE=redis          # cache, lock, denylist JWT
CACHE_LIMITER=redis        # rate limit
QUEUE_CONNECTION=redis     # job tanpa polling (BLPOP)
REVERB_SCALING_ENABLED=true
REVERB_SCALING_DRIVER=redis
```

- Berbicara RESP sendiri, dengan pipelining di satu koneksi per isolate,
  timeout per perintah, batas perintah yang menunggu balasan, dan TLS.
  Diuji di Redis 7 dan Valkey 8.
- Satu server, Sentinel (`redis+sentinel://`, ditemukan lagi setelah
  failover), atau Redis Cluster (`redis+cluster://`, slot, `MOVED`, dan
  `ASK`).
- `CACHE_STORE=tiered`: memori setiap isolate di depan Redis, dijaga tetap
  akurat oleh `CLIENT TRACKING`.
- Queue di list atau di stream dengan consumer group
  (`QUEUE_REDIS_ENGINE=stream`); rate limit sliding window dan GCRA
  (`Limit.perMinute(60).gcra()`).
- Lock-nya adalah `RedisLock` dari Laravel (key, koneksi, skrip
  pelepasan), sehingga Laravel dan Daravel berbagi lock dengan
  `CACHE_PREFIX` yang sama; dengan `REDIS_SERIALIZER=php` keduanya juga
  berbagi nilai cache. Queue tetap terpisah dari queue Laravel (key
  `daravel:`).
- Cache tags, `Redis.throttle`, dan `Redis.funnel` dengan key dari
  Laravel, sehingga kedua framework berbagi semuanya; Pub/Sub ber-shard;
  server-sent events yang dilanjutkan dari `Last-Event-ID`
  (`Redis.events('orders')`).
- `cache:clear` hanya menghapus key cache itu sendiri, tidak pernah seluruh
  database; `redis:ping`, `redis:stats`, `redis:keys-audit`,
  `redis:inspect` (juga tool MCP untuk agen AI), `cache:prune-stale-tags`,
  dan `redis:cli` yang read-only (`package:daravel_redis/commands.dart`).
- `HORIZON_STORE=redis` untuk `daravel_horizon` (`RedisHorizonStore`): apa
  yang ditampilkan Horizon, dalam key di bawah hash tag `{daravel:horizon}`
  (satu slot di Redis Cluster) yang kedaluwarsa sendiri, dengan daftar job
  yang ukurannya dibatasi (`HORIZON_STORE_MAX_PER_STATUS`).

Dokumentasi: <https://github.com/daravel-dev/daravel/blob/main/docs/guide/id/redis.md>.

## Lisensi dan merek dagang
<!-- sha256:df02364a1524 -->

MIT. "Laravel" adalah merek dagang Laravel Holdings Inc.; "Dart" adalah
merek dagang Google LLC; Redis adalah merek dagang Redis Ltd.; Valkey adalah
proyek dari Linux Foundation. Daravel adalah proyek independen, tidak
berafiliasi dengan dan tidak didukung oleh pihak mana pun di atas.
