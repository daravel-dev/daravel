// Follows spatie/laravel-medialibrary and spatie/image, Copyright (c)
// Spatie bvba, MIT License: see THIRD_PARTY_NOTICES.md.
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:daravel/daravel.dart' show Concurrency;
import 'package:image/image.dart' as img;

import 'config.dart';
import 'conversion_gate.dart';
import 'image_checks.dart';
import 'image_guard.dart';

/// How [Conversion.fit] fits an image into a box (spatie/image's `Fit`).
enum Fit {
  /// Within the box, aspect ratio kept; may upsize.
  contain,

  /// Within the box, aspect ratio kept; never upsizes.
  max,

  /// Like [max], then the canvas is filled up to the box.
  fill,

  /// Exactly the box, aspect ratio ignored.
  stretch,

  /// Covers the box, aspect ratio kept, the rest cropped from the center.
  crop,

  /// Like [contain], then the canvas is filled up to the box.
  fillMax,
}

/// Where [Conversion.crop] cuts from (spatie/image's `CropPosition`).
enum CropPosition {
  /// Keep the top left.
  topLeft,

  /// Keep the top.
  top,

  /// Keep the top right.
  topRight,

  /// Keep the left.
  left,

  /// Keep the center.
  center,

  /// Keep the right.
  right,

  /// Keep the bottom left.
  bottomLeft,

  /// Keep the bottom.
  bottom,

  /// Keep the bottom right.
  bottomRight,
}

/// The image formats a conversion can write. `package:image` decodes WebP
/// but has no WebP or AVIF encoder, so those are not offered.
enum ImageFormat {
  /// JPEG.
  jpg('jpg'),

  /// PNG.
  png('png'),

  /// GIF.
  gif('gif'),

  /// BMP.
  bmp('bmp'),

  /// TIFF.
  tiff('tiff');

  /// A format written with [extension].
  const ImageFormat(this.extension);

  /// The file extension.
  final String extension;

  /// The format of [extension], or null.
  static ImageFormat? fromExtension(String extension) =>
      switch (extension.toLowerCase()) {
        'jpg' || 'jpeg' || 'pjpg' => jpg,
        'png' => png,
        'gif' => gif,
        'bmp' => bmp,
        'tif' || 'tiff' => tiff,
        _ => null,
      };
}

/// A conversion (Spatie's `Conversion`): a name and the manipulations that
/// make it from the original image.
///
/// Manipulations run in the order they are first set, as Spatie's
/// `Manipulations` applies them, and each one acts on the result of the
/// previous: `width(200).height(200)` resizes to a width of 200, then that
/// result to a height of 200. Use [fit] to fit an image into a box.
///
/// Like Spatie, a conversion writes a JPEG unless [format] or
/// [keepOriginalImageFormat] says otherwise.
final class Conversion {
  /// A conversion named [name].
  Conversion(this.name);

  /// The conversion's name, used in URLs.
  final String name;

  final Map<String, List<Object?>> _manipulations = {
    'format': ['jpg'],
  };
  final List<String> _collections = [];
  bool? _queued;
  bool _keepOriginalImageFormat = false;

  /// Resizes to [width], height following the aspect ratio.
  Conversion width(int width) => _set('width', [width]);

  /// Resizes to [height], width following the aspect ratio.
  Conversion height(int height) => _set('height', [height]);

  /// Fits the image into [width] × [height] the way [fit] says.
  Conversion fit(Fit fit, [int? width, int? height]) =>
      _set('fit', [fit.name, width, height]);

  /// Cuts [width] × [height] out of the image at [position].
  Conversion crop(
    int width,
    int height, [
    CropPosition position = CropPosition.center,
  ]) => _set('crop', [width, height, position.name]);

  /// The encoder quality, 1 to 100 (JPEG). Spatie leaves it to GD, whose
  /// default is 75.
  Conversion quality(int quality) => _set('quality', [quality]);

  /// Writes the result as [format].
  Conversion format(ImageFormat format) => _set('format', [format.extension]);

  /// Makes the image grey.
  Conversion greyscale() => _set('greyscale', const []);

  /// Blurs by [amount], 0 to 100.
  Conversion blur(int amount) => _set('blur', [amount]);

  /// Keeps a JPEG, PNG or GIF original's format instead of [format].
  Conversion keepOriginalImageFormat() {
    _keepOriginalImageFormat = true;
    return this;
  }

