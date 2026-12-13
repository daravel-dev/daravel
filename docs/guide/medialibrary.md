# Media library

`daravel_medialibrary` attaches files to models, the way
[spatie/laravel-medialibrary](https://spatie.be/docs/laravel-medialibrary)
v11 does: one `media` table for every model, collections, and image
conversions (thumbnails and previews) made from the original. Rows and files
follow Spatie's layout, so a Laravel application on the same database and
disk reads, serves and deletes the media Daravel adds, and the other way
round. Images are converted in pure Dart, without GD or ImageMagick in the
container.

```bash
dartisan pub:add media
```

`pub:add` adds the dependency, `.withMediaLibrary()`, the `media` migration
and the `media:*` commands. Then:

```bash
dartisan migrate
dartisan storage:link   # serves the public disk at /storage
```

## Models

A model with media mixes in `InteractsWithMedia` and lists a
`MediaObserver`, which deletes its media and their files with it. Add the
model to `withModels(...)` so queued conversions can load it.

<!-- include: packages/daravel_medialibrary/test/guide_examples_test.dart#media-model -->
```dart
final class Post extends Model with InteractsWithMedia {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    observers: [MediaObserver<Post>()],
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

`query()` and `findOrFail` are two of the statics `make:model` writes.

A model that soft deletes keeps its media until it is force deleted.
`post.deletePreservingMedia()` deletes the model and keeps them.

## Adding files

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

As with Laravel's route model binding and `$request->validate()`, an
unknown post is a 404 and a `cover` that is missing or not an image a
422.

`addMediaFromBytes(bytes, fileName: ...)`, `addMediaFromPath(path)` and
`addMediaFromDisk(path, disk: ...)` add files from elsewhere.
`toMediaCollection(collection, disk)` stores the file on the collection's
disk (`useDisk('s3')`), else on `MEDIA_DISK`.

A file is refused with `FileCannotBeAdded` when it is larger than
`MEDIA_MAX_FILE_SIZE` (10 MiB), when its collection does not accept it,
when any part of its name is an extension a web server may run (`php`,
`phtml`, `phar`, `cgi`, `jsp`, ...; `shell.php.jpg` included), or when its
name and its content disagree and either is a page or an XML document
(below). File names are cleaned as Spatie cleans them: control characters
removed, spaces and `#`, `/`, `\` turned into `-`.

### Names and content types

The type in `mime_type` is read from the content, but where a file is
served its name decides its `Content-Type`:

- **A local disk** has no type of its own: a web server on
  `public/storage` (`dartisan storage:link`, as in Laravel) and
  `Storage.response` send the type of the file's name.
- **S3** stores each object with the type of its extension (see
  [S3 storage](s3.md#using-the-disk)).

So a page or an XML document (SVG included) is added only under a name of
its own type, and such a name only for such content, whatever the
collection accepts. An image named `y.html` (a PNG to the content check, a
page to a browser told `text/html`), a page named `y.jpg` and a fragment of
HTML named `y.html` (text to the content check: only `<!DOCTYPE html` or
`<html` makes a page, and an SVG must start with `<svg` or `<?xml`) are
refused with `FileCannotBeAdded`. Every XML type counts as one: XML named
`ride.gpx` is added as `text/xml`.

Every extension of the name counts, not only the last, since Apache types
a file by each of them: `y.html.fr`, `y.html.foo` and `y.html.` are
refused for an image as `y.html` is, and so is `photo.svg.png`. The
extensions are those Daravel knows (`mimeTypeOf`) and the page, XML and
script ones of Debian's `mime.types` (`.xhtm`, `.xsd`, ...). Content that
starts as a browser's sniffer takes for markup (`<p`, `<script`, `<!--`,
`<svg`, ... after white space), even when the content check reads it as
binary (markup followed by a NUL), needs a name of a known type: a server may
send no type for `README` or `y.foo`, and the browser sniffs a page.

A type Daravel knows may still be one a web server does not: `y.log` and
`y.conf` are `text/plain` to `mimeTypeOf`, and absent from Debian's
`mime.types`, so Apache sends them with no type and the browser sniffs
them. Give the server of `public/storage` a default type and
`X-Content-Type-Options: nosniff`: with nginx, `default_type
application/octet-stream;` and `add_header X-Content-Type-Options nosniff;`
in its `location` (an `add_header` there replaces every `add_header` the
`location` would inherit from the `server` block, so repeat those you
need); with Apache, `Header set X-Content-Type-Options nosniff`, and
`ForceType application/octet-stream` in a `<FilesMatch>` for the names
without a known extension (`DefaultType` does nothing since Apache 2.3).
`Storage.response` sends `nosniff` already.

A script's name (`.js`, `.mjs`) takes text, since JavaScript is text to
the content check and a browser runs no script it is sent to, only one a
page includes; an image, a PDF, an archive, a page or XML under such a
name is refused. Text named `.js` is accepted, though, and a script stored
on the application's own origin satisfies `script-src 'self'`: together
with an HTML injection elsewhere, it defeats that Content Security Policy.
Where users upload, list the types a collection accepts
(`acceptsMimeTypes`). Spatie leaves all of this to the application's
validation, where Laravel's `mimes` rule checks the content and its
`extensions` rule the name.

`MEDIA_CHECK_NAME_MATCHES_CONTENT=false` turns the check off, for an
application whose users never choose both the name and the content of a
file. Then an image named `y.html` is added, and a local public disk and
S3 alike serve it as a page that runs script in the application's origin.

A collection that accepts `image/svg+xml` or `text/html` still has such
files served inline, and an SVG or a page from a public disk can run
script in the application's origin: serve them from another domain, or as
attachments (`Storage.download`, a temporary URL with
`responseContentDisposition`).

## Reading and deleting

<!-- include: packages/daravel_medialibrary/test/guide_examples_test.dart#media-read -->
```dart
final cover = await post.getFirstMediaUrl('cover', 'thumb');
for (final file in await post.getMedia('attachments')) {
  Log.info('${file.fileName} (${file.humanReadableSize}) ${file.url()}');
}
await post.clearMediaCollection('attachments');
await post.deleteMedia(mediaId);
```
<!-- /include -->

`Media` has the file's `name`, `fileName`, `mimeType`, `size`, `disk`,
`customProperties` (`getCustomProperty('alt')`), `url([conversion])`,
`path([conversion])` relative to the disk and `bytes([conversion])`.
`media.toJson()` adds `original_url` and `preview_url` as Spatie does.
`getFirstMediaUrl` returns the collection's `useFallbackUrl(...)`, or `''`,
when the collection is empty.

## Conversions

A conversion is a JPEG made from an image, named
`<file name>-<conversion>.jpg` in the media's `conversions` directory, as
Spatie names it. Manipulations run in the order they are set, each on the
result of the one before, as in Spatie:

| Method | Result |
| :-- | :-- |
| `width(w)`, `height(h)` | That width or height, the other side following the aspect ratio; `width(200).height(200)` therefore resizes twice |
| `fit(Fit.contain, w, h)` | Within the box; `Fit.max` without upsizing; `Fit.fill` and `Fit.fillMax` then pad to the box in white |
| `fit(Fit.crop, w, h)` | Exactly the box, cut from the middle |
| `fit(Fit.stretch, w, h)` | Exactly the box, aspect ratio ignored |
| `crop(w, h, CropPosition.top)` | A cut-out at a position |
| `quality(85)` | JPEG quality (75 by default, as GD) |
| `format(ImageFormat.png)`, `keepOriginalImageFormat()` | PNG, GIF, BMP or TIFF instead of JPEG |
| `greyscale()`, `blur(10)` | Filters |

JPEG, PNG, GIF, WebP, BMP and TIFF files are converted, after their EXIF
rotation is applied. WebP and AVIF cannot be written: `package:image` has
no encoder for them.

Conversions run on the queue (`PerformConversionsJob`, on `MEDIA_QUEUE`)
unless they say `nonQueued()` or `QUEUE_CONVERSIONS_BY_DEFAULT=false`; on
the `sync` queue they run at once. The image work itself runs on a worker
of the framework's `Concurrency` pool, so a large photo does not hold up
the requests beside it.

### Limits

A file of one megabyte can declare 16 000 x 16 000 pixels: decoding it took
2 seconds and 2 GiB of memory. So the size of an image is read from its
header first, and an image that declares more than `MEDIA_MAX_IMAGE_PIXELS`
pixels (40 million) or more than `MEDIA_MAX_IMAGE_FRAMES` frames (1 000) is
not decoded. Its conversions fail with `ImageTooLargeException` (an
`ImageConversionException`) as any failing conversion does: the original
stays stored, a `nonQueued()` conversion makes `toMediaCollection` throw,
and a queued one fails its job.

The pixels are counted as 8-bit RGBA, 4 bytes each, which bounds the
buffers of the decoded image: width x height, times the frames of an
animation, the pages of a TIFF added up, and a pixel that decodes to more
than 4 bytes counts as its bytes over 4. A 16-bit RGBA PNG counts twice
(1.5 times without alpha), a 32-bit or 32-bit float RGBA TIFF four times,
and a 64-bit float TIFF eight times a channel (32 times for RGBA), since
`package:image` allocates four doubles for each of its samples. A pixel of
fewer bytes, grey or with a palette, still counts as one, and a TIFF's
palette adds its bytes over 4 (65 536 colors of 6 bytes for a 16-bit
page). The buffer a TIFF is decoded into, one strip or tile at a time, is
held to the same limit, counted from its samples.

Metadata has limits of its own, checked before `package:image` reads the
file: it keeps the ICC profile, EXIF and text of an image with each frame
of an animation, and reads a TIFF's tag values again for each directory
that points at them. A 226 KB TIFF of 1 000 directories that share their
values took 1.5 GiB, an animated WebP of 1 MB with an ICC profile of 1 MiB
2.0 GiB. So an image is not converted when:

- its ICC profile, EXIF and text (PNG `tEXt`), counted once for each frame,
  come to more than 16 MiB;
- the directories of a TIFF and the values of their tags come to more than
  16 MiB, a rational value counted as 64 bytes (the objects it is read
  to), and so does a WebP's EXIF;
- the directories of a TIFF, or of the EXIF of a JPEG or WebP, and their
  values come to more than the bytes that hold them, 64 KiB aside: they
  share their values;
- its directories hold more than 65 536 entries, those of a WebP's EXIF
  counted once for each frame;
- a TIFF has more pages than `MEDIA_MAX_IMAGE_FRAMES`, counted before any
  is read.

A camera's EXIF has a few hundred entries in a JPEG segment of at most
64 KB, and an ICC profile takes a few KB to a few MB; a TIFF of 1 000 fax
pages has some 20 000 entries. GIF keeps no metadata with its frames, and
BMP has none.

The default takes the photos of a 24 or 33 MP camera; raise it for larger
photos (a 45 MP camera, a phone's 48 MP mode), and memory grows with it.
Converting one image at the default limit, to a width of 100 or at full
size, peaked at 470 MiB at most in our measurements (`package:image`
4.13.1), for a deflate-compressed 32-bit TIFF. A progressive JPEG of four
components at 40 MP peaked at 448 MiB, a JPEG-compressed TIFF at 372 MiB,
a baseline 40 MP JPEG at 130 MiB, and the PNG, WebP and uncompressed TIFF
files at the limit, 16-bit and floating-point ones among them, at 87 to
317 MiB. Metadata at its limits, in files of the 10 MiB
`MEDIA_MAX_FILE_SIZE` allows, peaked at 112 MiB at most (a WebP of 1 000
frames with an ICC profile of 16 KB), and a TIFF at both the pixel and
the metadata limits at 592 MiB. Content other than JPEG, PNG, GIF, WebP,
BMP and TIFF is not converted, whatever the file is named.

Each image a conversion makes is held to `MEDIA_MAX_IMAGE_PIXELS` as
well, counted the same way, before it is made: every frame of a resized
image, the canvas of `Fit.fill`, `Fit.fillMax` and `Fit.crop` (one frame
of 8-bit RGBA), and the channels `greyscale()` and `blur()` convert a
palette image to. `width()` and `height()` keep the aspect ratio of the
upload, so a 159-byte PNG of 1 x 40 000 pixels converted to a width of
100 would make 100 x 4 000 000 pixels: that took 50.6 seconds and
432 MiB, and is now refused in 4 ms. Spatie's resize rules are otherwise
the same; `fit(Fit.max, 100, 100)` converts that file to 1 x 100. A size
below 1 in `width()`, `height()`, `fit()` or `crop()` fails the
conversion with an `ImageConversionException`.

Conversions keep the metadata `package:image` writes: a JPEG conversion
the original's EXIF, its GPS position among it, and ICC profile, a TIFF
one its EXIF, a PNG one its ICC profile; GIF and BMP keep none. A
thumbnail of a 10 MB TIFF of tag values was a JPEG of 9.9 MB.

An isolate runs at most `MEDIA_MAX_CONCURRENT_CONVERSIONS` conversions at
once (2); the others wait their turn. The memory of one conversion can be
taken that many times over: two of those TIFF files at both limits at
once peaked at 1 155 MiB. With `serve --isolates=N` each isolate counts its
own, so N isolates can run 2 x N conversions at once.
`activeImageConversions` tells how many are running.

## Commands

| Command | What it does |
| :-- | :-- |
| `media:regenerate [modelType] [--ids=1,2] [--only=thumb] [--only-missing]` | Generates the conversions again, after their definitions changed |
| `media:clean [--disk] [--dry-run] [--force]` | Deletes conversions no model defines any more and media directories without a row |

## Settings

| Variable | Default | |
| :-- | :-- | :-- |
| `MEDIA_DISK` | `public` | The disk of collections that choose none |
| `MEDIA_MAX_FILE_SIZE` | `10485760` | The largest file, in bytes |
| `MEDIA_MAX_IMAGE_PIXELS` | `40000000` | The most pixels an image may declare for its conversions, counted as 8-bit RGBA |
| `MEDIA_MAX_IMAGE_FRAMES` | `1000` | The most frames an image may hold for its conversions |
| `MEDIA_MAX_CONCURRENT_CONVERSIONS` | `2` | Conversions an isolate runs at once |
| `MEDIA_QUEUE` | the default queue | The queue of conversion jobs |
| `QUEUE_CONVERSIONS_BY_DEFAULT` | `true` | Queue conversions that do not say `nonQueued()` |
| `MEDIA_PREFIX` | none | A directory in front of every media directory |
| `MEDIA_VERSION_URLS` | `false` | Appends `?v=<updated_at>` to URLs |
| `MEDIA_CHECK_NAME_MATCHES_CONTENT` | `true` | Refuses a file whose name and content disagree when either is a page or XML ([Names and content types](#names-and-content-types)) |

## Laravel media

`bench/interop/medialibrary.sh` runs Laravel 12 with
spatie/laravel-medialibrary 11.23 and Daravel on one SQLite database and
one public disk. Spatie's migration creates the table; each reads the
other's rows, custom properties and conversions (same sizes), serves them
at the same URLs, and deletes them with their files. A model's
`model_type` is its morph class (`App\Models\Post` by default, or the
`Relation.morphMap()` alias), as Laravel stores it.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `php artisan media-library:regenerate` | `dartisan media:regenerate` | `MediaRegenerateCommand` |  |
| `php artisan media-library:clean` | `dartisan media:clean` | `MediaCleanCommand` |  |
