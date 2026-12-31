import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'config.dart';
import 'conversion.dart';
import 'conversion_gate.dart';
import 'interacts_with_media.dart';
import 'jobs.dart';
import 'loaded_media.dart';
import 'media.dart';
import 'presigned_upload.dart';

/// Lookups and conversion runs of the media library.
abstract final class MediaLibrary {
  /// The application's [MediaLibraryConfig], or the defaults when
  /// `withMediaLibrary()` was not called.
  static MediaLibraryConfig get config {
    final container = Container.current;
    if (container.bound<ConfigRepository>()) {
      final repository = container.make<ConfigRepository>();
      if (repository.hasSection<MediaLibraryConfig>()) {
        return repository.section<MediaLibraryConfig>();
      }
    }
    return const MediaLibraryConfig();
  }

  /// A ticket for a browser or app to upload a file of [size] bytes
  /// named [fileName] straight to [disk] (`MEDIA_DISK` by default), which
  /// must hand out presigned forms ([TemporaryUploadDisk]: an S3 disk;
  /// any other throws a [StorageException]). Daravel's own: Spatie's
  /// media library has no direct upload.
  ///
  /// The client posts the file with the ticket's form, which works until
  /// [expiresIn] (15 minutes; at least 2 seconds) from now, rounded up to a
  /// whole second, and lets the store take at most
  /// [size] bytes, to `_media_staging/<uuid>/<file name>`, a private file
  /// whatever the disk's visibility. It then hands [PresignedMediaUpload.token]
  /// back, and `addMediaFromPresignedUpload(token)` checks the file and
  /// adds it as any other. A [size] over `MEDIA_MAX_FILE_SIZE`, and a file
  /// name `toMediaCollection` refuses, are refused here with
  /// [FileCannotBeAdded] before anything is signed; the application key
  /// must be set (`APP_KEY`).
  ///
  /// A file uploaded and never added stays in `_media_staging/`: give the
  /// bucket a lifecycle rule that deletes what is there after a day.
  static Future<PresignedMediaUpload> presignUpload({
    required String fileName,
    required int size,
    String? disk,
    Duration expiresIn = const Duration(minutes: 15),
  }) => presignMediaUpload(
    fileName: fileName,
    size: size,
    disk: disk,
    expiresIn: expiresIn,
  );

  /// The model stored as [type] in `model_type`: its morph alias
  /// ([Relation.morphMap]) or a model of `withModels(...)` whose morph class
  /// is [type]; `null` when none.
  static ModelDefinition<Model>? definitionFor(String type) {
    final mapped = Relation.morphedModel(type);
    if (mapped != null) {
      return mapped;
    }
    final container = Container.current;
    if (container.bound<ModelRegistry>()) {
      for (final model in container.make<ModelRegistry>().models) {
        if (model.morphClass == type || Relation.morphClassOf(model) == type) {
          return model;
        }
      }
    }
    return null;
  }

  /// The model [media] belongs to, soft-deleted or not.
  static Future<InteractsWithMedia?> ownerOf(Media media) async {
    final definition =
        definitionFor(media.modelType) ??
        (throw StateError(
          'Cannot resolve the media owner type [${media.modelType}]: list '
          'its model in withModels(...) or register it with '
          'Relation.morphMap().',
        ));
    var query = definition.query();
    if (definition.softDeletes) {
      query = query.withTrashed();
    }
    final owner = await query.whereKey(media.modelId).first();
    return owner is InteractsWithMedia ? owner : null;
  }

  /// The file name of [conversion] of [media]: by the conversion's own rules
  /// when its model defines it, else Spatie's default (a JPEG). The model is
  /// the one [media] was read from, else a new one without attributes, as
  /// Spatie's `ConversionCollection` makes it; when the definitions need an
  /// attribute it lacks, those of the last model of its type are taken.
  static String conversionFileName(Media media, String conversion) {
    return conversionOf(media, conversion).fileName(media.fileName);
  }