  /// Only for media of these collections; every collection when none.
  Conversion performOnCollections(List<String> collections) {
    _collections.addAll(collections);
    return this;
  }

  /// Runs on the queue (Spatie's `queued()`).
  Conversion queued() {
    _queued = true;
    return this;
  }

  /// Runs while the file is added (Spatie's `nonQueued()`).
  Conversion nonQueued() {
    _queued = false;
    return this;
  }

  /// Whether it runs on the queue; [byDefault] is
  /// `QUEUE_CONVERSIONS_BY_DEFAULT` when neither [queued] nor [nonQueued]
  /// was called.
  bool shouldBeQueued(bool byDefault) => _queued ?? byDefault;

  /// Whether the conversion applies to files of [collection].
  bool shouldBePerformedOn(String collection) =>
      _collections.isEmpty ||
      _collections.contains('*') ||
      _collections.contains(collection);

  /// The manipulations as Spatie stores them, in order.
  Map<String, List<Object?>> get manipulations => {
    for (final entry in _manipulations.entries)
      entry.key: List.unmodifiable(entry.value),
  };

  /// The extension of the converted file for an original with
  /// [originalExtension] (Spatie's `getResultExtension()`).
  String resultExtension(String originalExtension) {
    if (_keepOriginalImageFormat &&
        const [
          'jpg',
          'jpeg',
          'pjpg',
          'png',
          'gif',
          'webp',
          'avif',
        ].contains(originalExtension.toLowerCase())) {
      // A WebP or AVIF original is kept in name only by Spatie's GD
      // driver; here the bytes would be JPEG, so name them so.
      return ImageFormat.fromExtension(originalExtension) == null
          ? 'jpg'
          : originalExtension;
    }
    final format = _manipulations['format']?.firstOrNull;
    return format is String && format.isNotEmpty ? format : originalExtension;
  }

  /// `<file name without extension>-<name>.<extension>` (Spatie's
  /// `DefaultFileNamer` and `getConversionFile()`).
  String fileName(String originalFileName) {
    final dot = originalFileName.lastIndexOf('.');
    final base = dot <= 0
        ? originalFileName
        : originalFileName.substring(0, dot);
    final extension = dot <= 0 ? '' : originalFileName.substring(dot + 1);
    final result = resultExtension(extension);
    return result.isEmpty ? '$base-$name' : '$base-$name.$result';
  }

  Conversion _set(String name, List<Object?> arguments) {
    _manipulations[name] = arguments;
    return this;
  }
}

/// Thrown when an image cannot be decoded or a manipulation is invalid.
final class ImageConversionException implements Exception {
  /// An image could not be converted: [message].
  const ImageConversionException(this.message);

  /// What failed.
  final String message;

  @override
  String toString() => 'ImageConversionException: $message';
}

/// Thrown when an image's header declares more pixels or frames than
/// conversions take (`MEDIA_MAX_IMAGE_PIXELS`, counted as 8-bit RGBA, and
/// `MEDIA_MAX_IMAGE_FRAMES`), or more metadata than they keep, before
/// anything is decoded, or when a conversion would make an image of more
/// pixels than `MEDIA_MAX_IMAGE_PIXELS`, before it is made. The original
/// file stays stored; its conversions are not made.
final class ImageTooLargeException extends ImageConversionException {
  /// The image was refused for [message].
  const ImageTooLargeException(super.message);

  @override
  String toString() => 'ImageTooLargeException: $message';
}

/// Thrown when the image library throws an [Error] reading, decoding,
/// manipulating or encoding a file (a defect of it, met on this file): the
/// file is not converted, and its conversion job fails at once instead of
/// trying again.
final class ImageLibraryException extends ImageConversionException {
  /// The library threw [errorType] with [detail].
  const ImageLibraryException(this.errorType, String detail)
    : super('The image library failed ($errorType): $detail');

  /// The type of what the library threw, as `RangeError`.
  final String errorType;

  @override
  String toString() => 'ImageLibraryException: $message';
}

/// How many conversion turns of this isolate are running right now: calls
/// of [convertImage], and the media whose conversions the media library
/// makes together; those waiting for their turn are not counted.
int get activeImageConversions => conversionGate.active;

/// How many images this isolate has decoded for conversions.
int get imageDecodes => _imageDecodes;

int _imageDecodes = 0;

