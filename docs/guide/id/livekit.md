<!-- source: livekit.md -->
<!-- sha256:20cef74f484d -->
# LiveKit

[LiveKit](https://livekit.io) membawa video, audio, dan berbagi layar
sebuah kelas virtual atau rapat lewat WebRTC; browser atau aplikasi Flutter
terhubung ke sana dengan `livekit_client`. `daravel_livekit` adalah sisi
server-nya: menandatangani access token yang dipakai client untuk terhubung,
mengelola room dan participant lewat room service LiveKit, serta
memverifikasi webhook dari LiveKit. Paket ini berbicara protokol yang sama
dengan SDK PHP LiveKit (`agence104/livekit-server-sdk`), sehingga aplikasi
Laravel dan Daravel bisa berbagi satu server LiveKit.

```bash
dart pub add daravel_livekit
```

```dart
// bootstrap/app.dart
import 'package:daravel_livekit/daravel_livekit.dart';

Application createApp() => Application.configure(basePath: basePath)
    .withLivekit()
    // ...
    .create();
```

```dotenv
LIVEKIT_URL=https://livekit.example.com   # atau LIVEKIT_HOST, nama lama di aplikasi lama
LIVEKIT_API_KEY=...
LIVEKIT_API_SECRET=...                    # atau LIVEKIT_SECRET_KEY
```

Boot memberi peringatan selama keduanya belum diisi, dan gagal bila key
diisi tetapi secret tidak: secret kosong akan menandatangani token yang
ditolak LiveKit dan memverifikasi webhook yang bisa dipalsukan siapa pun.
`LivekitToken` dan `LivekitWebhookReceiver` melempar `StateError` untuk
secret kosong dengan alasan yang sama.

## Token
<!-- sha256:865886d42e85 -->

Client bergabung ke room dengan token yang ditandatangani server:

<!-- include: packages/daravel_livekit/test/guide_examples_test.dart#livekit-token -->
```dart
// routes/api.dart
void classRoutes(Router router) {
  router.post('/classes/{id}/join', (request) async {
    final user = await request.user<User>() ?? abort(401);
    final token = await Livekit.token(
      identity: user.uuid,
      name: user.name,
      ttl: 2.hours,
      video: VideoGrant(
        roomJoin: true,
        room: 'class-7a',
        roomAdmin: user.isTeacher,
      ),
    ).toJwt();
    return {'token': token, 'url': Livekit.config.url};
  });
}
```
<!-- /include -->

`request.user<User>()` adalah user yang sedang login, atau null untuk
tamu, yang mendapat 401 dari `?? abort(401)`.

`VideoGrant` memakai field dari LiveKit (`roomJoin`, `room`, `roomAdmin`,
`canPublish`, `canSubscribe`, `canPublishData`, `canPublishSources`,
`hidden`, ...); field yang tidak diisi tidak dikirim, sehingga default
LiveKit yang berlaku. Bergabung ke room membutuhkan identity, dan token
berlaku 4 jam kecuali `ttl` menentukan lain.
`LivekitToken.verify(jwt, apiKey: ..., apiSecret: ...)` membacanya kembali.

## Room dan participant
<!-- sha256:8ecaa4e60892 -->

<!-- include: packages/daravel_livekit/test/guide_examples_test.dart#livekit-rooms -->
```dart
final rooms = Livekit.rooms;

if ((await rooms.listRooms(['class-7a'])).isEmpty) {
  await rooms.createRoom(
    'class-7a',
    maxParticipants: 40,
    metadata: '{"subject":"math"}',
  );
}
final present = await rooms.listParticipants('class-7a');
await rooms.updateParticipant(
  'class-7a',
  'student-9',
  metadata: '{"hand":true}',
);
await rooms.removeParticipant('class-7a', 'student-9');
await rooms.sendData(
  'class-7a',
  utf8.encode('{"type":"quiz"}'),
  topic: 'lk-chat',
);
await rooms.deleteRoom('class-7a');
```
<!-- /include -->

`updateParticipant(permission: ParticipantPermission(...))` mengganti semua izin
peserta: field yang tidak diisi menjadi `false` di LiveKit, sehingga
`ParticipantPermission(canPublish: false)` saja juga menghentikan apa yang mereka
lihat dan dengar. Sebutkan setiap izin yang tetap berlaku, misalnya
`canSubscribe: true`.

Setiap pemanggilan ditandatangani dengan token 10 menit yang hanya membawa
grant yang dibutuhkannya (`roomCreate`, `roomList`, atau `roomAdmin` pada
room itu), seperti SDK LiveKit. Penolakan berupa `LivekitException` dengan
`code` dari Twirp (`not_found`, `permission_denied`) dan status HTTP-nya.
Pemanggilan yang koneksinya gagal sebelum apa pun terkirim (ditolak,
reset), atau yang dijawab LiveKit dengan 502 atau 503 (node sedang
restart), dikirim ulang paling banyak `retries` (2) kali lagi. Jeda
terlamanya `retryDelay` (200 ms), digandakan tiap kali sampai 5 detik, dan
setiap jeda acak antara setengahnya dan seluruhnya: 100 sampai 200 ms, lalu
200 sampai 400 ms. Timeout
atau jawaban lain bersifat final, karena pemanggilan itu mungkin sudah
diproses dan `sendData` dua kali berarti dua pesan. Client mengirim lewat
HTTP client aplikasi, sehingga `Http.fake()` bisa menggantikannya di test.

## Webhook
<!-- sha256:99f3e9a39925 -->

LiveKit mengirim event (`room_started`, `room_finished`,
`participant_joined`, `participant_left`, `track_published`,
`egress_ended`, ...) yang ditandatangani dengan API secret:

<!-- include: packages/daravel_livekit/test/guide_examples_test.dart#livekit-webhook -->
```dart
// routes/api.dart
void webhookRoutes(Router router) {
  router.post('/livekit/webhook', (request) async {
    final event = await Livekit.webhook(request);
    final room = event.room;
    if (event.event == 'room_finished' && room != null) {
      await Meeting.where(Meeting.cols.livekitRoomName.eq(room.name))
          .update({'status': 'FINISHED'});
    }
    return Response.noContent();
  });
}
```
<!-- /include -->

`Livekit.webhook` mengecek token di `Authorization` (signature, `exp` yang
belum lewat, diterbitkan atas API key) dan bahwa klaim `sha256`-nya adalah
SHA-256 base64 dari body yang persis sama, seperti SDK LiveKit, dan, lebih
dari SDK itu, bahwa event-nya punya id dan `created_at` dalam `maxAge` (lima
menit, toleransi skew 30 detik ke dua arah), karena webhook yang tertangkap
bisa dikirim ulang selama tokennya masih berlaku, dan bahwa id event-nya belum
pernah diterima (setiap id disimpan selama event bisa diterima, enam menit);
selain itu dijawab 401 dengan `LivekitWebhookException`. `LIVEKIT_API_KEY`
atau `LIVEKIT_API_SECRET` yang kosong adalah kesalahan konfigurasi (500), dan
identity token tidak boleh memuat karakter kendali. Tidak ada opsi untuk
melewati pengecekan itu: route webhook yang menerima event tanpa tanda tangan
membuat siapa pun bisa menandai sebuah rapat sudah selesai. Id-nya diingat setelah
route Anda menjawab. LiveKit mengirim ulang event yang dijawab 5xx atau tidak
dijawab: setelah error (400 ke atas) handler Anda menerimanya lagi, jadi handler
itu harus aman dijalankan dua kali, dan selama yang pertama masih dikerjakan,
paling lama 30 detik, yang kedua dijawab 503 dengan `Retry-After`, lalu LiveKit
mencoba lagi. Id-id itu disimpan
di store cache default, atau di store `process` bila store default terpisah
untuk tiap isolate (`memory`); beberapa server membutuhkan store bersama,
misalnya Redis.

## Bersama Laravel
<!-- sha256:23f0af952027 -->

`bench/interop/livekit.sh` menjalankan SDK PHP LiveKit dan Daravel saling
berhadapan: masing-masing memverifikasi token dari sisi lain, serta
menerima webhook bertanda tangan dari sisi lain dan menolak body yang
diubah. Test berjalan terhadap server LiveKit dalam mode development, yang
menerima join token dari Daravel. Egress dan ingress, serta grant SIP,
belum dicakup.