  static Conversion? _definitionFor(Media media, String conversion) {
    try {
      final model =
          rememberedOwner(media) ?? definitionFor(media.modelType)?.factory();
      return model is InteractsWithMedia
          ? _byName(model.mediaConversions(media), media)[conversion]
          : null;
    } on Object {
      return null; // An attribute that a new model does not have.
    }
  }

  /// [conversions] by name; of several with one name the last that applies
  /// to the collection of [media], else the last.
  static Map<String, Conversion> _byName(
    List<Conversion> conversions,
    Media media,
  ) => {
    for (final applies in const [false, true])
      for (final conversion in conversions)
        if (conversion.shouldBePerformedOn(media.collectionName) == applies)
          conversion.name: conversion,
  };

  static final Map<String, Map<String, Conversion>> _conversionCache = {};

  /// The conversions that [owner] defines for [media], remembered so that
  /// [Media.url] names their files.
  static List<Conversion> conversionsOf(InteractsWithMedia owner, Media media) {
    rememberOwner(media, owner);
    final conversions = owner.mediaConversions(media);
    _conversionCache[media.modelType] = {
      ...?_conversionCache[media.modelType],
      ..._byName(conversions, media),
    };
    return conversions;
  }

  /// Generates the conversions of [media]: the queued ones on the queue
  /// unless [now], the others here. [only] limits them by name;
  /// [onlyMissing] skips those already generated.
  ///
  /// The conversions made here decode the original once and make each
  /// conversion from it, on a worker of the framework's `Concurrency`
  /// pool, in one of the `MEDIA_MAX_CONCURRENT_CONVERSIONS` turns of this
  /// isolate. When [urgent] (the default; the `nonQueued()` conversions of
  /// an upload) they go ahead of those that are not
  /// (`PerformConversionsJob` and `media:regenerate` pass false), though
  /// while such media wait, at most four urgent ones in a row go ahead of
  /// them. Past `MEDIA_CONVERSION_MAX_QUEUE` turns waiting they fail with
  /// a [ConversionQueueFullException] before the original is read (an
  /// upload is checked before it is stored, and its conversions then wait
  /// however many turns wait), and past
  /// `MEDIA_CONVERSION_TIMEOUT`, the wait included, with a
  /// `TimeoutException`. A conversion that fails stops those defined after
  /// it, as before: the ones defined before it are written, whichever ran
  /// first, and its error is thrown.
  static Future<void> performConversions(
    Media media, {
    InteractsWithMedia? owner,
    List<String>? only,
    bool onlyMissing = false,
    bool now = false,
    bool urgent = true,
  }) => _perform(
    media,
    owner: owner,
    only: only,
    onlyMissing: onlyMissing,
    now: now,
    urgent: urgent,
    maxQueue: config.maxQueuedConversions,
  );

  /// The conversions of [media] that [model] defines for its collection,
  /// among [only]: those made here, and the names of those queued.
  static (List<Conversion>, List<String>) _split(
    InteractsWithMedia model,
    Media media, {
    List<String>? only,
    bool now = false,
  }) {
    final queued = <String>[];
    final immediate = <Conversion>[];
    for (final conversion in conversionsOf(model, media)) {
      if (!conversion.shouldBePerformedOn(media.collectionName) ||
          (only != null && !only.contains(conversion.name))) {
        continue;
      }
      if (!now && conversion.shouldBeQueued(config.queueConversionsByDefault)) {
        queued.add(conversion.name);
      } else {
        immediate.add(conversion);
      }
    }
    return (immediate, queued);
  }