/// How many times this isolate has copied a decoded image, for a filter
/// that changes it in place while another conversion still needs it.
int get imageCopies => _imageCopies;

int _imageCopies = 0;

/// Whether `package:image` can decode files of [mimeType] or with
/// [extension] (JPEG, PNG, GIF, WebP, BMP, TIFF).
bool canConvert({String? mimeType, String? extension}) {
  const mimes = {
    'image/jpeg',
    'image/png',
    'image/gif',
    'image/webp',
    'image/bmp',
    'image/x-ms-bmp',
    'image/tiff',
  };
  if (mimeType != null && mimes.contains(mimeType.toLowerCase())) {
    return true;
  }
  return extension != null &&
      (ImageFormat.fromExtension(extension) != null ||
          extension.toLowerCase() == 'webp');
}

/// Applies [manipulations] (from [Conversion.manipulations]) to the image
/// in [bytes] and encodes the result, on a worker of the framework's
/// `Concurrency` pool so decoding and resizing do not hold up the event
/// loop.
///
/// At most [maxConcurrent] conversions of this isolate run at once; the
/// others wait for their turn, in the urgent lane of the media library's
/// conversions (ahead of queued conversions and `media:regenerate`). The
/// image is refused as [convertImageSync] says, past [maxPixels] or
/// [maxFrames].
Future<Uint8List> convertImage(
  Uint8List bytes,
  Map<String, List<Object?>> manipulations, {
  int maxPixels = MediaLibraryConfig.defaultMaxImagePixels,
  int maxFrames = MediaLibraryConfig.defaultMaxImageFrames,
  int maxConcurrent = MediaLibraryConfig.defaultMaxConcurrentConversions,
}) async {
  if (maxConcurrent < 1) {
    throw RangeError.range(maxConcurrent, 1, null, 'maxConcurrent');
  }
  return conversionGate.run(
    () async {
      final [converted] = await Concurrency.runBytes([
        _task(bytes, manipulations, maxPixels, maxFrames),
      ]);
      return converted;
    },
    urgent: true,
    maxConcurrent: maxConcurrent,
  );
}

/// The task sent to the worker, built outside [convertImage] so it captures
/// only its arguments.
Uint8List Function() _task(
  Uint8List bytes,
  Map<String, List<Object?>> manipulations,
  int maxPixels,
  int maxFrames,
) =>
    () => convertImageSync(
      bytes,
      manipulations,
      maxPixels: maxPixels,
      maxFrames: maxFrames,
    );

/// What [convertImages] made: the [converted] images, in the order of
/// their manipulations, up to the first that failed, and that [failure].
typedef ConvertedImages = ({
  List<Uint8List> converted,
  (Object, StackTrace)? failure,
});

/// The conversions of one image, each of [manipulations] applied to the
/// image in [bytes], decoded once, on a worker as [convertImage] does.
///
/// They take one turn among the [maxConcurrent] of this isolate, in the
/// urgent lane when [urgent] and the background lane otherwise. When
/// [maxQueue] media already wait for a turn, the call fails at once with a
/// [ConversionQueueFullException]. [timeout] runs once the turn is given,
/// and bounds the conversions alone (the wait for a worker of the
/// framework's pool included, not the wait for a turn, which
/// [maxQueue] bounds): past it the call fails with a `TimeoutException`,
/// and the worker converting is stopped and replaced. A conversion that
/// fails ends the others: what was made before it comes back with the
/// failure.
Future<ConvertedImages> convertImages(
  Uint8List bytes,
  List<Map<String, List<Object?>>> manipulations, {
  int maxPixels = MediaLibraryConfig.defaultMaxImagePixels,
  int maxFrames = MediaLibraryConfig.defaultMaxImageFrames,
  int maxConcurrent = MediaLibraryConfig.defaultMaxConcurrentConversions,
  int? maxQueue,
  Duration? timeout,
  bool urgent = true,
}) async {
  if (maxConcurrent < 1) {
    throw RangeError.range(maxConcurrent, 1, null, 'maxConcurrent');
  }
  return conversionGate.run(
    () async {
      final [(made, error, stack)] = await Concurrency.run([
        _batchTask(bytes, manipulations, maxPixels, maxFrames),
      ], timeout: timeout);
      return (
        converted: [
          for (final image in made) image.materialize().asUint8List(),
        ],
        failure: error == null
            ? null
            : (error, StackTrace.fromString(stack ?? '')),
      );
    },
    urgent: urgent,
    maxConcurrent: maxConcurrent,
    maxQueue: maxQueue,
  );
}

