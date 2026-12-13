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
  /// file they are for, when there is one.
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
  /// (as Spatie, decoding and encoding again must give it back), and, when
  /// [allowedMimeTypes] is not empty, a file whose type, read from its
  /// content, is not one of them.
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
    if (allowedMimeTypes.isNotEmpty && !allowedMimeTypes.contains(mimeType)) {
      throw FileCannotBeAdded(
        'File has a mime type of $mimeType, while only '
        '${allowedMimeTypes.join(', ')} are allowed',
      );
    }
    final extension = extensionForMimeType(mimeType);
    return FileAdder(
      this,
      fileName: fileName ?? (extension == null ? 'file' : 'file.$extension'),
      size: bytes.length,
      mimeType: mimeType,
      read: () async => bytes,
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

  /// This model's media, in every collection.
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
        deleted.add(media.id);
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
      for (final item in keep) item is Media ? item.id : int.parse('$item'),
    };
    final deleted = <int>{};
    try {
      for (final media in await getMedia(collection)) {
        if (!ids.contains(media.id)) {
          await media.delete();
          deleted.add(media.id);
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

  /// Deletes every media of this model, in every collection.
  Future<void> deleteAllMedia() async {
    final deleted = <int>{};
    try {
      for (final media in await this.media().get()) {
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
final class MediaObserver<T extends Model> extends ModelObserver<T> {
  /// Deletes a model's media with it.
  const MediaObserver();

  @override
  Future<bool?> deleting(T model) async {
    if (!model.modelDefinition.softDeletes) {
      await _deleteMedia(model);
    }
    return null;
  }

  @override
  Future<bool?> forceDeleting(T model) async {
    await _deleteMedia(model);
    return null;
  }

  static Future<void> _deleteMedia(Model model) async {
    if (model is InteractsWithMedia && !model.shouldDeletePreservingMedia) {
      await model.deleteAllMedia();
    }
  }
}