  static Future<void> _perform(
    Media media, {
    required InteractsWithMedia? owner,
    required List<String>? only,
    required bool onlyMissing,
    required bool now,
    required bool urgent,
    required int? maxQueue,
    bool checkedUpload = false,
  }) async {
    if (!canConvert(mimeType: media.mimeType, extension: media.extension)) {
      return;
    }
    final model = owner ?? await ownerOf(media);
    if (model == null) {
      return;
    }
    final (immediate, queued) = _split(model, media, only: only, now: now);
    await _generate(
      media,
      immediate,
      onlyMissing: onlyMissing,
      urgent: urgent,
      maxQueue: maxQueue,
    );
    if (queued.isNotEmpty) {
      final job = PerformConversionsJob(
        media.id,
        conversions: queued,
        onlyMissing: onlyMissing,
        // Run while the upload is added, as its check counted them.
        forCheckedUpload: checkedUpload && _conversionJobsRunInline(),
      );
      final queue = config.queueName;
      PendingDispatch dispatch() => queue == null
          ? Queue.dispatch(job)
          : Queue.dispatch(job).onQueue(queue);
      // The job needs the row: it waits for the commit of that, not for a
      // transaction on another connection, whose rollback leaves the media.
      final connection = Media.definition.connection;
      // ignore: invalid_use_of_internal_member (asked for this row)
      if (DB.manager.callbacksWaitElsewhere(connection)) {
        // ignore: invalid_use_of_internal_member (asked for this row)
        await DB.manager.afterCommitOn(
          connection,
          () => dispatch().beforeCommit(),
        );
      } else {
        await dispatch();
      }
    }
  }

  static Future<void> _generate(
    Media media,
    List<Conversion> conversions, {
    required bool onlyMissing,
    required bool urgent,
    required int? maxQueue,
  }) async {
    if (conversions.isEmpty) {
      return;
    }
    final target = Storage.disk(media.conversionsDisk);
    final made = <String>[];
    (Object, StackTrace)? problem;
    final toMake = <Conversion>[];
    for (final conversion in conversions) {
      if (onlyMissing &&
          media.hasGeneratedConversion(conversion.name) &&
          await target.exists(media.path(conversion.name))) {
        continue;
      }
      toMake.add(conversion);
    }
    if (toMake.isNotEmpty) {
      // Before the original is read: a full queue refuses at once.
      conversionGate.checkRoom(
        maxConcurrent: config.maxConcurrentConversions,
        maxQueue: maxQueue,
      );
      final original = await Storage.disk(media.disk).getBytes(media.path());
      final (:converted, :failure) = await convertImages(
        original,
        [
          for (final conversion in toMake)
            {
              ...conversion.manipulations,
              // `keepOriginalImageFormat()` goes by the original: the bytes
              // are of the format the file is named for.
              'format': [conversion.fileName(media.fileName).split('.').last],
            },
        ],
        maxPixels: config.maxImagePixels,
        maxFrames: config.maxImageFrames,
        maxConcurrent: config.maxConcurrentConversions,
        maxQueue: maxQueue,
        timeout: config.conversionTimeout,
        urgent: urgent,
      );
      problem = failure;
      for (final (index, bytes) in converted.indexed) {
        final name = toMake[index].name;
        try {
          // With the type of what was written, as Spatie's `ContentType` of
          // a conversion.
          await target.putWithOptions(
            media.path(name),
            bytes,
            DiskWriteOptions(
              contentType: detectMimeType(
                bytes.length > UploadedFile.headerLength
                    ? Uint8List.sublistView(bytes, 0, UploadedFile.headerLength)
                    : bytes,
              ),
            ),
          );
        } on Object catch (error, stackTrace) {
          problem = (error, stackTrace);
          break;
        }
        made.add(name);
      }
    }
    try {
      // Their files are there, also when the work was cancelled meanwhile.
      await (made.isEmpty
          ? _record(media, made)
          : CancellationToken.uncancellable(() => _record(media, made)));
    } on Object {
      // What stopped the conversions is the error to tell.
      if (problem == null) {
        rethrow;
      }
    }
    if (problem != null) {
      Error.throwWithStackTrace(problem.$1, problem.$2);
    }
  }