/// The task of [convertImages]: each image made moves back without a
/// second copy, and a failure comes back with them.
(List<TransferableTypedData>, Object?, String?) Function() _batchTask(
  Uint8List bytes,
  List<Map<String, List<Object?>>> manipulations,
  int maxPixels,
  int maxFrames,
) => () {
  final ConvertedImages result;
  try {
    result = _convertAll(bytes, manipulations, maxPixels, maxFrames);
  } on Object catch (error, stackTrace) {
    return (<TransferableTypedData>[], error, '$stackTrace');
  }
  final (:converted, :failure) = result;
  return (
    [
      for (final image in converted) TransferableTypedData.fromList([image]),
    ],
    failure?.$1,
    failure == null ? null : '${failure.$2}',
  );
};

/// [convertImages] on the calling isolate: the image in [bytes] is checked
/// and decoded once, as [convertImageSync] does, and each of
/// [manipulations] is applied to that image and encoded, giving the bytes
/// [convertImageSync] gives for it, in the order of [manipulations]. The
/// first failure, in that order, is thrown.
List<Uint8List> convertImagesSync(
  Uint8List bytes,
  List<Map<String, List<Object?>>> manipulations, {
  int maxPixels = MediaLibraryConfig.defaultMaxImagePixels,
  int maxFrames = MediaLibraryConfig.defaultMaxImageFrames,
}) {
  final (:converted, :failure) = _convertAll(
    bytes,
    manipulations,
    maxPixels,
    maxFrames,
  );
  if (failure != null) {
    Error.throwWithStackTrace(failure.$1, failure.$2);
  }
  return converted;
}

/// The conversions of [convertImagesSync], up to the first that fails in
/// the order of [manipulations], and that failure; the checks and the
/// decoding throw.
///
/// Each conversion is planned first, on sizes alone, in order, up to the
/// first one refused. Those that run a filter on the decoded image itself
/// (`greyscale()` or `blur()` before anything that makes a new image),
/// which changes it in place, then run after the others, so that only
/// such a conversion with another one still to run after it works on a
/// copy of the decoded image. Whatever the order they run in, the result
/// is that of the order given: a conversion that fails ends the ones after
/// it, and every one before it is made.
ConvertedImages _convertAll(
  Uint8List bytes,
  List<Map<String, List<Object?>>> manipulations,
  int maxPixels,
  int maxFrames,
) {
  if (manipulations.isEmpty) {
    return (converted: const [], failure: null);
  }
  final image = _decode(bytes, maxPixels, maxFrames);
  var end = manipulations.length;
  (Object, StackTrace)? failure;
  final filtersDecoded = <int>{};
  for (final (index, each) in manipulations.indexed) {
    final plan = _Plan.of(image, maxPixels);
    try {
      _manipulate(plan, each);
    } on Object catch (error, stackTrace) {
      end = index;
      failure = (error, stackTrace);
      break;
    }
    if (plan.filters.decoded) {
      filtersDecoded.add(index);
    }
  }
  final order = [
    for (var i = 0; i < end; i++)
      if (!filtersDecoded.contains(i)) i,
    for (var i = 0; i < end; i++)
      if (filtersDecoded.contains(i)) i,
  ];
  final made = List<Uint8List?>.filled(end, null);
  for (final (position, index) in order.indexed) {
    if (index >= end) {
      continue;
    }
    try {
      made[index] = _convert(
        image,
        manipulations[index],
        maxPixels,
        // Only the last conversion to run may change the decoded image.
        shared: order.skip(position + 1).any((next) => next < end),
      );
    } on Object catch (error, stackTrace) {
      end = index;
      failure = (error, stackTrace);
    }
  }
  return (
    converted: [for (var i = 0; i < end; i++) made[i]!],
    failure: failure,
  );
}

