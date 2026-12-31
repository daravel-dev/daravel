import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;

import 'collection.dart';
import 'conversion.dart';
import 'file_adder.dart';
import 'loaded_media.dart';
import 'media.dart';
import 'media_library.dart';
import 'presigned_upload.dart';
import 'url_download.dart';

/// Files attached to a model (Spatie's `InteractsWithMedia`). Daravel has
/// no boot hooks, so the model also lists a [MediaObserver], which deletes
/// the media with the model:
///
/// ```dart
/// final class User extends Model with InteractsWithMedia {
///   static final ModelDefinition<User> definition = ModelDefinition<User>(
///     table: 'users',
///     factory: User.new,
///     observers: [MediaObserver<User>()],
///   );
///
///   @override
///   void registerMediaCollections() {
///     addMediaCollection('avatars').singleFile();
///   }
///
///   @override
///   void registerMediaConversions([Media? media]) {
///     addMediaConversion('thumb').fit(Fit.crop, 200, 200).nonQueued();
///   }
/// }
/// ```
base mixin InteractsWithMedia on Model {
  final List<MediaCollection> _collections = [];
  final List<Conversion> _conversions = [];
  bool _preservingMedia = false;

  /// Declares the collections with [addMediaCollection].
  void registerMediaCollections() {}

  /// Declares the conversions with [addMediaConversion]; [media] is the
  /// file they are for, when there is one. While a file is added, it is
  /// also called with the media not saved yet, to check the conversion queue
  /// before anything is stored: it has no `id` then, and reading it throws, so
  /// look at `media.exists` first.
  void registerMediaConversions([Media? media]) {}

  /// Declares the collection [name].
  MediaCollection addMediaCollection(String name) {
    final collection = MediaCollection(name);
    _collections.add(collection);
    return collection;
  }

  /// Declares the conversion [name].
  Conversion addMediaConversion(String name) {
    final conversion = Conversion(name);
    _conversions.add(conversion);
    return conversion;
  }

  /// The declared collections.
  List<MediaCollection> get mediaCollections {
    _collections.clear();
    registerMediaCollections();
    return List.unmodifiable(_collections);
  }

  /// The collection [name]; an unrestricted one when it was not declared,
  /// as Spatie accepts any collection name.
  MediaCollection mediaCollection(String name) =>
      mediaCollections.where((c) => c.name == name).firstOrNull ??
      MediaCollection(name);

  /// The declared conversions for [media].
  List<Conversion> mediaConversions([Media? media]) {
    _conversions.clear();
    registerMediaConversions(media);
    return List.unmodifiable(_conversions);
  }

  /// The `media` relation (Spatie's `media()` relation): list it in the
  /// model's definition so `with_(['media'])` and `load('media')` work,
  /// and [getMedia], [hasMedia], [getFirstMedia], [getLastMedia],
  /// [getFirstMediaUrl] and [getFirstMediaPath] answer from it without a
  /// query once it is loaded:
  ///
  /// ```dart
  /// static final ModelDefinition<Post> definition = ModelDefinition<Post>(
  ///   table: 'posts',
  ///   factory: Post.new,
  ///   observers: [MediaObserver<Post>()],
  ///   relations: {'media': InteractsWithMedia.mediaRelation},
  /// );
  ///
  /// final posts = await Post.query().with_(['media']).paginate();
  /// ```
  static Relation<Model> mediaRelation() =>
      MorphMany<Media>(() => Media.definition, morphName: 'model');

  /// Adds an uploaded file. It is streamed to the disk; its type is the
  /// one read from its content ([UploadedFile.mimeType]).
  FileAdder addMedia(UploadedFile file) => streamingFileAdder(
    this,
    fileName: file.clientName,
    size: file.size,
    mimeType: file.mimeType,
    open: file.openRead,
  );

  /// Adds [bytes] as a file named [fileName].
  FileAdder addMediaFromBytes(List<int> bytes, {required String fileName}) {
    final data = Uint8List.fromList(bytes);
    return FileAdder(
      this,
      fileName: fileName,
      size: data.length,
      mimeType: detectMimeType(
        data.length > UploadedFile.headerLength
            ? Uint8List.sublistView(data, 0, UploadedFile.headerLength)
            : data,
      ),
      read: () async => data,
    );
  }

  /// Adds the bytes of [stream] (Spatie's `addMediaFromStream()`), named
  /// [fileName] (`text.txt`, as Spatie, unless given).
  ///
  /// The stream is read once, by [FileAdder.toMediaCollection], and
  /// written to the disk as it arrives: its type is read from its first
  /// bytes, its size counted, and it stops being read, with nothing left
  /// stored, as soon as it passes `MEDIA_MAX_FILE_SIZE`.
  FileAdder addMediaFromStream(
    Stream<List<int>> stream, {
    String fileName = 'text.txt',
  }) {
    var opened = false;
    return streamingFileAdder(
      this,
      fileName: fileName,
      open: () {
        if (opened) {
          throw StateError('The stream of addMediaFromStream() was read.');
        }
        opened = true;
        return stream;
      },
    );
  }

  /// Adds the file encoded in [base64data] (Spatie's
  /// `addMediaFromBase64()`), with or without a data URI in front
  /// (`data:image/png;base64,...`), named [fileName] (`file` and the
  /// extension of its type unless given).
  ///
  /// Refuses with [FileCannotBeAdded] data that is not canonical base64
  /// (as Spatie, decoding and encoding again must give it back), and, with
  /// [MimeTypeNotAllowed] when [allowedMimeTypes] is not empty, a file
  /// whose type, read from its content, is not one of them (`image/*`
  /// allows every image type, as Laravel's `mimetypes` rule).
  FileAdder addMediaFromBase64(
    String base64data, {
    List<String> allowedMimeTypes = const [],
    String? fileName,
  }) {
    var data = base64data;
    // RFC 2397: data:[<mediatype>][;base64],<data>
    final marker = data.indexOf(';base64');
    if (marker >= 0) {
      final comma = data.indexOf(',', marker);
      data = comma < 0 ? '' : data.substring(comma + 1);
    }
    Uint8List bytes;
    try {
      bytes = base64.decode(data);
    } on FormatException {
      throw FileCannotBeAdded('Invalid base64 data provided');
    }
    if (base64.encode(bytes) != data) {
      throw FileCannotBeAdded('Invalid base64 data provided');
    }
    final mimeType = detectMimeType(
      bytes.length > UploadedFile.headerLength
          ? Uint8List.sublistView(bytes, 0, UploadedFile.headerLength)
          : bytes,
    );
    guardMimeType(mimeType, allowedMimeTypes);
    final extension = extensionForMimeType(mimeType);
    return FileAdder(
      this,
      fileName: fileName ?? (extension == null ? 'file' : 'file.$extension'),
      size: bytes.length,
      mimeType: mimeType,
      read: () async => bytes,
    );
  }

  /// Downloads the file at [url] (Spatie's `addMediaFromUrl()`), guarded
  /// against requests to the application's own network.
  ///
  /// The [url] is taken without the white space around it. Only
  /// `https://` URLs, and `http://` with `MEDIA_DOWNLOADER_ALLOW_HTTP`;
  /// other schemes, a user name or password in the URL, a port outside 1
  /// to 65535 and a numeric host not written as an IP address are refused
  /// with [InvalidUrl]. Any other port is allowed, as Spatie. The host is
  /// resolved first, and the download refused when any of its addresses
  /// is not public (loopback, private, link-local and cloud metadata,
  /// carrier-grade NAT, multicast, reserved; for IPv6, anything outside
  /// global unicast `2000::/3` or in its special ranges, and addresses
  /// wrapping such an IPv4 address); the connection then goes to those
  /// addresses without resolving the name again, the TLS certificate
  /// checked for the host name. Redirects are followed, at most 5, each
  /// vetted the same way; `https://` to `http://` only when `http://` is
  /// allowed. A host that cannot be reached, a refused address or
  /// redirect, a status other than 2xx, a compressed response (nothing is
  /// decompressed), a failed connection or TLS handshake, and a download
  /// that takes longer than `MEDIA_DOWNLOADER_TIMEOUT` (30 s; each
  /// connection and its TLS handshake get
  /// `MEDIA_DOWNLOADER_CONNECT_TIMEOUT`, 10 s) throw [UnreachableUrl],
  /// whose message names the URL without its query and whose `reason`
  /// says why. A connection that fails or runs out of time is closed.
  ///
  /// This returns once the answer is in and its first 64 KiB are read:
  /// its type is read from them, never from `Content-Type`, and with
  /// [allowedMimeTypes] a type not listed is refused with
  /// [MimeTypeNotAllowed] (`image/*` allows every image type, SVG
  /// included, which runs script when served inline from a public disk).
  /// A `Content-Length` over `MEDIA_MAX_FILE_SIZE` is refused with
  /// [FileCannotBeAdded] before the body is read. The rest is streamed to
  /// the disk by [FileAdder.toMediaCollection], which stops reading, and
  /// deletes what it wrote and the row, as soon as more than
  /// `MEDIA_MAX_FILE_SIZE` bytes arrive; call it right away, as the time
  /// limit counts from this call, and the connection is closed when it
  /// returns or throws.
  ///
  /// The file is named as Spatie names it, unless given a [fileName]: the
  /// last segment of the URL's path, decoded (`+` is a space), `file` when
  /// that is empty, followed by `.` and the subtype of its type when it
  /// has no `.` (`photo.jpeg` for `image/jpeg`).
  Future<FileAdder> addMediaFromUrl(
    String url, {
    List<String> allowedMimeTypes = const [],
    String? fileName,
  }) async {
    final config = MediaLibrary.config;
    final download = await UrlDownloader.current.start(
      url,
      allowHttp: config.downloaderAllowsHttp,
      connectTimeout: config.downloaderConnectTimeout,
      timeout: config.downloaderTimeout,
      maxBytes: config.maxFileSize,
    );
    final String mimeType;
    try {
      mimeType = detectMimeType(download.header);
      guardMimeType(mimeType, allowedMimeTypes);
    } on Object {
      await download.close();
      rethrow;
    }
    return streamingFileAdder(
      this,
      fileName: fileName ?? fileNameFromUrl(Uri.parse(url.trim()), mimeType),
      mimeType: mimeType,
      open: download.open,
      release: download.close,
    );
  }

  /// Adds the local file at [path]; it is copied, not moved, and streamed
  /// to the disk.
  Future<FileAdder> addMediaFromPath(String path) async {
    final file = File(path);
    final size = await file.length();
    return streamingFileAdder(
      this,
      fileName: p.basename(path),
      size: size,
      open: file.openRead,
    );
  }

  /// Adds the file of [disk] at [path] (Spatie's `addMediaFromDisk()`); it
  /// is copied, not moved. On the media's own disk it is copied there
  /// ([Disk.copy]), its first bytes read for its type; from another disk
  /// it is streamed.
  Future<FileAdder> addMediaFromDisk(String path, {String? disk}) async {
    final source = Storage.disk(disk);
    final size = await source.size(path);
    return streamingFileAdder(
      this,
      fileName: p.basename(path),
      size: size,
      open: () => source.readStream(path),
      sourceDisk: source.name,
      sourcePath: path,
    );
  }

  /// Adds the file a client uploaded with a ticket of
  /// [MediaLibrary.presignUpload], given its [token] (Daravel's own:
  /// Spatie's media library has no direct upload); finish with
  /// [FileAdder.toMediaCollection].
  ///
  /// ```dart
  /// final media = await (await user.addMediaFromPresignedUpload(token))
  ///     .toMediaCollection('avatars');
  /// ```
  ///
  /// The token is checked now: one that was changed, made with a key the
  /// application no longer has, or past its expiry by [Clock] throws
  /// [InvalidUploadToken]. `toMediaCollection` then stores the media on the
  /// upload's disk (a collection or a `disk` naming another is refused),
  /// not while a media of the token exists (it takes the upload's UUID),
  /// and only when the file is there, holds no more
  /// bytes than the size the ticket was made for and `MEDIA_MAX_FILE_SIZE`,
  /// and its type, read from its content, is one the collection accepts;
  /// else it throws [FileCannotBeAdded] and leaves no media. The staged
  /// file is copied to the media's path, the copy checked again, then the
  /// staged file deleted.
  Future<FileAdder> addMediaFromPresignedUpload(String token) async =>
      claimingFileAdder(this, await readUploadToken(token));

  /// This model's media, in every collection: by the key it holds, as
  /// relations read (Spatie's `media()`).
  ModelQuery<Media> media() => Media.query()
      .where('model_type', Relation.morphClassOf(modelDefinition))
      .where('model_id', key);

  /// The loaded `media` relation ([mediaRelation]), loaded now when
  /// [Model.automaticallyEagerLoad] is on and the model declares it (with
  /// the other models of its query, in one query); null when it is not
  /// loaded.
  Future<List<Media>?> _loadedMedia() async {
    if (!relationLoaded(mediaRelationName) &&
        Model.automaticallyEagerLoad &&
        exists &&
        modelDefinition.relation(mediaRelationName) != null) {
      await loadMissing(const [mediaRelationName]);
    }
    return loadedMedia(this);
  }

  /// The media of [collection] in their order, those [filter] keeps.
  ///
  /// From the loaded `media` relation when it is loaded (see
  /// [mediaRelation]), without a query, in the order of the query: the
  /// order column, then the id.
  Future<List<Media>> getMedia([
    String collection = 'default',
    bool Function(Media media)? filter,
  ]) async {
    final loaded = await _loadedMedia();
    final items = loaded == null
        ? await media()
              .where('collection_name', collection)
              .orderBy('order_column')
              .orderBy('id')
              .get()
        : _ordered([
            for (final item in loaded)
              if (item.collectionName == collection) item,
          ]);
    for (final item in items) {
      rememberOwner(item, this);
    }
    return [
      for (final item in items)
        if (filter == null || filter(item)) item,
    ];
  }

  /// [items] by order column, then id; a null order column first, as
  /// SQLite and MySQL sort it.
  static List<Media> _ordered(List<Media> items) => items
    ..sort((a, b) {
      final x = a.orderColumn;
      final y = b.orderColumn;
      if (x != y) {
        if (x == null) {
          return -1;
        }
        if (y == null) {
          return 1;
        }
        return x.compareTo(y);
      }
      return a.id.compareTo(b.id);
    });

  /// Whether [collection] holds any media; from the loaded `media`
  /// relation when it is loaded.
  Future<bool> hasMedia([String collection = 'default']) async {
    final loaded = await _loadedMedia();
    return loaded == null
        ? media().where('collection_name', collection).exists()
        : loaded.any((item) => item.collectionName == collection);
  }

  /// The first media of [collection].
  Future<Media?> getFirstMedia([String collection = 'default']) async =>
      (await getMedia(collection)).firstOrNull;

  /// The last media of [collection].
  Future<Media?> getLastMedia([String collection = 'default']) async =>
      (await getMedia(collection)).lastOrNull;

  /// The URL of the first file of [collection] or of its [conversion];
  /// the collection's fallback URL, or `''`, when it is empty.
  Future<String> getFirstMediaUrl([
    String collection = 'default',
    String conversion = '',
  ]) async {
    final media = await getFirstMedia(collection);
    if (media == null) {
      final fallbacks = mediaCollection(collection).fallbackUrls;
      return fallbacks[conversion] ?? fallbacks[''] ?? '';
    }
    MediaLibrary.conversionsOf(this, media);
    return media.url(conversion);
  }

  /// The path of the first file of [collection] or of its [conversion]
  /// relative to the root of its disk; the fallback path, or `''`.
  Future<String> getFirstMediaPath([
    String collection = 'default',
    String conversion = '',
  ]) async {
    final media = await getFirstMedia(collection);
    if (media == null) {
      final fallbacks = mediaCollection(collection).fallbackPaths;
      return fallbacks[conversion] ?? fallbacks[''] ?? '';
    }
    MediaLibrary.conversionsOf(this, media);
    return media.path(conversion);
  }

  /// Deletes the media of [collection], their files included.
  Future<void> clearMediaCollection([String collection = 'default']) async {
    final deleted = <int>{};
    try {
      for (final media in await getMedia(collection)) {
        await media.delete();
        deleted.add(savedMediaId(media));
      }
    } finally {
      forgetLoadedMedia(this, deleted);
    }
  }

  /// Deletes the media of [collection] except [keep] (media or ids).
  Future<void> clearMediaCollectionExcept(
    String collection,
    List<Object> keep,
  ) async {
    final ids = {
      for (final item in keep)
        item is Media ? savedMediaId(item) : int.parse('$item'),
    };
    final deleted = <int>{};
    try {
      for (final media in await getMedia(collection)) {
        if (!ids.contains(savedMediaId(media))) {
          await media.delete();
          deleted.add(savedMediaId(media));
        }
      }
    } finally {
      forgetLoadedMedia(this, deleted);
    }
  }

  /// Deletes one of this model's media by id.
  Future<void> deleteMedia(Object id) async {
    final media = await this.media().whereKey(id).first();
    if (media == null) {
      throw StateError('Media [$id] does not belong to this model.');
    }
    await media.delete();
    forgetLoadedMedia(this, {media.id});
  }

  /// Deletes every media of this model, in every collection: of the row
  /// it was read or last saved as ([Model.keyForSaveQuery]), the one
  /// [delete] removes, whatever key the model holds now.
  Future<void> deleteAllMedia() async {
    final deleted = <int>{};
    final owned = Media.query()
        .where('model_type', Relation.morphClassOf(modelDefinition))
        .where('model_id', keyForSaveQuery);
    try {
      for (final media in await owned.get()) {
        await media.delete();
        deleted.add(media.id);
      }
    } finally {
      forgetLoadedMedia(this, deleted);
    }
  }

  /// Deletes the model and keeps its media (Spatie's
  /// `deletePreservingMedia()`).
  Future<bool> deletePreservingMedia() async {
    _preservingMedia = true;
    try {
      return await delete();
    } finally {
      _preservingMedia = false;
    }
  }

  /// Whether deleting the model keeps its media.
  bool get shouldDeletePreservingMedia => _preservingMedia;
}

/// Deletes a model's media with the model (Spatie's
/// `bootInteractsWithMedia()`): on delete, or on force delete when the
/// model soft deletes, unless it was [InteractsWithMedia.deletePreservingMedia].
///
/// They go before the row does: an observer whose `deleting` can cancel the
/// delete belongs before this one in `observers`.
final class MediaObserver<T extends Model> extends ModelObserver<T> {
  /// Deletes a model's media with it.
  const MediaObserver();

  @override
  Future<bool?> deleting(T model) async {
    if (model is InteractsWithMedia &&
        !model.shouldDeletePreservingMedia &&
        (model.isForceDeleting || !model.modelDefinition.softDeletes)) {
      await model.deleteAllMedia();
    }
    return null;
  }
}