  /// Saves [media] with the conversions [made] recorded beside those that
  /// another worker recorded since the row was read. When the row is gone, the
  /// files of [made] go too; when it got another file name, they get it.
  static Future<void> _record(Media media, List<String> made) async {
    if (made.isEmpty) {
      if (media.isDirty()) {
        await media.save();
      }
      return;
    }
    String? newName;
    final gone = await DB.transaction(() async {
      final row = await Media.query()
          .whereKey(savedMediaId(media))
          .lockForUpdate()
          .first();
      if (row == null) {
        return true;
      }
      if (row.fileName != media.fileName && !media.isDirty('file_name')) {
        newName = row.fileName;
      }
      media.setAttr('generated_conversions', {
        ...row.generatedConversions,
        ...changedConversions(media),
        for (final name in made) name: true,
      });
      await media.save();
      return false;
    }, connection: Media.definition.connection);
    final disk = Storage.disk(media.conversionsDisk);
    if (newName case final fileName?) {
      for (final name in made) {
        final from = media.path(name);
        if (await disk.exists(from)) {
          await disk.move(
            from,
            '${media.directory}/conversions/'
            '${conversionOf(media, name).fileName(fileName)}',
          );
        }
      }
    }
    if (gone) {
      await disk.delete([for (final name in made) media.path(name)]);
      if ((await disk.files(media.directory, true)).isEmpty) {
        await disk.deleteDirectory(media.directory);
      }
    }
  }
}

/// The definition of the conversion [name] of [media], as
/// [MediaLibrary.conversionFileName] finds it.
Conversion conversionOf(Media media, String name) =>
    MediaLibrary._definitionFor(media, name) ??
    MediaLibrary._conversionCache[media.modelType]?[name] ??
    Conversion(name);

/// Whether a `PerformConversionsJob` runs as it is dispatched: when the
/// default queue connection is `sync`. A `Queue.route` of the job to
/// another connection is not seen here.
bool _conversionJobsRunInline() => Queue.connection() is SyncQueue;

/// Refuses with a [ConversionQueueFullException], before [media] of an
/// upload to [owner] is stored, when the conversions it would make while
/// it is added find `MEDIA_CONVERSION_MAX_QUEUE` turns waiting: a refused
/// upload leaves nothing stored. Those are its `nonQueued()` conversions,
/// and its queued ones when the default queue connection is `sync`, which
/// runs them before `toMediaCollection` returns (or, in a transaction with
/// `QUEUE_AFTER_COMMIT`, when it commits). An upload that passes goes on
/// with [performUploadConversions].
void checkUploadConversionRoom(InteractsWithMedia owner, Media media) {
  if (!canConvert(mimeType: media.mimeType, extension: media.extension)) {
    return;
  }
  final (immediate, queued) = MediaLibrary._split(owner, media);
  if (immediate.isEmpty && (queued.isEmpty || !_conversionJobsRunInline())) {
    return;
  }
  final config = MediaLibrary.config;
  conversionGate.checkRoom(
    maxConcurrent: config.maxConcurrentConversions,
    maxQueue: config.maxQueuedConversions,
  );
}

/// The conversions of [media], stored for [owner] after
/// [checkUploadConversionRoom] found room: they wait for their turn
/// however many turns wait, so the upload is not refused once stored. Its
/// queued conversions go in a job marked
/// [PerformConversionsJob.forCheckedUpload] when the sync queue runs it.
Future<void> performUploadConversions(Media media, InteractsWithMedia owner) =>
    MediaLibrary._perform(
      media,
      owner: owner,
      only: null,
      onlyMissing: false,
      now: false,
      urgent: true,
      maxQueue: null,
      checkedUpload: true,
    );

/// The conversions of a [PerformConversionsJob] marked
/// [PerformConversionsJob.forCheckedUpload], run by the sync queue: urgent
/// and without the bound, as the upload's own.
Future<void> performCheckedUploadJob(
  Media media, {
  required List<String>? only,
  required bool onlyMissing,
}) => MediaLibrary._perform(
  media,
  owner: null,
  only: only,
  onlyMissing: onlyMissing,
  now: true,
  urgent: true,
  maxQueue: null,
);