/// [convertImage] on the calling isolate.
///
/// The image's header is read first, and nothing is decoded when it
/// declares more than [maxPixels] pixels or more than [maxFrames] frames:
/// [ImageTooLargeException]. The pixels are counted as 8-bit RGBA, 4 bytes
/// each: width x height, times the frames of an animation (each decoded to
/// the whole canvas), the pages of a TIFF added up, and a pixel that
/// `package:image` decodes to more than 4 bytes counts as its bytes over 4
/// (a 16-bit RGBA PNG twice, a 32-bit RGBA TIFF four times, a 64-bit float
/// one 32 times); a pixel of fewer counts as one. The buffer a TIFF is
/// decoded into, a strip or a tile at a time, is held to [maxPixels] the
/// same way. The image is then decoded by a decoder held to [maxPixels] as
/// well; what `package:image` refuses there, or finds damaged, is thrown as
/// an [ImageConversionException]. Content other than JPEG, PNG, GIF, WebP,
/// BMP and TIFF, whatever the file is named, is not converted
/// ([ImageConversionException]). Each image the manipulations make, resized
/// (every frame), cut or on a canvas, is held to [maxPixels] the same way
/// before it is allocated: `width(100)` of a 1 x 40 000 image would make
/// 100 x 4 000 000 pixels, and is refused ([ImageTooLargeException]).
Uint8List convertImageSync(
  Uint8List bytes,
  Map<String, List<Object?>> manipulations, {
  int maxPixels = MediaLibraryConfig.defaultMaxImagePixels,
  int maxFrames = MediaLibraryConfig.defaultMaxImageFrames,
}) => _convert(
  _decode(bytes, maxPixels, maxFrames),
  manipulations,
  maxPixels,
  shared: false,
);

/// The image in [bytes], checked and decoded as [convertImageSync] says,
/// with its EXIF rotation applied.
img.Image _decode(Uint8List given, int maxPixels, int maxFrames) {
  // package:image reads some parts of a file (a TIFF's deflate or JPEG
  // strips) as views of the buffer behind the bytes it is given: a view of
  // part of a larger buffer is copied, so nothing past it is read.
  final bytes =
      given.offsetInBytes != 0 ||
          given.lengthInBytes != given.buffer.lengthInBytes
      ? Uint8List.fromList(given)
      : given;
  final img.Image? decoded;
  try {
    final decoder = checkedImageDecoder(
      bytes,
      maxPixels: maxPixels,
      maxFrames: maxFrames,
    );
    _imageDecodes++;
    decoded = guardImageCall(() => decoder.decode(bytes), maxPixels: maxPixels);
  } on img.ImageException catch (error) {
    // Bad data, or a size past the decoder's own limit that the header
    // does not tell (a TIFF tile, samples beyond four a pixel).
    throw ImageConversionException(error.message);
  }
  if (decoded == null) {
    throw const ImageConversionException('The file is not a known image.');
  }
  final image = decoded;
  // Camera photos carry their rotation in EXIF; apply it, as Spatie's
  // drivers do on load. bakeOrientation copies the image even when there
  // is nothing to turn, which would double the memory of the conversion.
  final exif = image.exif.imageIfd;
  if (exif.hasOrientation && exif.orientation != 1) {
    return guardImageCall(() => img.bakeOrientation(image));
  }
  exif.orientation = null;
  return image;
}

/// [manipulations] applied to [image] and encoded. When [shared], [image]
/// is left as it was, for the next conversion: a filter that works in
/// place works on a copy.
Uint8List _convert(
  img.Image image,
  Map<String, List<Object?>> manipulations,
  int maxPixels, {
  required bool shared,
}) {
  // The manipulations run on the image's size first, which refuses any
  // image they would make past maxPixels before one is allocated, then on
  // its pixels, by the same rules.
  _manipulate(_Plan.of(image, maxPixels), manipulations);
  final (_Pixels(image: result), quality, format) = _manipulate(
    _Pixels(image, shared: shared),
    manipulations,
  );
  return guardImageCall(
    () => switch (ImageFormat.fromExtension(format)) {
      ImageFormat.png => img.encodePng(result),
      ImageFormat.gif => img.encodeGif(result),
      ImageFormat.bmp => img.encodeBmp(result),
      ImageFormat.tiff => img.encodeTiff(result),
      // GD's default JPEG quality when none is set.
      ImageFormat.jpg || null => img.encodeJpg(result, quality: quality ?? 75),
    },
  );
}

