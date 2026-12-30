import 'package:daravel/daravel.dart';

import 'conversion.dart';
import 'media.dart';
import 'media_library.dart';

/// Generates queued conversions of one media (Spatie's
/// `PerformConversionsJob`). `withMediaLibrary()` registers it.
final class PerformConversionsJob extends Job {
  /// Generates the conversions of the media with the given id.
  PerformConversionsJob(
    this.mediaId, {
    this.conversions,
    this.onlyMissing = false,
    this.forCheckedUpload = false,
  });

  /// The job read back from its payload.
  factory PerformConversionsJob.fromJson(Map<String, Object?> json) =>
      PerformConversionsJob(
        (json['media_id']! as num).toInt(),
        conversions: (json['conversions'] as List<Object?>?)
            ?.cast<String>()
            .toList(),
        onlyMissing: json['only_missing'] == true,
        forCheckedUpload: json['for_checked_upload'] == true,
      );

  /// The job name in the payload.
  static const String name = 'media-library.perform-conversions';

  /// The definition to list in `bootstrap/jobs.dart`.
  static const JobDefinition definition = JobDefinition(
    name,
    PerformConversionsJob.fromJson,
  );

  /// The media's id.
  final int mediaId;

  /// The conversions to generate; all of the media's when null.
  final List<String>? conversions;

  /// Whether only missing conversions are generated.
  final bool onlyMissing;

  /// Whether the job holds the queued conversions of an upload that found
  /// room for them in `MEDIA_CONVERSION_MAX_QUEUE`, dispatched to the sync
  /// queue, which runs it while the upload is added. Run by the sync queue,
  /// such a job takes an urgent turn and waits however many turns wait, as
  /// the upload's own conversions do; anywhere else it is an ordinary job.
  /// A payload without it (made before 1.29) reads as false.
  final bool forCheckedUpload;

  @override
  String get jobName => name;

  @override
  int get tries => 3;

  /// What the conversions may take once it is their turn
  /// (`MEDIA_CONVERSION_TIMEOUT`), and a minute more to wait for that, to read
  /// the original and to write; an hour when they have no limit.
  @override
  Duration get timeout => switch (MediaLibrary.config.conversionTimeout) {
    final limit? => limit + super.timeout,
    null => const Duration(hours: 1),
  };

  @override
  Map<String, Object?> toJson() => {
    'media_id': mediaId,
    'conversions': conversions,
    'only_missing': onlyMissing,
    if (forCheckedUpload) 'for_checked_upload': true,
  };

  @override
  Future<void> handle(JobContext ctx) async {
    // Deleted since it was queued: nothing to convert.
    final media = await Media.query().whereKey(mediaId).first();
    if (media == null) {
      return;
    }
    try {
      // The sync driver's name: run as it was dispatched, while the upload
      // that found room for it is added.
      if (forCheckedUpload && ctx.connection == 'sync') {
        await performCheckedUploadJob(
          media,
          only: conversions,
          onlyMissing: onlyMissing,
        );
        return;
      }
      await MediaLibrary.performConversions(
        media,
        only: conversions,
        onlyMissing: onlyMissing,
        now: true,
        urgent: false,
      );
    } on ImageConversionException catch (error) {
      // The same file fails the same way on every try (an image past the
      // limits, a damaged file, a defect of the image library met on it):
      // fail at once instead of three times.
      if (error is ImageLibraryException) {
        Log.warning('The image library failed converting a media', {
          'media_id': mediaId,
          'error': error.errorType,
        });
      }
      ctx.fail(error);
    }
  }
}
