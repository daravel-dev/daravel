import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';

import 'loaded_media.dart';
import 'media_library.dart';
import 'renamed_files.dart';

/// A row of `media` (Spatie's `Media` model): a file attached to a model.
///
/// Files are stored as Spatie stores them, so a Laravel application on the
/// same database and disk serves them too: `<id>/<file_name>` on [disk],
/// conversions in `<id>/conversions/` on [conversionsDisk].
final class Media extends Model {
  /// The `media` table, shared with Spatie's media library.
  static final ModelDefinition<Media> definition = ModelDefinition<Media>(
    table: 'media',
    factory: Media.new,
    guarded: const [],
    casts: const {
      'manipulations': Cast.json,
      'custom_properties': Cast.json,
      'generated_conversions': Cast.json,
      'responsive_images': Cast.json,
    },
    morphClass: r'Spatie\MediaLibrary\MediaCollections\Models\Media',
    observers: [_MediaObserver()],
  );

  @override
  ModelDefinition<Media> get modelDefinition => Media.definition;

  /// A query on media.
  static ModelQuery<Media> query() => definition.query();

  /// Spatie's `findByUuid()`.
  static Future<Media?> findByUuid(String uuid) =>
      query().where('uuid', uuid).first();

  /// Numbers the media [ids] in their order from [startOrder] (Spatie's
  /// `setNewOrder()`): the first gets [startOrder], the next one more, and
  /// so on. An id with no row takes no number. Each is saved as a model:
  /// one whose order changes gets a new `updated_at`, one already at its
  /// number is not written.
  ///
  /// ```dart
  /// await Media.setNewOrder([3, 1, 2]);
  /// ```
  static Future<void> setNewOrder(List<int> ids, [int startOrder = 1]) async {
    if (ids.isEmpty) {
      return;
    }
    final rows = {
      for (final media in await query().whereIn('id', ids).get())
        media.id: media,
    };
    var order = startOrder;
    for (final id in ids) {
      final media = rows[id];
      if (media == null) {
        continue;
      }
      media.setAttr('order_column', order++);
      await media.save();
    }
  }

  /// The row id.
  int get id => getAttr<num>('id').toInt();

  /// The media's UUID.
  String? get uuid => getAttr('uuid');

  /// The owner's morph class.
  String get modelType => getAttr('model_type');

  /// The owner's key.
  Object get modelId => getAttr<Object>('model_id');

  /// The collection it belongs to.
  String get collectionName => getAttr('collection_name');

  /// The display name.
  String get name => getAttr('name');

  /// The stored file name.
  String get fileName => getAttr('file_name');

  /// The MIME type.
  String? get mimeType => getAttr('mime_type');

  /// The disk holding the file.
  String get disk => getAttr('disk');

  /// The disk holding the conversions.
  String get conversionsDisk => getAttr<String?>('conversions_disk') ?? disk;

  /// The size in bytes.
  int get size => getAttr<num>('size').toInt();

  /// The position in its collection.
  int? get orderColumn => getAttr<num?>('order_column')?.toInt();

  /// When it was added.
  DateTime? get createdAt => parseDateTime(getAttr<Object?>('created_at'));

  /// When it last changed.
  DateTime? get updatedAt => parseDateTime(getAttr<Object?>('updated_at'));

  /// The extension of [fileName], lower case.
  String get extension {
    final dot = fileName.lastIndexOf('.');
    return dot < 0 ? '' : fileName.substring(dot + 1).toLowerCase();
  }

  /// `image`, `pdf` or `other` (Spatie's `type`).
  String get type {
    final mime = mimeType ?? '';
    if (mime.startsWith('image/')) {
      return 'image';
    }
    return mime == 'application/pdf' || extension == 'pdf' ? 'pdf' : 'other';
  }

  /// [size] as Spatie's `human_readable_size`: `1.5 KB`, `10 MB`.
  String get humanReadableSize => humanReadableFileSize(size);

  /// Your own properties stored with it.
  Map<String, Object?> get customProperties =>
      _map(getAttr<Object?>('custom_properties'));