/// [manipulations] applied to [picture], in their order, with the quality
/// and format they set.
(P, int?, String) _manipulate<P extends _Picture<P>>(
  P picture,
  Map<String, List<Object?>> manipulations,
) {
  int? quality;
  var format = 'jpg';
  for (final MapEntry(key: name, value: args) in manipulations.entries) {
    switch (name) {
      case 'width':
        picture = _width(picture, _side(name, args[0]! as int));
      case 'height':
        picture = _height(picture, _side(name, args[0]! as int));
      case 'fit':
        final (width, height) = (args[1] as int?, args[2] as int?);
        picture = _fit(
          picture,
          Fit.values.byName(args[0]! as String),
          width == null ? null : _side(name, width),
          height == null ? null : _side(name, height),
        );
      case 'crop':
        picture = _crop(
          picture,
          _side(name, args[0]! as int),
          _side(name, args[1]! as int),
          CropPosition.values.byName(args[2]! as String),
        );
      case 'quality':
        quality = args[0]! as int;
      case 'format':
        format = args[0]! as String;
      case 'greyscale':
        picture = picture.greyscale();
      case 'blur':
        final amount = (args[0]! as int).clamp(0, 100);
        if (amount > 0) {
          picture = picture.blur(math.max(1, amount ~/ 2));
        }
      default:
        throw ImageConversionException('Unknown manipulation [$name].');
    }
  }
  return (picture, quality, format);
}

/// [size], a width or height [manipulation] asks for, when it is at least
/// 1. `package:image` takes 0 or less as "keep the aspect ratio" when it
/// resizes, and refuses it when it crops or encodes.
int _side(String manipulation, int size) {
  if (size < 1) {
    throw ImageConversionException(
      'A size in [$manipulation] must be at least 1, not $size.',
    );
  }
  return size;
}

/// What the manipulations work on: an image's pixels ([_Pixels]), or only
/// its size, to plan them ([_Plan]).
abstract interface class _Picture<P extends _Picture<P>> {
  int get width;

  int get height;

  /// Every frame resized to [width] x [height].
  P resize(int width, int height);

  /// The [width] x [height] of every frame at [x], [y].
  P crop(int x, int y, int width, int height);

  /// The first frame centered on a white canvas of [width] x [height].
  P onCanvas(int width, int height);

  P greyscale();

  P blur(int radius);
}

/// The pixels of [image]. A [shared] image, the decoded one that other
/// conversions start from too, is copied before a filter changes it in
/// place; the images the manipulations make are their own.
final class _Pixels implements _Picture<_Pixels> {
  _Pixels(this.image, {this.shared = false});

  final img.Image image;

  final bool shared;

  img.Image get _own {
    if (!shared) {
      return image;
    }
    _imageCopies++;
    return image.clone();
  }

  @override
  int get width => image.width;

  @override
  int get height => image.height;

  @override
  _Pixels resize(int width, int height) => _Pixels(
    guardImageCall(
      () => img.copyResize(
        image,
        width: width,
        height: height,
        interpolation: img.Interpolation.cubic,
      ),
    ),
  );

  @override
  _Pixels crop(int x, int y, int width, int height) => _Pixels(
    guardImageCall(
      () => img.copyCrop(image, x: x, y: y, width: width, height: height),
    ),
  );

  @override
  _Pixels onCanvas(int width, int height) => _Pixels(
    guardImageCall(() {
      final canvas = img.Image(
        width: width,
        height: height,
        numChannels: math.max(3, image.numChannels),
      );
      img.fill(canvas, color: img.ColorRgba8(255, 255, 255, 255));
      return img.compositeImage(
        canvas,
        image,
        dstX: (width - image.width) ~/ 2,
        dstY: (height - image.height) ~/ 2,
      );
    }),
  );

  // grayscale and gaussianBlur change the image they are given.
  @override
  _Pixels greyscale() {
    final own = _own;
    return _Pixels(guardImageCall(() => img.grayscale(own)));
  }

  @override
  _Pixels blur(int radius) {
    final own = _own;
    return _Pixels(guardImageCall(() => img.gaussianBlur(own, radius: radius)));
  }
}

/// The size of an image the manipulations make, and the memory
/// `package:image` 4.13.1 allocates for it: [frames] frames of [width] x
/// [height] pixels of [pixelBytes] bytes each. Each image made past
/// [maxPixels], counted as the decoded image is (pixels of 8-bit RGBA),
/// is refused with [ImageTooLargeException] before it is allocated.
final class _Plan implements _Picture<_Plan> {
  _Plan(
    this.width,
    this.height, {
    required this.frames,
    required this.pixelBytes,
    required this.convertedBytes,
    required this.maxPixels,
    required this.filters,
    this.decoded = false,
  });

