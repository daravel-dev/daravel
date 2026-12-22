<!-- source: README.md -->
<!-- sha256:d1df275ae469 -->
<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_medialibrary

[English](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_medialibrary/README.md) · Bahasa Indonesia

File dan gambar yang dilekatkan ke model [Daravel](https://pub.dev/packages/daravel),
seperti spatie/laravel-medialibrary v11: satu tabel `media`, collection, dan
konversi gambar yang dibuat dari file asli. Baris dan file mengikuti layout
Spatie, sehingga aplikasi Laravel yang memakai database dan disk yang sama
bisa berbagi media tersebut. Gambar dikonversi dengan Dart murni, tanpa GD
atau ImageMagick yang perlu dipasang.

```bash
dartisan pub:add media
```

Dengan `import 'package:daravel_medialibrary/daravel_medialibrary.dart';`:

<!-- include: packages/daravel_medialibrary/test/guide_examples_test.dart#media-model -->
```dart
final class Post extends Model with InteractsWithMedia {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    observers: [MediaObserver<Post>()],
    relations: {'media': InteractsWithMedia.mediaRelation},
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  static ModelQuery<Post> query() => definition.query();
  static Future<Post> findOrFail(Object id) => query().findOrFail(id);

  @override
  void registerMediaCollections() {
    addMediaCollection('cover').singleFile();
    addMediaCollection('attachments')
        .acceptsMimeTypes(['application/pdf', 'image/jpeg', 'image/png']);
  }

  @override
  void registerMediaConversions([Media? media]) {
    addMediaConversion('thumb').fit(Fit.crop, 300, 200).nonQueued();
    addMediaConversion('preview').width(1200).performOnCollections(['cover']);
  }
}
```
<!-- /include -->

<!-- include: packages/daravel_medialibrary/test/guide_examples_test.dart#media-add -->
```dart
// routes/api.dart
void apiRoutes(Router router) {
  router.post('/posts/{post}/cover', (request) async {
    final post = await Post.findOrFail(request.param<int>('post'));
    final data = await request.validate({'cover': Rules.required().image()});
    final media = await post
        .addMedia(data.file('cover'))
        .usingName('Cover')
        .withCustomProperties({'alt': 'The harbour at dawn'})
        .toMediaCollection('cover');
    return {'url': media.url(), 'thumb': media.url('thumb')};
  });
}
```
<!-- /include -->

- Tabel `media` Spatie, `<id>/<file>` dan
  `<id>/conversions/<file>-<konversi>.jpg`: Laravel dan Daravel saling
  membaca, menyajikan, dan menghapus media satu sama lain.
- Konversi dengan aturan resize Spatie (`width`, `height`, `fit`, `crop`)
  di worker dari pool `Concurrency` milik framework, JPEG secara default,
  rotasi EXIF diterapkan; konversi di queue berjalan sebagai job. Gambar di
  atas 40 juta piksel, dihitung sebagai RGBA 8-bit, atau dengan metadata
  lebih dari 16 MiB yang dihitung untuk setiap frame, ditolak dari
  header-nya sebelum di-decode, begitu pula konversi yang akan membuat
  gambar lebih besar. Konversi sebuah media men-decode gambarnya sekali;
  secara default satu isolate mengonversi paling banyak dua media
  sekaligus, konversi upload didahulukan daripada konversi di queue lain
  dan `media:regenerate`, dan paling banyak 64 giliran menunggu, atau berapa
  pun dengan `none` (`MEDIA_MAX_IMAGE_PIXELS`,
  `MEDIA_MAX_CONCURRENT_CONVERSIONS`, `MEDIA_CONVERSION_MAX_QUEUE`).
- Collection satu file, MIME type yang diterima, batas ukuran, serta
  pembersihan nama file dan ekstensi terlarang seperti Spatie
  (`shell.php.jpg`).
- `media:regenerate` dan `media:clean`.

Dokumentasi: <https://github.com/daravel-dev/daravel/blob/main/docs/guide/id/medialibrary.md>.

## Lisensi dan merek dagang
<!-- sha256:cd62a2e9463b -->

MIT. "Laravel" adalah merek dagang Laravel Holdings Inc.; "Dart" adalah
merek dagang Google LLC. Daravel adalah proyek independen, tidak berafiliasi
dengan atau didukung oleh keduanya.