  /// The manipulations applied to it.
  Map<String, Object?> get manipulations =>
      _map(getAttr<Object?>('manipulations'));

  /// The conversions and whether each was generated.
  Map<String, bool> get generatedConversions =>
      _flags(getAttr<Object?>('generated_conversions'));

  static Map<String, bool> _flags(Object? value) => {
    for (final MapEntry(:key, :value) in _map(value).entries)
      key: value == true,
  };

  /// Whether the custom property at the dot [path] is set, and not null.
  bool hasCustomProperty(String path) => getCustomProperty(path) != null;

  /// The custom property at the dot [path].
  Object? getCustomProperty(String path, [Object? defaultValue]) {
    final value = _property(path);
    return identical(value, _absent) ? defaultValue : value ?? defaultValue;
  }

  static const Object _absent = Object();

  Object? _property(String path) {
    final properties = customProperties;
    // The exact key first, as Laravel's `Arr::get()`.
    return properties.containsKey(path)
        ? properties[path]
        : dataGet(properties, path, _absent);
  }

  /// Sets the custom property at the dot [path] (`crop.x`), as Laravel's
  /// `Arr::set()`; call [save] to store it. A property that has [path] itself
  /// for its key, as reading finds first, is the one that changes.
  Media setCustomProperty(String path, Object? value) {
    final properties = customProperties;
    setAttr(
      'custom_properties',
      _changed(properties, _keysOf(path, properties), (map, key) {
        map[key] = value;
      }),
    );
    return this;
  }

  static List<String> _keysOf(String path, Map<String, Object?> properties) =>
      properties.containsKey(path) ? [path] : path.split('.');

  /// Removes the custom property at the dot [path], as Laravel's
  /// `Arr::forget()`; call [save] to store it.
  Media forgetCustomProperty(String path) {
    final properties = customProperties;
    if (!identical(_property(path), _absent)) {
      setAttr(
        'custom_properties',
        _changed(
          properties,
          _keysOf(path, properties),
          (map, key) => map.remove(key),
        ),
      );
    }
    return this;
  }

  /// A copy of [value] after [change] of the last of [keys] in it. What is no
  /// map or list on the way becomes a map.
  static Object? _changed(
    Object? value,
    List<String> keys,
    void Function(Map<String, Object?> map, String key) change,
  ) {
    final [key, ...rest] = keys;
    final map = value is List<Object?>
        ? {for (final (index, item) in value.indexed) '$index': item}
        : {..._map(value)};
    if (rest.isEmpty) {
      change(map, key);
    } else {
      map[key] = _changed(map[key], rest, change);
    }
    return value is List &&
            value.isNotEmpty &&
            map.keys.indexed.every((entry) => entry.$2 == '${entry.$1}')
        ? [...map.values]
        : map;
  }

  /// Whether [conversion] was generated.
  bool hasGeneratedConversion(String conversion) =>
      generatedConversions[conversion] ?? false;

  /// Records [conversion] as generated; call [save] to store it.
  Media markAsConversionGenerated(String conversion) {
    setAttr('generated_conversions', {
      ...generatedConversions,
      conversion: true,
    });
    return this;
  }

  /// Marks [conversion] as not generated.
  Media markAsConversionNotGenerated(String conversion) {
    setAttr('generated_conversions', {
      ...generatedConversions,
      conversion: false,
    });
    return this;
  }

  /// The directory of this media on its disks (Spatie's
  /// `DefaultPathGenerator`): `<prefix>/<id>`.
  String get directory => _directoryOf(id);

  static String _directoryOf(Object? id) {
    final prefix = MediaLibrary.config.prefix;
    return prefix.isEmpty ? '$id' : '$prefix/$id';
  }

  /// The path of the file or of [conversion] relative to the root of its
  /// disk (Spatie's `getPathRelativeToRoot()`).
  String path([String conversion = '']) => conversion.isEmpty
      ? '$directory/$fileName'
      : '$directory/conversions/'
            '${MediaLibrary.conversionFileName(this, conversion)}';

