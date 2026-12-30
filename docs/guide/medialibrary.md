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

`migrate:rollback` and `migrate:reset` drop the `media` table only when it is
empty: one with rows may be Laravel's. It stays then, and the output has the
statement that drops it. After a `migrate:reset` and a `migrate` the numbers of
your models begin at 1 again, and a new post gets the media of the old one with
its number. To begin anew use `migrate:fresh`, which drops every table.

## Models

A model with media mixes in `InteractsWithMedia` and lists a
`MediaObserver`, which deletes its media and their files with it. They go
before the row does, so an observer whose `deleting` can cancel the delete
comes before it in the list. Add the
model to `withModels(...)` so queued conversions can load it. The
`media` relation (`InteractsWithMedia.mediaRelation`, Spatie's `media()`)
lets a query load the media of its models together (see
[Reading and deleting](#reading-and-deleting)).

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

`query()` and `findOrFail` are two of the statics `make:model` writes.

`registerMediaConversions` gets the media the conversions are for. While a
file is added, it is also called with the media not saved yet, to check the
conversion queue before anything is stored. That media has no `id`, and
reading it throws: look at `media.exists` first.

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

`addMediaFromBytes(bytes, fileName: ...)`, `addMediaFromPath(path)`,
`addMediaFromDisk(path, disk: ...)`, `addMediaFromStream(stream,
fileName: ...)`, `addMediaFromBase64(data)` and `addMediaFromUrl(url)`
add files from elsewhere.
`toMediaCollection(collection, disk)` stores the file on the collection's
disk (`useDisk('s3')`), else on `MEDIA_DISK`. Every instance of a
clustered application must see that disk: with `APP_CLUSTERED=true`, or
in production with it unset, a server warns when `MEDIA_DISK` keeps its
files on one machine ([Several replicas](deployment.md#several-replicas)).

An upload, a local path, a stream and a file of another disk are streamed
to the disk, never held whole in memory: only their first 64 KiB are kept
to read the type from the content. A file `addMediaFromDisk` takes from
the disk the media go to is copied there (`Disk.copy`), not read through
the application. Each of them stays where it was: the media library
copies, it does not move. Conversions still read the stored image back to
convert it.

`addMediaFromPath`, `addMediaFromDisk` and `addMediaFromStream` read their
source, and its type, when `toMediaCollection` runs, not before.
`addMediaFromStream` reads its stream once, and names the file `text.txt`,
as Spatie does, unless given a `fileName` (a page, SVG or XML stream
needs one: [the name check](#names-and-content-types) refuses it as
`text.txt`). Its size is only known once it
was read, so it stops reading as soon as more than `MEDIA_MAX_FILE_SIZE`
bytes arrive, and deletes what it wrote and the row; the collection's
`acceptsFile` check runs after the stream was written, and a refusal
deletes them too. `addMediaFromBase64(data, allowedMimeTypes: ...,
fileName: ...)` takes base64 with or without a data URI
(`data:image/png;base64,...`), refuses data that is not canonical base64
as Spatie does (`Invalid base64 data provided`) and, given
`allowedMimeTypes`, a type read from the content that is not one of them
(`MimeTypeNotAllowed`; `image/*` allows every image type, as Laravel's
`mimetypes` rule). Its file is named `file` with the extension of that
type unless given a `fileName` (Spatie's is the name of its temporary
file).

A file is refused with `FileCannotBeAdded` when it is larger than
`MEDIA_MAX_FILE_SIZE` (10 MiB; before anything is written when its size is
known), when its collection does not accept it, or
when any part of its name is an extension a web server may run (`php`,
`phtml`, `phar`, `cgi`, `jsp`, ...; `shell.php.jpg` included), when its
name and its content disagree and either is a page or an XML document
(below), or when its name is empty, `.` or `..` once cleaned. File
names are cleaned as Spatie cleans them: control characters removed, spaces
and `#`, `/`, `\` turned into `-`.

### Names and content types

The type in `mime_type` is read from the content. Where a file is served,
its `Content-Type` comes from one of the two:

- **S3** stores the original, and each conversion, with the type read from
  its content, as Spatie sets `ContentType` (see
  [S3 storage](s3.md#using-the-disk)). A file added from the same bucket is
  copied with that type, not the source's.
- **A local disk** has no type of its own: a web server on
  `public/storage` (`dartisan storage:link`, as in Laravel) and
  `Storage.response` send the type of the file's name.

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
file. Then an image named `y.html` is added, and a local public disk serves
it as a page that runs script in the application's origin; S3 still
stores the type of its content.

A collection that accepts `image/svg+xml` or `text/html` still has such
files served inline, and an SVG or a page from a public disk can run
script in the application's origin: serve them from another domain, or as
attachments (`Storage.download`, a temporary URL with
`responseContentDisposition`).

### From a URL

```dart
final media = await (await post.addMediaFromUrl(
  'https://cdn.example.com/photos/holiday.jpg',
  allowedMimeTypes: ['image/jpeg', 'image/png'],
)).toMediaCollection('photos');
```

`addMediaFromUrl(url, allowedMimeTypes: ..., fileName: ...)` downloads a
file, as Spatie's `addMediaFromUrl()`, and guards the request so that a URL
a user gives cannot reach the application's own network (SSRF):

- Only `https://`, unless `MEDIA_DOWNLOADER_ALLOW_HTTP=true` allows
  `http://` too. Another scheme is refused with `InvalidUrl` and Spatie's
  message; so are a URL with a user name or password, one without a host,
  a numeric host not written as an IP address (`2130706433`, `0x7f.1`,
  `127.1`), an IPv6 address with a zone id (`[fe80::1%25eth0]`) and a
  port outside 1 to 65535. Any other port is allowed, as
  Spatie allows it. White space around the URL is ignored.
- The host is resolved before connecting, and refused when any of its
  addresses is not public: loopback, the private ranges, link-local
  (`169.254.169.254`, the cloud metadata service, included), carrier-grade
  NAT `100.64.0.0/10`, the IETF, documentation, benchmarking and 6to4
  relay ranges, multicast, `240.0.0.0/4` and broadcast; for IPv6, every
  address outside global unicast `2000::/3` (`::`, `::1`, `fc00::/7`,
  `fe80::/10`, `ff00::/8` among them) or in its IETF and documentation
  ranges, and IPv6 addresses that wrap such an IPv4 address
  (`::ffff:10.0.0.1`, `::ffff:0:10.0.0.1`, NAT64 `64:ff9b::/96`, 6to4).
- The connection goes to the addresses that were checked, without
  resolving the name again, so DNS cannot answer with another address in
  between. Over TLS the certificate is checked for the host name, which is
  also sent as SNI and in the `Host` header. A connection that fails, is
  refused or runs out of time is closed, its TLS handshake included.
- Redirects are followed, at most 5 as Guzzle (and so Spatie's
  `HttpFacadeDownloader`), each checked as the first URL; `https://` to
  `http://` only when `http://` is allowed.
- No proxy from the environment is used and no compression is asked for;
  a response with a `Content-Encoding` other than `identity` is refused, so
  nothing is decompressed.

A host that is not found or not public, a refused redirect, a status
other than 2xx, a `206` that holds only part of the file, a compressed
response, a failed connection or TLS
handshake, and a download that takes longer than `MEDIA_DOWNLOADER_TIMEOUT`
(30 s, from the call to the end of the body; each connection and its TLS
handshake get `MEDIA_DOWNLOADER_CONNECT_TIMEOUT`, 10 s) throw
`UnreachableUrl`, a
`FileCannotBeAdded`. Its message is Spatie's (``Url `...` cannot be
reached``) with the URL as given but without its query, fragment, user
name or password, which may hold secrets; its `reason` tells why (`the
host has an address that is not public`, `the server answered with status
404`, ...) for the logs. Neither names an address the host resolved to,
and the media library logs nothing of it.

`addMediaFromUrl` returns once the answer is in and its first 64 KiB are
read. The type is read from them, never from `Content-Type`, and checked
against `allowedMimeTypes` (`MimeTypeNotAllowed`). `image/*` takes
`image/svg+xml` too, and an SVG served inline from a public disk can run
script in the application's origin: list the image types you want, or
serve such files as attachments. A `Content-Length` over
`MEDIA_MAX_FILE_SIZE` is refused before the body is read; the rest is
streamed to the disk by `toMediaCollection`, which stops reading, and
deletes what it wrote and the row, as soon as more than
`MEDIA_MAX_FILE_SIZE` bytes arrive. Call `toMediaCollection` right away:
the time limit runs from `addMediaFromUrl`, and the connection is closed
when `toMediaCollection` is done. A response with neither a
`Content-Length` nor chunked encoding ends when its connection does, so
it cannot be told apart from one cut short: such a file is stored as far
as it arrived.

The file is named as Spatie names it, unless given a `fileName`: the last
segment of the URL's path, decoded (`+` is a space), `file` when it is
empty, and when it has no `.`, a `.` and the subtype of its type
(`photo.jpeg` for a JPEG). An SVG is named `logo.svg+xml` so, a name of no
known type, which [the name check](#names-and-content-types) refuses: give
it a `fileName`. A name that is empty, `.` or `..` once cleaned is refused,
as it is for any file.

### Straight to S3

A large file need not pass through the server: the client uploads it to
the bucket with a presigned form, then hands back a token, and the
application adds the file as any other. This is Daravel's own; Spatie's
media library has no direct upload.

<!-- include: packages/daravel_medialibrary/test/guide_examples_test.dart#media-direct-upload -->
```dart
// routes/api.dart
void directUploadRoutes(Router router) {
  // 1. The client asks for a ticket for its file.
  router.post('/posts/{post}/uploads', (request) async {
    final data = await request.validate({
      'name': Rules.required().string().max(255),
      'size': Rules.required().integer().min(0),
    });
    final upload = await MediaLibrary.presignUpload(
      fileName: data.string('name'),
      size: data.integer('size'),
      disk: 's3',
    );
    return upload.toJson(); // method, url, fields, token, expires_at
  });

  // 2. It posts the file to the bucket with the form, then hands back the
  // token.
  router.post('/posts/{post}/attachments', (request) async {
    final post = await Post.findOrFail(request.param<int>('post'));
    final data = await request.validate({'token': Rules.required().string()});
    try {
      final media = await (await post.addMediaFromPresignedUpload(
        data.string('token'),
      )).toMediaCollection('attachments');
      return {'id': media.id, 'download': media.temporaryUrl()};
    } on FileCannotBeAdded catch (error) {
      // A token changed or expired, a file missing, too big, of a type
      // the collection refuses, or added already.
      return Response.json({'message': error.message}, status: 422);
    }
  });
}
```
<!-- /include -->

`MediaLibrary.presignUpload(fileName: ..., size: ..., disk: ...,
expiresIn: ...)` refuses a `size` over `MEDIA_MAX_FILE_SIZE`, and a file
name `toMediaCollection` refuses, with `FileCannotBeAdded`, and a disk that
cannot presign a form (anything but an S3 disk of `daravel_s3`, or a
`Storage.fake()` disk in tests) with a `StorageException`. Its ticket
holds:

- a form (`url` and `fields`, sent as in
  [Direct uploads](s3.md#capping-the-size-a-post-form)) for the key
  `_media_staging/<uuid>/<file name>` and no other, which the bucket takes
  until `expires_at` (15 minutes by default) and only up to `size` bytes;
  the staged file is private, whatever the disk's visibility;
- a `token`, signed with a key derived from the application key for
  this use only: it names the disk, the key, the file name, the size and
  the expiry, which the client can read but not change, and nothing else
  made with the application key (a `Crypt` payload, an encrypted cast of
  a Laravel application sharing the key) is taken for one. A token keeps
  working after `APP_KEY` changes as long as the old key is in
  `APP_PREVIOUS_KEYS`. `expiresIn` is rounded up to a whole second, and
  must be at least 2 seconds.

`addMediaFromPresignedUpload(token)` throws `InvalidUploadToken` (a
`FileCannotBeAdded`) for a token that was changed, made with an unknown
key, or is past its expiry by `Clock`; the upload must be added before it
expires, so give `expiresIn` room for both. `toMediaCollection` then:

- stores the media on the upload's disk only: a collection with
  `useDisk(...)` of another disk, or another `disk` argument, is refused;
  a collection without a disk takes the upload's;
- refuses the token a second time: the media takes the upload's UUID,
  which the `media` table keeps unique, so even two requests at once add
  it once; the others get `FileCannotBeAdded`. This needs the unique
  index on `media.uuid` of Daravel's and Spatie's migrations: a table
  made without it gets no such guard against two requests at once. A
  table upgraded from Spatie v7 usually has none (v8's upgrade adds
  `uuid` as a nullable `char(36)` without an index): add a unique index on
  `media.uuid` before using direct uploads. Once
  that media is deleted the UUID is free again, and until
  the token expires a file posted again with its form can be added
  again;
- reads the staged file's size and first 64 KiB: more bytes than `size`
  or `MEDIA_MAX_FILE_SIZE`, or a type (read from the content, never from
  the name or a header) the collection does not accept, is refused;
- copies it to the media's path, stored with the type read from the
  staged file's content (the staged object has the form's), and checks
  the copy the same way, since the form still works and the staged file
  could be replaced in between: a copy of another type is refused, as it
  was stored with the type checked before; then deletes the staged file
  and runs or queues the conversions.

A refusal leaves no row and no media file. The staged file stays where it
was, as does a file uploaded and never added: give the bucket a lifecycle
rule that deletes `_media_staging/` (under the disk's `root`, if it has
one) after a day. The token is not tied to a user or a model; authorize
both routes as any upload.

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
`media.temporaryUrl()` is a link to a private file that works for
`MEDIA_TEMPORARY_URL_DEFAULT_LIFETIME` (5 minutes), or until
`expiration:`, as Spatie's `getTemporaryUrl()`: of a conversion with
`conversion: 'thumb'` (on the conversions disk), and with
`responseContentType:` or `responseContentDisposition:` for an S3 disk to
answer with. A disk without temporary URLs, such as the local disks,
throws a `StorageException`.
`getFirstMediaUrl` returns the collection's `useFallbackUrl(...)`, or `''`,
when the collection is empty. `Media.setNewOrder([3, 1, 2])` numbers the
media in that order from 1 (or from its second argument), as Spatie's
`setNewOrder`.

`media.setAttr('file_name', 'new-name.jpg')` and `await media.save()` rename
the file on its disk and its conversions too, as in Spatie. The new name is
cleaned and checked as that of an upload (`FileCannotBeAdded`). In a
transaction the files under the old name go when it commits. A query
(`Media.query().where(...).update(...)`) and `saveQuietly()` change the row
alone.

Each of these reads is a query of its own, so a page of 20 models runs 20
of them. Load the `media` relation with the page instead, as Spatie reads
a loaded `media` relation: `getMedia`, `hasMedia`, `getFirstMedia`,
`getLastMedia`, `getFirstMediaUrl` and `getFirstMediaPath` then answer
from it without a query, sorted by the order column, then the id. A
media without an order column comes first, as SQLite and MySQL sort it;
PostgreSQL's query puts it last (the media library always fills the
column).

<!-- include: packages/daravel_medialibrary/test/guide_examples_test.dart#media-page -->
```dart
final page = await Post.query().with_(['media']).paginate(perPage: 20);
final thumbs = [
  for (final post in page.items)
    await post.getFirstMediaUrl('cover', 'thumb'),
];
```
<!-- /include -->

The page runs three queries: the posts, their count and their media. A first
page that is not full runs two, as it needs no count. With
`Model.automaticallyEagerLoad` on, the first of these reads on a model
that declares the relation loads it for every model of its query at
once; a query's own `withRelationshipAutoloading()` is not seen by these
reads, only the global setting.

Adding and deleting media through the model (`toMediaCollection`,
`deleteMedia`, `clearMediaCollection`, `clearMediaCollectionExcept`,
`deleteAllMedia`) keeps its loaded relation up to date. Media changed in
any other way, through another instance of the model or a `Media` of its
own, are seen after `load(['media'])`; until then
`clearMediaCollection` and `clearMediaCollectionExcept` delete only the
media the relation holds, as Spatie's do. A single-file or
`onlyKeepLatest` collection counts its media in the database, as Spatie
does with a fresh model, so it keeps its limit whatever is loaded.
The file that was just added always stays, also when `setOrder` puts it
before the others; of those the last in order stay. One that still waits for
its file does not count, for its upload may fail: such a collection then
holds one more until the next file is added.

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
| `format(ImageFormat.png)` | PNG, GIF, BMP or TIFF instead of JPEG |
| `keepOriginalImageFormat()` | JPEG, PNG and GIF keep their format, WebP and AVIF become JPEG; the conversion's `format` from any other file |
| `greyscale()`, `blur(10)` | Filters |

JPEG, PNG, GIF, WebP, BMP and TIFF files are converted, after their EXIF
rotation is applied. WebP and AVIF cannot be written: `package:image` has
no encoder for them.

Conversions run on the queue (`PerformConversionsJob`, on `MEDIA_QUEUE`)
unless they say `nonQueued()` or `QUEUE_CONVERSIONS_BY_DEFAULT=false`; on
the `sync` queue they run at once. The image work itself runs on a worker
of the framework's `Concurrency` pool, so a large photo does not hold up
the requests beside it. The conversions of a media made at the same time
decode the original once and are each made from that image, byte for byte
as they would be on their own: in our measurements, an upload of a 24 MP
JPEG with three conversions (`fit(Fit.crop, 300, 200)`, `width(800)`,
`width(1600)`) took 1.8 s instead of 4.3 s, the process peaking at 173 to
191 MiB instead of 264 to 269 MiB. Eight such uploads at once took 7.9 s
instead of 17.6 s. Their peak was 494 to 576 MiB in one run of three
processes and 450 to 504 MiB in another, against 463 to 485 MiB before and
435 to 476 MiB for the same code with a turn for each conversion: the
ranges overlap, and what raised the higher ones was not isolated.

### Limits

A file of one megabyte can declare 16 000 x 16 000 pixels: decoding it took
2 seconds and 2 GiB of memory. So the size of an image is read from its
header first, and an image that declares more than `MEDIA_MAX_IMAGE_PIXELS`
pixels (40 million) or more than `MEDIA_MAX_IMAGE_FRAMES` frames (1 000) is
not decoded. Its conversions fail with `ImageTooLargeException` (an
`ImageConversionException`) as any failing conversion does: the original
stays stored, a `nonQueued()` conversion makes `toMediaCollection` throw,
and a queued one fails its job at once, without being tried again. So does
any other `ImageConversionException`, a damaged file among them: the same
file fails the same way on every try. An `Error` that `package:image`
throws on a file is one too (`ImageLibraryException`, logged as a warning
with the error's type), also when its decoder has wrapped the error in an
`ImageException` of `Invalid image data: ...`. Running out of memory or
stack is not, wrapped so or not, and the job is tried again, when the
error reaches the conversion: `package:image` catches some errors itself
(reading a TIFF's directories, a GIF, EXIF or a compressed TIFF strip),
and those fail as a damaged file does. What `package:image` refuses past
its own pixel limits, which only decoding reaches (more than four samples
a pixel in a TIFF, for one), is an `ImageTooLargeException` too; a limit
it names that is not `MEDIA_MAX_IMAGE_PIXELS` (a TIFF tile's JPEG frame
larger than its tile) makes a damaged file. A full
queue of turns (`ConversionQueueFullException`) or a conversion past
`MEDIA_CONVERSION_TIMEOUT` is tried again as the job's tries allow.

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
  to), and so does the EXIF of a TIFF or a WebP;
- the directories of a TIFF, or of the EXIF of a JPEG or WebP, and their
  values come to more than the bytes that hold them, 64 KiB aside: they
  share their values. EXIF is read as `package:image` reads it: a TIFF
  file's from its start, a WebP's EXIF chunk, and every APP1 segment of
  EXIF a JPEG decoder reads, in a file or in the JPEG tiles of a TIFF;
  each entry where the reader is left after the one
  before (8 bytes on after an unknown type), the EXIF, GPS and
  interoperability directories followed to the end of the bytes, and the
  directories of earlier segments of a JPEG read again from each later
  one, as the reader keeps them; the values the segments of a stream read
  count against the bytes of those segments;
- its directories hold more than 65 536 entries, or its EXIF does as the
  EXIF reader reads it, each sub-directory it tries counting as one too:
  a WebP's counted once for each frame, a JPEG's in all of its segments
  and all the tiles of a TIFF, twice for a JPEG the decoder decodes
  again;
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

Within the pixel limit a long side still costs time, since decoding and
writing go row by row: a PNG of 1 x 40 000 000 pixels took about 20
seconds. So an image with a side longer than 65 535 pixels (the most a
JPEG or a GIF can hold) is not converted, whether the file declares it or
a conversion would make it (`ImageTooLargeException`, before it is decoded
or made). A progressive JPEG goes over its frame once for each scan, so a
small file of many scans takes long to decode: a JPEG with more scans than
its size allows, at most 16 times `MEDIA_MAX_IMAGE_PIXELS` pixels scanned,
is refused before it is decoded. Each scan counts the 8 x 8 blocks of the
components its header names, as many times as it names each, padded to
whole MCUs as the decoder lays them out, and at least the blocks of the
image: 16 scans of a grey 40 MP image, 64 of a 10 MP one. A scan of all
three components of a 4:2:0 photo counts one and a half times its pixels,
so a 40 MP one in libjpeg's 10 progressive scans fits; a CMYK progressive
JPEG in libjpeg's 18 scans goes over its pixels 24 times, and fits up to
about 26.7 MP. With a restart interval, the decoder goes over every MCU of
an interval whatever the size of the frame, so each scan counts its MCUs
rounded up to whole intervals; a real file overhangs by less than one. A
baseline JPEG that the decoder decodes twice (a second scan after a first
of every component) counts its first scan once more and its frame as three
scans. An AC scan of a progressive JPEG whose spectral range runs past the
63 coefficients of a block (the decoder's table goes up to the 79th)
counts its blocks that many times over 63: one from the 1st to the 79th,
79/63 times. The segments are read once, in order, as the decoder reads
them, so what they carry (an EXIF thumbnail, a comment) is passed over;
after a marker the decoder does not know, the walk steps back three bytes
where the decoder does (when the segment ends in what reads as a marker)
and ends where the decoder would fail, and it ends at the end of image:
what follows it (the video of a motion photo, a second image) is not
counted. A Huffman table whose values run past its segment, which the
decoder would read from the bytes after it (2 MB of such tables took about
6 seconds), fails the conversion as a damaged file
(`ImageConversionException`) before it is decoded. Checking a file takes
time in proportion to its size: a megabyte of segments made to be slow to
walk took well under a second in our measurements. The progressive JPEGs
of cameras and encoders have 5 to 12 scans. A JPEG-compressed TIFF holds a
JPEG stream in each of its tiles or strips, which `package:image` decodes
with up to 100 scans each: their scans are counted the same way, each on
its own frame (of at most the tile's pixels, which the decoder holds it
to), and share that one budget for the whole file. Each tile's frame
counts as three scans more, since decoding lays out, transforms and writes
all of its blocks once, and the frames of tiles add up where a JPEG file
has one: 13 scans of tile-sized grey progressive frames fit, where a JPEG
file takes 16. A tile that lies outside the bytes given, and tiles whose
bytes come to more than the file holds (tiles that share their bytes), are
refused before they are counted. `convertImage` and `convertImageSync`
given a view of part of a larger buffer decode a copy of it, since
`package:image` reads some strips (deflate, JPEG) from the buffer behind
the bytes it is given.

Conversions keep the metadata `package:image` writes: a JPEG conversion
the original's EXIF, its GPS position among it, and ICC profile, a TIFF
one its EXIF, a PNG one its ICC profile; GIF and BMP keep none. A
thumbnail of a 10 MB TIFF of tag values was a JPEG of 9.9 MB.

An isolate converts at most `MEDIA_MAX_CONCURRENT_CONVERSIONS` media at
once (2), each in one turn for all of its conversions made at that time;
the others wait their turn. A media is one turn, so an upload waits for
every conversion of each media ahead of it, not for one conversion of
each. `activeImageConversions` tells how many turns are running. With
`serve --isolates=N` each isolate counts its own, so N isolates can run
2 x N turns at once.

A turn holds the decoded original and the conversion being made from it.
`greyscale()` and `blur()` change the image they are given, so a
conversion that runs one of them on the decoded original itself, before
anything that makes a new image (a resize, a cut or a canvas), runs after
the other conversions of its media, on the original. When a media has
several such conversions, each of them but the last to run works on a copy
of the decoded original, so while it runs its turn holds the original
twice. The files are still written in the order the conversions are
defined, and a conversion that fails still ends the ones defined after it
and leaves those defined before it written, whichever ran first. The
memory of one turn can be taken `MEDIA_MAX_CONCURRENT_CONVERSIONS` times
over: in 1.28, where each conversion had a turn of its own, two of those
TIFF files at both limits at once peaked at 1 155 MiB. A turn makes one
conversion at a time from its decoded original, as each of those turns
did, and one that copies the original for a second filter holds that copy
more; this was not measured again.

Waiting turns are served in two lanes. The urgent lane holds the
conversions someone is waiting for: the `nonQueued()` conversions of an
upload, which `toMediaCollection` waits for, and
`MediaLibrary.performConversions` called by the application (unless it
passes `urgent: false`), and the queued conversions of an upload that the
`sync` queue runs while the upload waits (in a transaction with
`QUEUE_AFTER_COMMIT`, when it commits). The background lane holds every
other `PerformConversionsJob` and `media:regenerate`. Each lane is first
come first served, and the next free turn goes to the urgent lane, but
while background turns wait, at most four urgent turns in a row go ahead
of them: the fifth goes to the background turn that has waited longest. A
steady stream of uploads slows `media:regenerate` down but cannot stop it.
A `convertImage` call takes an urgent turn.

`MEDIA_CONVERSION_MAX_QUEUE` (64) bounds the turns that may wait in an
isolate: past it the conversions of a media fail at once with
`ConversionQueueFullException`, those of an upload before it is stored
(below), those of a stored media before its original is read. `none` (or
0) sets no limit, so every media waits for its turn as in 1.28. In code
the limit is `MediaLibraryConfig(maxQueuedConversions:)`, where null sets
no limit and 0 is a limit that lets no turn wait. A waiting `convertImage`
call counts against the limit, since it holds its image in memory as a
waiting media holds its original, but it is never refused itself: it has
no setting of its own, and was not refused in 1.28.
`MEDIA_CONVERSION_TIMEOUT` (in seconds; 120 by default, 0 for no limit)
bounds the conversions of one media once they have their turn (the wait
for a worker of the framework's pool included, not the wait for the
turn, which `MEDIA_CONVERSION_MAX_QUEUE` bounds): past it they fail with
a `TimeoutException`, and the worker converting is stopped (its isolate
is killed, and a new one takes its place). It is a backstop for a file
whose decoding takes long in a way the checks above do not foresee. Two
minutes is some 30 times what the conversions of a media at the default
`MEDIA_MAX_IMAGE_PIXELS` took in our measurements (2.5 to 3.7 seconds for
three to five conversions of a 40 MP photo); raise it with the pixel
limit, or set 0 for no limit, as in 1.29. In code the limit is
`MediaLibraryConfig(conversionTimeout:)`, where null sets no limit. A
`convertImage` call has no limit. The job of queued conversions may take a
minute more than the limit, for the wait and the files, and an hour without
one; `queue:work --timeout` goes before that. At the defaults that is 180 seconds,
above the 90 of `QUEUE_RETRY_AFTER`, so each worker logs one warning (`may run for
180s`). The job does not run twice for that, since the worker keeps it reserved; to
be rid of the warning, set `QUEUE_RETRY_AFTER` above it, to 200, say. With the wait
bounded by the queue alone, a `nonQueued()` upload behind files that each run to the timeout
waits for all of them, two at a time: at the defaults up to 32 x 120
seconds, about an hour. `HTTP_REQUEST_TIMEOUT` (30 seconds by default)
answers the request by then, while its conversions go on waiting for
their turn.

A late conversion fails as any failing conversion does: the original stays
stored, a `nonQueued()` conversion makes `toMediaCollection` throw, and a
queued one fails that attempt of its job. A refused one fails the same
way, but an upload is checked before anything of it is stored: when the
conversions it makes while it is added (its `nonQueued()` ones, and its
queued ones when the default queue connection is `sync`) would find the
queue full, `toMediaCollection` throws `ConversionQueueFullException`
before the media's row and file are written, and before the collection's
size limit removes an older media. An upload that passes the check is not
refused later: those conversions then wait for their turn however many
turns wait, so only uploads already past the check, and `convertImage`
calls, which are never refused, take the queue over its limit. Uploads
past the check that wait for a commit (`QUEUE_AFTER_COMMIT`) are among
them. Whether queued conversions run while the upload is added is read
from the default queue connection: a `Queue.route` of
`PerformConversionsJob` to another connection is not seen, and a queue
worker runs a job marked for the `sync` queue as any other. In a request,
`ConversionQueueFullException` is answered `503 Service Unavailable` with
a `Retry-After` of 1 to 3 seconds, as hashing's full queue is
(`HashingSaturatedException`); a 503 from an upload means nothing of it
was stored, and the client can send it again. Spatie's media library has
neither setting (its only timeout, `ffmpeg_timeout`, is for video
thumbnails): there PHP's own worker count bounds the conversions. With two
turns, the last of 64 waiting media of 24 MP photos with three conversions
waits about a minute; each waiting media holds its original in memory.

## Commands

| Command | What it does |
| :-- | :-- |
| `media:regenerate [modelType] [--ids=1,2] [--only=thumb] [--only-missing]` | Generates the conversions again, after their definitions changed |
| `media:clean [--disk] [--dry-run] [--force]` | Deletes conversions no model defines any more and media directories without a row; in production only with `--force` |

`media:clean` may run while files are added. It deletes a directory only when
it is named after an id that no row of `media` has, whatever disk that row
names, and looks like one of the library: exactly one file, and beside it
nothing but `conversions` and Spatie's `responsive-images`. One with a file
written within the last hour stays too, since the row of an upload in a
transaction is not to be seen before the commit; the next run takes it. Each
directory without a row that stays is listed as `Left`, with the reason.
Conversions on a disk of their own (`conversions_disk`) have no file beside
them, so what is left of them there is deleted by hand.

> **A directory of another application that looks exactly like one of the
> library is deleted.** `2024/report.pdf`, alone in `2024/`, is a media whose
> row is gone as far as the command can see. On a disk that holds more than
> media, give the library a directory of its own with `MEDIA_PREFIX` from the
> start (files that are there do not move with it), or a disk of its own, and
> look at `--dry-run` first.

## Settings

| Variable | Default | |
| :-- | :-- | :-- |
| `MEDIA_DISK` | `public` | The disk of collections that choose none |
| `MEDIA_MAX_FILE_SIZE` | `10485760` | The largest file, in bytes |
| `MEDIA_MAX_IMAGE_PIXELS` | `40000000` | The most pixels an image may declare for its conversions, counted as 8-bit RGBA |
| `MEDIA_MAX_IMAGE_FRAMES` | `1000` | The most frames an image may hold for its conversions |
| `MEDIA_MAX_CONCURRENT_CONVERSIONS` | `2` | Media an isolate converts at once ([Limits](#limits)) |
| `MEDIA_CONVERSION_MAX_QUEUE` | `64` | Conversion turns that may wait in an isolate; `none` for no limit |
| `MEDIA_CONVERSION_TIMEOUT` | `120` | Seconds the conversions of one media may take once they have their turn; 0 for no limit |
| `MEDIA_QUEUE` | the default queue | The queue of conversion jobs |
| `QUEUE_CONVERSIONS_BY_DEFAULT` | `true` | Queue conversions that do not say `nonQueued()` |
| `MEDIA_PREFIX` | none | A directory in front of every media directory |
| `MEDIA_VERSION_URLS` | `false` | Appends `?v=<updated_at>` to URLs |
| `MEDIA_DOWNLOADER_ALLOW_HTTP` | `false` | `addMediaFromUrl` downloads `http://` URLs too |
| `MEDIA_DOWNLOADER_CONNECT_TIMEOUT` | `10` | Seconds to open each connection of `addMediaFromUrl`, its TLS handshake included |
| `MEDIA_DOWNLOADER_TIMEOUT` | `30` | Seconds a download of `addMediaFromUrl` may take in all |
| `MEDIA_TEMPORARY_URL_DEFAULT_LIFETIME` | `5` | Minutes `media.temporaryUrl()` works without an `expiration` |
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
