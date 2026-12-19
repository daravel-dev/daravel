import 'dart:typed_data';

import 'package:daravel_medialibrary/daravel_medialibrary.dart';
// The conversion's own boundary with the image library; not exported.
import 'package:daravel_medialibrary/src/image_guard.dart';
import 'package:image/image.dart' as img;
// What package:image wraps around every decoder entry point.
// ignore: implementation_imports
import 'package:image/src/formats/_guard_decode.dart';
import 'package:test/test.dart';

import 'conversion_limits_test.dart' show tiffPage;

/// What the image library throws while it reads, decodes or encodes a file
/// reaches the conversion as this library's exceptions. The errors are
/// thrown here on purpose: no file is known to make the library throw one
/// since a 16-bit image goes to the GIF encoder as 8 bits.
void main() {
  test('an Error of the image library is an ImageLibraryException, an '
      'ImageConversionException (its job fails once)', () {
    expect(
      () => guardImageCall<void>(() => throw RangeError('index 35494')),
      throwsA(
        isA<ImageLibraryException>()
            .having((e) => e.errorType, 'errorType', 'RangeError')
            .having(
              (e) => e.message,
              'message',
              'The image library failed (RangeError): '
                  'RangeError: index 35494',
            ),
      ),
    );
    expect(
      () => guardImageCall<void>(() => throw StateError('bad state')),
      throwsA(isA<ImageConversionException>()),
    );
  });

  test('running out of memory or stack is thrown as it is', () {
    expect(
      () => guardImageCall<void>(() => throw OutOfMemoryError()),
      throwsA(isA<OutOfMemoryError>()),
    );
    expect(
      () => guardImageCall<void>(() => throw StackOverflowError()),
      throwsA(isA<StackOverflowError>()),
    );
  });

  // package:image runs every decoder entry point in guardDecode, which
  // throws what is not an ImageException as an ImageException of
  // 'Invalid image data: $error'.
  test('running out of memory or stack while decoding is thrown as it is, '
      'though the decoder wraps it as invalid data', () {
    for (final error in <Error>[OutOfMemoryError(), StackOverflowError()]) {
      expect(
        () => guardDecode<void>(() => throw error),
        throwsA(isA<img.ImageException>()),
        reason: 'what the decoder throws',
      );
      expect(
        () => guardImageCall<void>(() => guardDecode<void>(() => throw error)),
        throwsA(
          isA<Error>().having((e) => e.runtimeType, 'type', error.runtimeType),
        ),
      );
    }
  });

  test('an Error the decoder wraps as invalid data is an '
      'ImageLibraryException with its type', () {
    for (final (error, type) in <(Object, String)>[
      (RangeError.index(5, const [1]), 'RangeError'),
      (RangeError('index 35494'), 'RangeError'),
      (StateError('bad'), 'StateError'),
      (ArgumentError('bad'), 'ArgumentError'),
      (UnsupportedError('bad'), 'UnsupportedError'),
      ('Unsupported color mode', 'unknown'),
    ]) {
      expect(
        () => guardImageCall<void>(() => guardDecode<void>(() => throw error)),
        throwsA(
          isA<ImageLibraryException>().having(
            (e) => e.errorType,
            'errorType',
            type,
          ),
        ),
        reason: '$error',
      );
    }
    // A real file: a JPEG whose scans have no Huffman tables.
    final noTables = Uint8List.fromList([
      0xFF, 0xD8, 0xFF, 0xDB, 0, 67, 0, ...List.filled(64, 1), //
      0xFF, 0xC2, 0, 11, 8, 0, 48, 0, 64, 1, 1, 0x11, 0,
      0xFF, 0xDA, 0, 8, 1, 1, 0, 0, 0, 0,
      0xFF, 0xD9,
    ]);
    expect(
      () => convertImageSync(noTables, {}),
      throwsA(
        isA<ImageLibraryException>().having(
          (e) => e.errorType,
          'errorType',
          'LateInitializationError',
        ),
      ),
    );
  });

  test('every message package:image gives past its pixel limits is an '
      'ImageTooLargeException', () {
    for (final message in [
      'Image dimensions 10x10 exceed the maximum of 50 pixels',
      'Image of 60x40 with 5 samples a pixel exceeds the maximum of 4000 '
          'pixels',
      'Animation frames exceed the maximum of 50 pixels',
      'TIFF pages exceed the maximum of 50 pixels',
      'JPEG dimensions 10x10 exceed the maximum of 50 pixels',
    ]) {
      expect(
        () => guardImageCall<void>(() => throw img.ImageException(message)),
        throwsA(isA<ImageTooLargeException>()),
        reason: message,
      );
    }
    // Five samples count as 1.25 pixels against the header check, and as
    // two to the decoder's own, which refuses this page.
    final fiveSamples = tiffPage({
      256: 60, // ImageWidth
      257: 40, // ImageLength
      258: 8, // BitsPerSample
      259: 1, // Compression: none
      262: 1, // PhotometricInterpretation: BlackIsZero
      277: 5, // SamplesPerPixel
      278: 40, // RowsPerStrip
    }, Uint8List(60 * 40 * 5));
    expect(
      () => convertImageSync(fiveSamples, {}, maxPixels: 4000),
      throwsA(
        isA<ImageTooLargeException>().having(
          (e) => e.message,
          'message',
          contains('exceeds the maximum'),
        ),
      ),
    );
  });

  test('given the limit, a limit message naming another number is a '
      'damaged file, not one too large', () {
    const message = 'JPEG dimensions 128x96 exceed the maximum of 3072 pixels';
    expect(
      () => guardImageCall<void>(
        () => throw img.ImageException(message),
        maxPixels: 40000000,
      ),
      throwsA(
        isA<ImageConversionException>().having(
          (e) => e,
          'type',
          isNot(isA<ImageTooLargeException>()),
        ),
      ),
    );
    expect(
      () => guardImageCall<void>(
        () => throw img.ImageException(message),
        maxPixels: 3072,
      ),
      throwsA(isA<ImageTooLargeException>()),
    );
  });

  test("the library's own exceptions keep their meaning", () {
    expect(
      () => guardImageCall<void>(
        () => throw img.ImageException(
          'Image dimensions 10x10 exceed the maximum of 50 pixels',
        ),
      ),
      throwsA(isA<ImageTooLargeException>()),
    );
    expect(
      () => guardImageCall<void>(
        () => throw img.ImageException('Invalid PNG chunk'),
      ),
      throwsA(
        isA<ImageConversionException>().having(
          (e) => e is ImageTooLargeException,
          'too large',
          isFalse,
        ),
      ),
    );
  });

  test('our own checks between the library calls throw as they are', () {
    // Under a limit of 100 pixels, each of these asks for more, refused by
    // the plan of the conversion before the library is called.
    final png = img.encodePng(img.Image(width: 2, height: 2));
    final tooLarge = isA<ImageTooLargeException>()
        .having((e) => e is ImageLibraryException, 'library', isFalse)
        .having(
          (e) => e.message,
          'message',
          startsWith('The conversion would make'),
        );
    for (final manipulations in <Map<String, List<Object?>>>[
      {
        'width': [20],
      },
      {
        'fit': ['fill', 20, 20],
      },
    ]) {
      expect(
        () => convertImageSync(png, manipulations, maxPixels: 100),
        throwsA(tooLarge),
        reason: '$manipulations',
      );
    }
  });

  test('an Exception that is not the library\'s is not touched', () {
    expect(
      () => guardImageCall<void>(() => throw const FormatException('ours')),
      throwsA(isA<FormatException>()),
    );
  });
}
