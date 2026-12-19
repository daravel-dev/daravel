<img src="https://raw.githubusercontent.com/daravel-dev/daravel/main/docs/brand/png/daravel-icon-128.png" alt="Daravel" width="64" align="right">

# daravel_medialibrary

English · [Bahasa Indonesia](https://github.com/daravel-dev/daravel/blob/main/packages/daravel_medialibrary/README.id.md)

Files and images attached to [Daravel](https://pub.dev/packages/daravel)
models, the way spatie/laravel-medialibrary v11 does it: one `media` table,
collections, and image conversions made from the original. Rows and files
follow Spatie's layout, so a Laravel application on the same database and
disk shares them. Images are converted in pure Dart, with no GD or
ImageMagick to install.

```bash
dartisan pub:add media
```

With `import 'package:daravel_medialibrary/daravel_medialibrary.dart';`:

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

- Spatie's `media` table, `<id>/<file>` and
  `<id>/conversions/<file>-<conversion>.jpg`: Laravel and Daravel read,
  serve and delete each other's media.
- Conversions with Spatie's resize rules (`width`, `height`, `fit`, `crop`)
  on a worker of the framework's `Concurrency` pool, JPEG by default, EXIF
  rotation applied; queued ones run as a job. Images over 40 million pixels,
  counted as 8-bit RGBA, or with more than 16 MiB of metadata counted for
  each frame, are refused from their header before they are decoded, so
  is a conversion that would make a larger image. The conversions of a
  media decode its image once; an isolate converts at most two media at
  once by default, those of an upload ahead of queued conversions on
  other queues and `media:regenerate`, and at most 64 turns wait, or any
  number with `none` (`MEDIA_MAX_IMAGE_PIXELS`,
  `MEDIA_MAX_CONCURRENT_CONVERSIONS`, `MEDIA_CONVERSION_MAX_QUEUE`).
- Single-file collections, accepted MIME types, size limit, and Spatie's
  file name cleaning and refused extensions (`shell.php.jpg`).
- `media:regenerate` and `media:clean`.

Documentation: <https://github.com/daravel-dev/daravel/blob/main/docs/guide/medialibrary.md>.

## License and trademarks

MIT. "Laravel" is a trademark of Laravel Holdings Inc.; "Dart" is a
trademark of Google LLC. Daravel is an independent project, not affiliated
with or endorsed by either.
