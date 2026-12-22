import 'package:image/image.dart' as img;

import 'conversion.dart';

/// Runs [body], a call into `package:image` (reading a file's header,
/// decoding, encoding), and turns what it throws into this library's
/// exceptions: an [img.ImageException] past a size limit into
/// [ImageTooLargeException], another one into [ImageConversionException],
/// and an [Error] (a defect of the image library for this file) into
/// [ImageLibraryException], so the file fails once instead of being tried
/// again. [OutOfMemoryError] and [StackOverflowError] are about the process,
/// not the file: thrown as they are. Not exported: the conversion's own
/// boundary, tested by its own tests.
///
/// `package:image` 4.13.1 runs every decoder entry point (`startDecode`,
/// `decode`, `decodeFrame`) in its `guardDecode`, which throws anything that
/// is not an [img.ImageException] as an [img.ImageException] of
/// `Invalid image data: <error>`. Such a message is read back: `Out of
/// Memory` and `Stack Overflow` (the `toString()` of [OutOfMemoryError] and
/// [StackOverflowError]) are thrown as those errors again, and anything
/// else, an [Error] of the decoder or a value it threw, becomes an
/// [ImageLibraryException] with the type its text starts with.
///
/// The pixel limits of `package:image` are told by their messages, which it
/// does not type: `... exceed the maximum of N pixels` (`checkPixels`, the
/// frames or pages of `PixelBudget`, a JPEG frame) and `... exceeds the
/// maximum of N pixels` (`checkSamples`, more than four samples a pixel).
/// Our own checks run first, on what the header read reports; the
/// package's own limits still cover what only decoding reaches. Should
/// those messages change, such a file becomes an [ImageConversionException]:
/// still refused, only named differently. With [maxPixels], the limit the
/// call was given, a limit message naming another number is an
/// [ImageConversionException]: a part of the file past the limit
/// `package:image` gives it (a TIFF tile's JPEG frame larger than its
/// tile) is a damaged file, not one too large.
T guardImageCall<T>(T Function() body, {int? maxPixels}) {
  try {
    return body();
  } on img.ImageException catch (error, stackTrace) {
    final message = error.message;
    final limit = _pixelLimit.firstMatch(message);
    if (limit != null) {
      throw maxPixels != null && limit.group(1) != '$maxPixels'
          ? ImageConversionException(message)
          : ImageTooLargeException('$message; it was not converted.');
    }
    if (message.startsWith(_wrapped)) {
      final wrapped = message.substring(_wrapped.length);
      switch (wrapped) {
        case 'Out of Memory':
          Error.throwWithStackTrace(const OutOfMemoryError(), stackTrace);
        case 'Stack Overflow':
          Error.throwWithStackTrace(const StackOverflowError(), stackTrace);
      }
      throw ImageLibraryException(_typeOf(wrapped), wrapped.split('\n').first);
    }
    throw ImageConversionException(message);
  } on OutOfMemoryError {
    rethrow;
  } on StackOverflowError {
    rethrow;
    // ignore: avoid_catching_errors
  } on Error catch (error) {
    // Only here, at the call into the image library: the Error is its
    // defect, met on one file; our own code outside throws as it is.
    throw ImageLibraryException(
      '${error.runtimeType}',
      '$error'.split('\n').first,
    );
  }
}

/// What `guardDecode` of `package:image` puts before what it wraps.
const String _wrapped = 'Invalid image data: ';

final RegExp _pixelLimit = RegExp(r'exceeds? the maximum of (\d+) pixels$');

/// The type of an error from its `toString()`: the name it starts with
/// (`RangeError (index): ...`, `LateInitializationError: ...`), or the type
/// whose text it starts with; `unknown` for anything else (a string the
/// decoder threw).
String _typeOf(String text) {
  final named = RegExp(r'^([A-Z][A-Za-z]*(?:Error|Exception))\b')
      .firstMatch(text);
  if (named != null) {
    return named.group(1)!;
  }
  for (final (prefix, type) in const [
    ('Bad state', 'StateError'),
    ('Invalid argument', 'ArgumentError'),
    ('Unsupported operation', 'UnsupportedError'),
    ('Concurrent modification', 'ConcurrentModificationError'),
    ('Null check operator', 'TypeError'),
    ("type '", 'TypeError'),
  ]) {
    if (text.startsWith(prefix)) {
      return type;
    }
  }
  return 'unknown';
}