  /// The URL of the file or of [conversion] (Spatie's `getUrl()`), whether
  /// or not the conversion was generated yet.
  String url([String conversion = '']) {
    final disk = Storage.disk(conversion.isEmpty ? this.disk : conversionsDisk);
    final url = disk.url(path(conversion));
    final updated = updatedAt;
    return MediaLibrary.config.versionUrls && updated != null
        ? '$url?v=${updated.millisecondsSinceEpoch ~/ 1000}'
        : url;
  }

  /// A URL of the file or of [conversion] that works until [expiration]
  /// (Spatie's `getTemporaryUrl()`), from the disk's
  /// [TemporaryUrlDisk.temporaryUrl]: the conversions disk for a
  /// conversion. Without [expiration], it works for
  /// `MEDIA_TEMPORARY_URL_DEFAULT_LIFETIME` (5 minutes) from [Clock.now].
  /// [responseContentType] and [responseContentDisposition] are Spatie's
  /// `$options` an S3 disk takes (`ResponseContentType`,
  /// `ResponseContentDisposition`). A disk without temporary URLs, such as
  /// the local disks, throws a [StorageException].
  ///
  /// ```dart
  /// final link = media.temporaryUrl(
  ///   expiration: Clock.now().add(const Duration(minutes: 30)),
  ///   responseContentDisposition: 'attachment; filename="${media.fileName}"',
  /// );
  /// ```
  String temporaryUrl({
    DateTime? expiration,
    String conversion = '',
    String? responseContentType,
    String? responseContentDisposition,
  }) {
    final diskName = conversion.isEmpty ? disk : conversionsDisk;
    final target = Storage.disk(diskName);
    if (target is! TemporaryUrlDisk) {
      throw StorageException(
        'Disk [$diskName] does not support temporary URLs.',
      );
    }
    return target.temporaryUrl(
      path(conversion),
      expiration:
          expiration ??
          Clock.now().add(MediaLibrary.config.temporaryUrlDefaultLifetime),
      responseContentType: responseContentType,
      responseContentDisposition: responseContentDisposition,
    );
  }

  /// The URL of the first generated conversion of [conversions], else of
  /// the file (Spatie's `getAvailableUrl()`).
  String availableUrl(List<String> conversions) {
    for (final conversion in conversions) {
      if (hasGeneratedConversion(conversion)) {
        return url(conversion);
      }
    }
    return url();
  }

  /// The file's bytes.
  Future<List<int>> bytes([String conversion = '']) =>
      Storage.disk(conversion.isEmpty ? disk : conversionsDisk)
          .getBytes(path(conversion));

  /// Spatie's JSON: the attributes plus `original_url` and `preview_url`,
  /// which are empty on a disk without public URLs (`local`), where [url]
  /// throws.
  @override
  Map<String, Object?> toJson() => {
    ...super.toJson(),
    'original_url': _urlOrEmpty(),
    'preview_url': hasGeneratedConversion('preview')
        ? _urlOrEmpty('preview')
        : '',
  };

  String _urlOrEmpty([String conversion = '']) {
    try {
      return url(conversion);
    } on StorageException {
      return '';
    }
  }

  /// Deletes the file and its conversions (the observer that calls it runs
  /// once the row is deleted); the rows of other media keep their files.
  /// The directory is the one of the row the media was read or last saved
  /// as ([Model.keyForSaveQuery]), a whole number ([StateError] otherwise,
  /// which the observer raises before the row is deleted). Saving a media
  /// with another id does not move its files.
  Future<void> removeFiles() async {
    // A number, as [id] reads it: never a directory named by other text.
    final directory = _directoryOf(savedMediaId(this));
    await Storage.disk(disk).deleteDirectory(directory);
    if (conversionsDisk != disk) {
      await Storage.disk(conversionsDisk).deleteDirectory(directory);
    }
  }

  static Map<String, Object?> _map(Object? value) => switch (value) {
    final Map<String, Object?> map => map,
    final Map<Object?, Object?> map => {
      for (final MapEntry(:key, :value) in map.entries) '$key': value,
    },
    // Spatie stores an empty array as `[]`.
    _ => const {},
  };
}