  /// The plan of [image], held to [maxPixels].
  factory _Plan.of(img.Image image, int maxPixels) {
    final bytes = image.data!.lengthInBytes / (image.width * image.height);
    return _Plan(
      image.width,
      image.height,
      frames: image.numFrames,
      pixelBytes: bytes,
      // greyscale and gaussianBlur convert a palette image to its
      // palette's channels.
      convertedBytes: image.hasPalette
          ? image.numChannels * image.bitsPerChannel / 8
          : bytes,
      maxPixels: maxPixels,
      filters: _Filters(),
      decoded: true,
    );
  }

  /// Whether this is the decoded image itself, not one made from it.
  final bool decoded;

  /// What the filters of the plan work on, shared by every plan made
  /// from this one.
  final _Filters filters;

  @override
  final int width;

  @override
  final int height;

  final int frames;

  final double pixelBytes;

  /// [pixelBytes] once greyscale or blur has converted a palette.
  final double convertedBytes;

  final int maxPixels;

  /// The image [made] next, refused past [maxPixels] or with a side longer
  /// than [maxImageSide].
  _Plan _made(_Plan made) {
    final area = made.width.toDouble() * made.height * made.frames;
    final counted = area * math.max(1, made.pixelBytes / 4);
    if (counted > maxPixels) {
      final memory = counted > area
          ? ', which take as much memory as ${counted.toStringAsFixed(0)} '
                'pixels of 8-bit RGBA'
          : '';
      throw ImageTooLargeException(
        'The conversion would make an image of ${made.width} x '
        '${made.height} pixels'
        '${made.frames > 1 ? ' in ${made.frames} frames' : ''}$memory, past '
        'the limit of $maxPixels pixels (MEDIA_MAX_IMAGE_PIXELS); it was not '
        'converted.',
      );
    }
    if (made.width > maxImageSide || made.height > maxImageSide) {
      throw ImageTooLargeException(
        'The conversion would make an image of ${made.width} x '
        '${made.height} pixels, a side longer than $maxImageSide; it was not '
        'converted.',
      );
    }
    return made;
  }

  _Plan _with(
    int width,
    int height, {
    int? frames,
    double? pixelBytes,
    double? convertedBytes,
  }) => _Plan(
    width,
    height,
    frames: frames ?? this.frames,
    pixelBytes: pixelBytes ?? this.pixelBytes,
    convertedBytes: convertedBytes ?? this.convertedBytes,
    maxPixels: maxPixels,
    filters: filters,
  );

  @override
  _Plan resize(int width, int height) => _made(_with(width, height));

  // copyCrop makes no image larger than the one it cuts, already held.
  @override
  _Plan crop(int x, int y, int width, int height) => _with(width, height);

  // A canvas of 8-bit RGB or RGBA, of one frame: a pixel counts as one.
  @override
  _Plan onCanvas(int width, int height) =>
      _made(_with(width, height, frames: 1, pixelBytes: 4, convertedBytes: 4));

  @override
  _Plan greyscale() {
    filters.decoded |= decoded;
    return _made(_with(width, height, pixelBytes: convertedBytes));
  }

  // gaussianBlur converts a palette too, and works on a copy of each frame
  // of the same size.
  @override
  _Plan blur(int radius) {
    filters.decoded |= decoded;
    return _made(_with(width, height, pixelBytes: convertedBytes));
  }
}

/// Whether a filter of a plan works on the decoded image itself, which
/// changes it in place.
final class _Filters {
  bool decoded = false;
}

double _aspect(_Picture<Object?> picture) => picture.width / picture.height;

/// spatie/image's `width()`: the height follows the aspect ratio.
P _width<P extends _Picture<P>>(P picture, int width) =>
    _resize(picture, width, math.max(1, (width / _aspect(picture)).round()));

/// spatie/image's `height()`: the width follows the aspect ratio.
P _height<P extends _Picture<P>>(P picture, int height) =>
    _resize(picture, math.max(1, (height * _aspect(picture)).round()), height);

P _resize<P extends _Picture<P>>(P picture, int width, int height) =>
    width == picture.width && height == picture.height
    ? picture
    : picture.resize(width, height);

