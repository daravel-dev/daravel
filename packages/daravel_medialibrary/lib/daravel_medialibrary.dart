/// Files and images attached to models (spatie/laravel-medialibrary v11):
/// the `media` table and file layout Spatie uses, so a Laravel application
/// on the same database and disk shares them, and image conversions in
/// pure Dart.
///
/// ```dart
/// final media = await user
///     .addMedia((await request.file('avatar'))!)
///     .toMediaCollection('avatars');
/// final thumb = await user.getFirstMediaUrl('avatars', 'thumb');
/// ```
library;

export 'src/collection.dart';
export 'src/config.dart';
export 'src/conversion.dart'
    hide
        ConvertedImages,
        convertImages,
        convertImagesSync,
        imageCopies,
        imageDecodes;
export 'src/conversion_gate.dart' show ConversionQueueFullException;
export 'src/file_adder.dart'
    hide
        Sniffed,
        claimingFileAdder,
        fileTooBig,
        guardMimeType,
        guardNameMatchesContent,
        readHeader,
        shownUrl,
        streamingFileAdder;
export 'src/interacts_with_media.dart';
export 'src/jobs.dart';
export 'src/media.dart' hide changedConversions, filesStayOf;
export 'src/media_library.dart'
    hide
        checkUploadConversionRoom,
        conversionOf,
        performCheckedUploadJob,
        performUploadConversions;
export 'src/migration.dart';
export 'src/presigned_upload.dart'
    hide
        UploadClaim,
        presignMediaUpload,
        presignedStagingDirectory,
        readUploadToken;
export 'src/setup.dart';