/// The flags of [Media.generatedConversions] that are not as the row of
/// [media] had them when it was read or last saved.
Map<String, bool> changedConversions(Media media) {
  final before = media.original['generated_conversions'];
  final read = Media._flags(before is String ? jsonDecode(before) : before);
  return {
    for (final MapEntry(:key, :value) in media.generatedConversions.entries)
      if (value != read[key]) key: value,
  };
}

/// Fills `uuid` and `order_column` on create, renames the files with
/// `file_name` and removes them after a delete, as Spatie's `HasUuid`,
/// `IsSorted` and `MediaObserver` do.
final class _MediaObserver extends ModelObserver<Media> {
  const _MediaObserver();

  @override
  Future<bool?> creating(Media media) async {
    if ((media.uuid ?? '').isEmpty) {
      media.setAttr('uuid', Str.uuid());
    }
    if (media.getAttr<Object?>('order_column') == null) {
      final highest = await Media.query()
          .where('model_type', media.modelType)
          .where('model_id', media.modelId)
          .max('order_column');
      media.setAttr(
        'order_column',
        (highest is num
                ? highest.toInt()
                : int.tryParse('${highest ?? 0}') ?? 0) +
            1,
      );
    }
    for (final column in const [
      'manipulations',
      'custom_properties',
      'generated_conversions',
      'responsive_images',
    ]) {
      if (media.getAttr<Object?>(column) == null) {
        media.setAttr(column, const <Object?>[]);
      }
    }
    return null;
  }

  @override
  Future<bool?> updating(Media media) async {
    if (nameBefore(media) case final before?) {
      await copyToNewName(media, before);
    }
    return null;
  }

  @override
  Future<bool?> updated(Media media) async {
    if (nameBefore(media) != null) {
      await CancellationToken.uncancellable(() => dropOldNames(media));
    }
    return null;
  }

  @override
  Future<bool?> deleting(Media media) async {
    // Before the row goes: an id that names no directory refuses the
    // delete, rather than leaving the files of a deleted row.
    savedMediaId(media);
    return null;
  }

  @override
  Future<bool?> deleted(Media media) async {
    DB.afterRollback(() => filesStayOf(media));
    // Not before the commit: a rollback brings the row back. Then also in
    // cancelled work, as nothing else knows of the files any more.
    // ignore: invalid_use_of_internal_member (asked for these files)
    await DB.manager.afterCommitOn(
      Media.definition.connection,
      () => CancellationToken.uncancellable(media.removeFiles),
    );
    return null;
  }
}

/// In a callback of [DB.afterRollback]: whether nobody knows if [media] has a
/// row, since the COMMIT of the transaction had no answer. Looking for the row
/// does not help: the server may still be at that COMMIT, and the row appear
/// later. So its files stay, and the log names them.
bool filesStayOf(Media media) {
  // ignore: invalid_use_of_internal_member (asked for these files)
  if (!DatabaseManager.isRollbackUnknown) {
    return false;
  }
  Container.currentOrNull?.tryMake<Logger>()?.warning(
    'The files of media ${media.id} stay in `${media.directory}` on disk '
    '[${{media.disk, media.conversionsDisk}.join('], [')}]: the connection was '
    'lost during COMMIT, so its row may be there, or appear yet. Delete them '
    'once it is certain that there is none.',
  );
  return true;
}

/// Spatie's `File::getHumanReadableSize()`: two decimals at most, units up
/// to YB.
String humanReadableFileSize(num bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB', 'PB', 'EB', 'ZB', 'YB'];
  if (bytes == 0) {
    return '0 B';
  }
  var index = 0;
  var value = bytes.abs().toDouble();
  while (value >= 1024 && index < units.length - 1) {
    value /= 1024;
    index++;
  }
  final rounded = (value * 100).round() / 100;
  final text = rounded == rounded.roundToDouble()
      ? rounded.toInt().toString()
      : rounded.toString();
  return '$text ${units[index]}';
}