/// spatie/image's `Fit::calculateSize()` and `Size::resize()`.
(int, int) _size(
  int width,
  int height,
  int desiredWidth,
  int desiredHeight, {
  required bool preserveAspect,
  required bool doNotUpsize,
}) {
  (int, int) resizeWidth((int, int) size) {
    final newWidth = doNotUpsize
        ? math.min(desiredWidth, size.$1)
        : desiredWidth;
    var newHeight = size.$2;
    if (preserveAspect) {
      final calculated = math.max(1, (newWidth / (size.$1 / size.$2)).round());
      newHeight = doNotUpsize ? math.min(calculated, size.$2) : calculated;
    }
    return (newWidth, newHeight);
  }

  (int, int) resizeHeight((int, int) size) {
    final newHeight = doNotUpsize
        ? math.min(desiredHeight, size.$2)
        : desiredHeight;
    var newWidth = size.$1;
    if (preserveAspect) {
      final calculated = math.max(1, (newHeight * (size.$1 / size.$2)).round());
      newWidth = doNotUpsize ? math.min(calculated, size.$1) : calculated;
    }
    return (newWidth, newHeight);
  }

  final original = (width, height);
  final dominantWidth = resizeWidth(resizeHeight(original));
  final dominantHeight = resizeHeight(resizeWidth(original));
  return dominantHeight.$1 <= desiredWidth && dominantHeight.$2 <= desiredHeight
      ? dominantHeight
      : dominantWidth;
}

P _fit<P extends _Picture<P>>(P image, Fit fit, int? width, int? height) {
  final desiredWidth = width ?? image.width;
  final desiredHeight = height ?? image.height;
  switch (fit) {
    case Fit.crop:
      // spatie/image's fitCrop(): scale on the side that covers the box,
      // then a centered canvas of the box.
      final originalAspect = _aspect(image);
      var result = image;
      if (image.width < desiredWidth || image.height < desiredHeight) {
        result = desiredWidth < desiredHeight
            ? _height(result, desiredHeight)
            : _width(result, desiredWidth);
      }
      result = originalAspect > desiredWidth / desiredHeight
          ? _height(result, desiredHeight)
          : _width(result, desiredWidth);
      return _canvas(result, desiredWidth, desiredHeight);
    case Fit.fillMax:
      if (width == null || height == null) {
        throw const ImageConversionException(
          'Fit.fillMax needs a width and a height.',
        );
      }
      final (w, h) = _size(
        image.width,
        image.height,
        width,
        height,
        preserveAspect: true,
        doNotUpsize: false,
      );
      return _canvas(_resize(image, w, h), width, height);
    case Fit.contain || Fit.max || Fit.fill || Fit.stretch:
      final (w, h) = fit == Fit.stretch
          ? (desiredWidth, desiredHeight)
          : _size(
              image.width,
              image.height,
              desiredWidth,
              desiredHeight,
              preserveAspect: true,
              doNotUpsize: fit != Fit.contain,
            );
      final resized = _resize(image, w, h);
      return fit == Fit.fill
          ? _canvas(resized, desiredWidth, desiredHeight)
          : resized;
  }
}

/// spatie/image's `resizeCanvas()` centered: [image] on a white canvas of
/// [width] × [height], cut where it is larger.
P _canvas<P extends _Picture<P>>(P image, int width, int height) {
  if (image.width == width && image.height == height) {
    return image;
  }
  final cut = _crop(image, width, height, CropPosition.center);
  if (cut.width == width && cut.height == height) {
    return cut;
  }
  return cut.onCanvas(width, height);
}

/// spatie/image's `crop()` with its `calculateCropOffsets()`.
P _crop<P extends _Picture<P>>(
  P image,
  int width,
  int height,
  CropPosition position,
) {
  final w = math.min(width, image.width);
  final h = math.min(height, image.height);
  final dx = image.width - w;
  final dy = image.height - h;
  final (x, y) = switch (position) {
    CropPosition.topLeft => (0, 0),
    CropPosition.top => (dx ~/ 2, 0),
    CropPosition.topRight => (dx, 0),
    CropPosition.left => (0, dy ~/ 2),
    CropPosition.center => (dx ~/ 2, dy ~/ 2),
    CropPosition.right => (dx, dy ~/ 2),
    CropPosition.bottomLeft => (0, dy),
    CropPosition.bottom => (dx ~/ 2, dy),
    CropPosition.bottomRight => (dx, dy),
  };
  return image.crop(x, y, w, h);
}
