// The checks convertImageSync makes before package:image decodes an image.
// Not exported: the tests reach it through its src path.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'conversion.dart';
import 'exif_reads.dart';
import 'image_guard.dart';
import 'jpeg_walk.dart';

/// The most bytes of metadata `package:image` may keep for an image,
/// counted once for each frame that keeps a copy of it: 16 MiB, the limit
/// `package:image` itself puts on the values of one EXIF block. A camera's
/// EXIF fits in a JPEG segment of 64 KB, the ICC profiles of cameras and
/// screens are a few KB to a few hundred, a printer's a few MB at most; an
/// animation of 1 000 frames may keep 16 KB with each. A TIFF's
/// directories and tag values count against it too, a rational value as
/// 64 bytes.
const int imageMetadataBudget = 16 * 1024 * 1024;

/// The most directory entries `package:image` may parse for an image,
/// counted once for each frame that parses them: 65 536. Each becomes an
/// object of its own, some 250 bytes once read, so the 870 000 entries a
/// file of 10 MB can hold took 237 MiB. A camera's EXIF has a few hundred,
/// a fax TIFF of 1 000 pages some 20 000.
const int imageMetadataEntries = 65536;

/// What the directories of a TIFF structure (a TIFF file, or an EXIF block)
/// may declare beyond the bytes that hold them: values one directory shares
/// with another, which a well-formed file needs a few bytes of.
const int sharedMetadataSlack = 64 * 1024;

/// The longest side converted, of the image read and of any image a
/// manipulation makes: the most a JPEG or a GIF can hold. A long side
/// costs time even with few pixels (decoding and writing go row by row):
/// measured, a 1 x 1 000 000 PNG took 0.5 s and 40 000 000 rows about
/// 20 s; at 65 535, 64 ms or less in every format.
const int maxImageSide = 65535;

const String _notKnown = 'The file is not a known image.';

/// A decoder for [bytes], once their header is read and found within
/// [maxPixels] and [maxFrames], and their metadata within
/// [metadataBudget] bytes and [metadataEntries] directory entries; no
/// pixel is decoded yet. The decoder returned is held to [maxPixels] too,
/// for what only decoding reaches.
///
/// The container is walked first, without `package:image`: a TIFF's chain
/// of directories, a PNG's chunks, a WebP's chunks, a JPEG's segments.
img.Decoder checkedImageDecoder(
  Uint8List bytes, {
  required int maxPixels,
  required int maxFrames,
  int metadataBudget = imageMetadataBudget,
  int metadataEntries = imageMetadataEntries,
}) {
  if (maxPixels < 1) {
    throw RangeError.range(maxPixels, 1, null, 'maxPixels');
  }
  if (maxFrames < 1) {
    throw RangeError.range(maxFrames, 1, null, 'maxFrames');
  }
  // The format is told from the first bytes, not by package:image's
  // findDecoderForData, whose isValidFile reads a TIFF's first directory
  // and its values before any check here could.
  final format = imageFormatOf(bytes);
  switch (format) {
    case img.ImageFormat.tiff:
      _checkTiff(bytes, maxFrames, metadataBudget, metadataEntries);
    case img.ImageFormat.png:
      _checkPng(bytes, metadataBudget);
    case img.ImageFormat.webp:
      _checkWebP(bytes, metadataBudget, metadataEntries);
    default:
    // GIF keeps no metadata for its frames, and BMP has none. A JPEG's
    // EXIF is checked in the walk of its segments (_walkJpeg), which
    // follows the decoder's reading.
  }
  // A JPEG's size is the first frame header's that the decoder reads, as
  // the walk finds it: package:image's own probe (JpegData.readInfo) reads
  // a restart marker as a segment with a length, and can run past the end
  // of image into what follows it (the video of a motion photo).
  final jpeg = format == img.ImageFormat.jpg
      ? _walkJpeg(bytes, maxPixels, metadataEntries)
      : null;
  // The formats canConvert names, each with a probe for its header and the
  // decoder that decodes it. In package:image 4.13.1 these probes'
  // startDecode reads the header and the offsets of the data, and allocates
  // nothing in proportion to the size the header declares, so they have no
  // pixel limit of their own (0): one would throw in startDecode for a size
  // past it, before the checks below and their messages. The metadata it
  // reads was walked above. The other formats package:image reads are
  // refused unread: EXR and PSD, for two, decode their pixels inside
  // startDecode.
  final (img.Decoder probe, img.Decoder decoder) = switch (format) {
    img.ImageFormat.jpg => (
      img.JpegDecoder(maxPixels: 0),
      img.JpegDecoder(maxPixels: maxPixels),
    ),
    img.ImageFormat.png => (
      img.PngDecoder(maxPixels: 0),
      img.PngDecoder(maxPixels: maxPixels),
    ),
    img.ImageFormat.gif => (
      img.GifDecoder()..maxPixels = 0,
      img.GifDecoder()..maxPixels = maxPixels,
    ),
    img.ImageFormat.webp => (
      img.WebPDecoder()..maxPixels = 0,
      img.WebPDecoder()..maxPixels = maxPixels,
    ),
    img.ImageFormat.bmp => (
      img.BmpDecoder(maxPixels: 0),
      img.BmpDecoder(maxPixels: maxPixels),
    ),
    img.ImageFormat.tiff => (
      img.TiffDecoder(maxPixels: 0),
      img.TiffDecoder(maxPixels: maxPixels),
    ),
    _ => throw const ImageConversionException(_notKnown),
  };
  final header = jpeg?.header;
  if (jpeg != null && header == null) {
    throw const ImageConversionException(_notKnown);
  }
  final info = header != null
      ? _JpegHeader(header.width, header.height)
      : guardImageCall(() => probe.startDecode(bytes));
  if (info == null) {
    throw const ImageConversionException(_notKnown);
  }
  final frames = math.max(1, info.numFrames);
  if (frames > maxFrames) {
    throw ImageTooLargeException(
      'The image has $frames frames, past the limit of $maxFrames '
      '(MEDIA_MAX_IMAGE_FRAMES); it was not converted.',
    );
  }
  // In doubles, so no product overflows. Each frame of an animation is
  // decoded to the whole canvas; the pages of a TIFF have sizes, and
  // samples, of their own.
  final pages = info is img.TiffInfo ? info.images : const <img.TiffImage>[];
  final declared = info is img.TiffInfo
      ? pages.fold<double>(
          0,
          (sum, page) => sum + _area(page.width, page.height),
        )
      : _area(info.width, info.height) * frames;
  final counted = info is img.TiffInfo
      ? pages.fold<double>(0, (sum, page) => sum + tiffPageCount(page))
      : declared * (info is img.PngInfo ? _counts(pngPixelBytes(info)) : 1);
  if (counted > maxPixels) {
    final size = pages.length > 1
        ? '${pages.length} pages of ${declared.toStringAsFixed(0)} pixels '
              'in all'
        : '${info.width} x ${info.height} pixels'
              '${frames > 1 ? ' in $frames frames' : ''}';
    throw ImageTooLargeException(
      'The image is $size${_memory(counted, declared)}, past the limit of '
      '$maxPixels pixels (MEDIA_MAX_IMAGE_PIXELS); it was not converted.',
    );
  }
  // A TIFF is decoded a strip or a tile at a time, into a buffer that holds
  // the samples of one: of the whole page when it is one strip, or larger
  // than the page, which the header does not bound.
  for (final page in pages) {
    final bits = page.bitsPerSample;
    final tile = _area(page.tileWidth, page.tileHeight);
    final counted = tile * _counts(page.samplesPerPixel * ((bits + 7) ~/ 8));
    if (counted > maxPixels) {
      throw ImageTooLargeException(
        'A strip or tile of the image is ${page.tileWidth} x '
        '${page.tileHeight} pixels${_memory(counted, tile)}, past the limit '
        'of $maxPixels pixels (MEDIA_MAX_IMAGE_PIXELS); it was not '
        'converted.',
      );
    }
  }
  // Within the pixel limit, a long side still costs time.
  final sides = info is img.TiffInfo
      ? [for (final page in pages) (page.width, page.height)]
      : [(info.width, info.height)];
  for (final (width, height) in sides) {
    if (width > maxImageSide || height > maxImageSide) {
      throw ImageTooLargeException(
        'The image is $width x $height pixels, a side longer than '
        '$maxImageSide; it was not converted.',
      );
    }
  }
  if (jpeg != null) {
    _checkJpegScans(jpeg, maxPixels);
  } else if (format == img.ImageFormat.tiff) {
    _checkTiffJpegScans(bytes, pages, maxPixels, metadataEntries);
  }
  return decoder;
}

/// A JPEG's size, from the frame header the walk read.
final class _JpegHeader implements img.DecodeInfo {
  _JpegHeader(this.width, this.height);

  @override
  final int width;

  @override
  final int height;

  @override
  img.Color? get backgroundColor => null;

  @override
  int get numFrames => 1;
}

/// The format of [bytes] from their signature, for the formats
/// conversions take; null for any other content.
img.ImageFormat? imageFormatOf(Uint8List bytes) {
  bool at(int offset, List<int> signature) {
    if (bytes.length < offset + signature.length) {
      return false;
    }
    for (var i = 0; i < signature.length; i++) {
      if (bytes[offset + i] != signature[i]) {
        return false;
      }
    }
    return true;
  }

  if (at(0, const [0xff, 0xd8])) {
    return img.ImageFormat.jpg;
  }
  if (at(0, const [137, 80, 78, 71, 13, 10, 26, 10])) {
    return img.ImageFormat.png;
  }
  if (at(0, 'GIF87a'.codeUnits) || at(0, 'GIF89a'.codeUnits)) {
    return img.ImageFormat.gif;
  }
  if (at(0, 'RIFF'.codeUnits) && at(8, 'WEBP'.codeUnits)) {
    return img.ImageFormat.webp;
  }
  if (at(0, const [0x49, 0x49, 42, 0]) || at(0, const [0x4d, 0x4d, 0, 42])) {
    return img.ImageFormat.tiff;
  }
  if (at(0, 'BM'.codeUnits)) {
    return img.ImageFormat.bmp;
  }
  return null;
}

double _area(int width, int height) => width.toDouble() * height;

/// How many pixels a pixel of [bytes] counts as against
/// `MEDIA_MAX_IMAGE_PIXELS`: [bytes] over the 4 of 8-bit RGBA, and at
/// least 1.
double _counts(num bytes) => math.max(1, bytes / 4);

/// The words that say what [counted] pixels of [declared] count as, when
/// they count as more.
String _memory(double counted, double declared) => counted > declared
    ? ', which decode to as much memory as ${counted.toStringAsFixed(0)} '
          'pixels of 8-bit RGBA'
    : '';

/// The bytes `package:image` 4.13.1 allocates for a pixel of a PNG like
/// [info]: a sample of 16 bits takes 2 bytes (`ImageDataUint16`), of 8 one,
/// of fewer a part of one; a palette image keeps one index a pixel, and an
/// RGB image, or a grey one of 16 bits, with a transparent color gains an
/// alpha channel.
double pngPixelBytes(img.PngInfo info) {
  final transparent =
      info.transparency != null &&
      (info.colorType == img.PngColorType.rgb ||
          (info.colorType == img.PngColorType.grayscale && info.bits > 8));
  final channels = transparent
      ? 4
      : switch (info.colorType) {
          img.PngColorType.grayscaleAlpha => 2,
          img.PngColorType.rgb => 3,
          img.PngColorType.rgba => 4,
          _ => 1,
        };
  return channels * info.bits / 8;
}

/// The format `package:image` 4.13.1 decodes a TIFF [page] to
/// (`TiffImage.decode`).
img.Format _tiffFormat(img.TiffImage page) {
  final bits = page.bitsPerSample;
  final float = page.sampleFormat == img.TiffFormat.float;
  final signed = page.sampleFormat == img.TiffFormat.int;
  return switch (bits) {
    1 => img.Format.uint1,
    2 => img.Format.uint2,
    4 => img.Format.uint4,
    16 when float => img.Format.float16,
    32 when float => img.Format.float32,
    64 when float => img.Format.float64,
    8 when signed => img.Format.int8,
    16 when signed => img.Format.int16,
    32 when signed => img.Format.int32,
    16 => img.Format.uint16,
    32 => img.Format.uint32,
    _ => img.Format.uint8,
  };
}

/// The bytes `package:image` 4.13.1 allocates for a pixel of a TIFF
/// [page]: its channels times the bytes of a sample of its format, 2 for
/// 16 bits, 4 for 32, a part of one for fewer than 8, and 32 for a 64-bit
/// float, for which `ImageDataFloat64` allocates four doubles. A palette
/// image of up to 16 bits keeps one index a pixel; one of other samples
/// gets three channels, as `Image` keeps no palette for those formats.
/// CMYK decodes to three channels, CMYK with alpha to four.
double tiffPixelBytes(img.TiffImage page) {
  final format = _tiffFormat(page);
  final channels = _hasPalette(page)
      ? (_keepsPalette(format) ? 1 : 3)
      : page.channelsPerPixel;
  final sampleBytes = switch (format) {
    img.Format.uint1 => 1 / 8,
    img.Format.uint2 => 2 / 8,
    img.Format.uint4 => 4 / 8,
    img.Format.uint8 || img.Format.int8 => 1.0,
    img.Format.uint16 || img.Format.int16 || img.Format.float16 => 2.0,
    img.Format.uint32 || img.Format.int32 || img.Format.float32 => 4.0,
    img.Format.float64 => 32.0,
  };
  return channels * sampleBytes;
}

/// How many pixels of 8-bit RGBA a TIFF [page] counts as: its pixels by
/// [tiffPixelBytes], and its palette, which `package:image` allocates with
/// a color for every value a sample can take (65 536 colors of three
/// 16-bit channels for a 16-bit page), whatever the ColorMap holds.
double tiffPageCount(img.TiffImage page) {
  final format = _tiffFormat(page);
  final palette = _hasPalette(page) && _keepsPalette(format)
      ? (1 << page.bitsPerSample) * 3 * (format == img.Format.uint16 ? 2 : 1)
      : 0;
  return _area(page.width, page.height) * _counts(tiffPixelBytes(page)) +
      palette / 4;
}

bool _hasPalette(img.TiffImage page) =>
    page.colorMap != null &&
    page.photometricType == img.TiffPhotometricType.palette;

bool _keepsPalette(img.Format format) =>
    format == img.Format.uint1 ||
    format == img.Format.uint2 ||
    format == img.Format.uint4 ||
    format == img.Format.uint8 ||
    format == img.Format.uint16;

/// The bytes of a value of each TIFF field type, as `package:image` reads
/// them; it ignores types past 13.
const List<int> _typeSizes = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8, 4];

/// What a RATIONAL or SRATIONAL value of 8 bytes counts as against
/// [imageMetadataBudget]: `package:image` makes an object of each, kept in
/// a list, and the list of integers `TiffImage` reads it to, some 64 bytes
/// in all. Ten MB of them in a file took 259 MiB.
const int _rationalBytes = 64;

/// The EXIF, GPS and interoperability directories `package:image`'s EXIF
/// reader follows from each directory.
const Set<int> _subDirectoryTags = {0x8769, 0x8825, 0xa005};

/// What the TIFF structure in [bytes] from [start] to [end] declares:
/// [directories] in the chain from the header (at most [maxDirectories],
/// each read once), and of them and their EXIF, GPS and interoperability
/// directories (of the first [subDirectoriesOf]) the [entries], the
/// bytes of the directories and of the values held outside them ([all]),
/// and those bytes with each RATIONAL or SRATIONAL value counted as
/// [_rationalBytes] ([cost]).
({int directories, int entries, int all, int cost}) _tiffStructure(
  Uint8List bytes,
  int start,
  int end, {
  required int maxDirectories,
  required int subDirectoriesOf,
}) {
  final length = end - start;
  const none = (directories: 0, entries: 0, all: 0, cost: 0);
  if (length < 8) {
    return none;
  }
  final data = ByteData.sublistView(bytes, start, end);
  final Endian endian;
  if (data.getUint16(0) == 0x4949) {
    endian = Endian.little;
  } else if (data.getUint16(0) == 0x4d4d) {
    endian = Endian.big;
  } else {
    return none;
  }
  if (data.getUint16(2, endian) != 42) {
    return none;
  }
  var all = 0;
  var cost = 0;
  var entries = 0;
  var directories = 0;
  final subDirectories = <int>[];

  /// Adds the directory at [offset]; returns where its entries end, or -1
  /// when they do not fit in the data.
  int directory(int offset, {required bool chained}) {
    final count = data.getUint16(offset, endian);
    final fit = math.min(count, (length - offset - 2) ~/ 12);
    all += 2 + 12 * fit + 4;
    cost += 2 + 12 * fit + 4;
    entries += fit;
    for (var i = 0; i < fit; i++) {
      final entry = offset + 2 + 12 * i;
      final tag = data.getUint16(entry, endian);
      final type = data.getUint16(entry + 2, endian);
      if (type < 1 || type >= _typeSizes.length) {
        continue;
      }
      final size = data.getUint32(entry + 4, endian) * _typeSizes[type];
      if (size > 4) {
        // package:image refuses a value larger than the data.
        final held = math.min(size, length);
        all += held;
        cost += type == 5 || type == 10 ? held ~/ 8 * _rationalBytes : held;
      }
      if (chained &&
          directories < subDirectoriesOf &&
          _subDirectoryTags.contains(tag)) {
        // package:image follows the first value, as an integer.
        final at = size <= 4 ? entry + 8 : data.getUint32(entry + 8, endian);
        final first = _firstValue(data, at, type, endian);
        if (first != null) {
          subDirectories.add(first);
        }
      }
    }
    return fit == count ? offset + 2 + 12 * count : -1;
  }

  var offset = data.getUint32(4, endian);
  final visited = <int>{};
  while (offset != 0 &&
      offset + 2 <= length &&
      directories < maxDirectories &&
      visited.add(offset)) {
    final next = directory(offset, chained: true);
    directories++;
    if (next < 0 || next + 4 > length) {
      break;
    }
    offset = data.getUint32(next, endian);
  }
  for (final offset in subDirectories) {
    if (offset >= 0 && offset + 2 <= length) {
      directory(offset, chained: false);
    }
  }
  return (directories: directories, entries: entries, all: all, cost: cost);
}

/// The first value of [type] at [at] in [data] as an integer, as
/// `IfdValue.toInt` gives it, or null when it is not in the data or is not
/// an integer.
int? _firstValue(ByteData data, int at, int type, Endian endian) {
  final size = _typeSizes[type];
  if (at + size > data.lengthInBytes) {
    return null;
  }
  return switch (type) {
    1 || 7 => data.getUint8(at),
    6 => data.getInt8(at),
    3 => data.getUint16(at, endian),
    8 => data.getInt16(at, endian),
    4 || 13 => data.getUint32(at, endian),
    9 => data.getInt32(at, endian),
    5 when data.getUint32(at + 4, endian) == 0 => 0,
    5 => data.getUint32(at, endian) ~/ data.getUint32(at + 4, endian),
    10 when data.getInt32(at + 4, endian) == 0 => 0,
    10 => data.getInt32(at, endian) ~/ data.getInt32(at + 4, endian),
    _ => null,
  };
}

/// Refuses a TIFF file of more pages than [maxFrames], whose directories
/// and values overlap (each directory that shares one reads it again, and
/// `package:image` keeps a copy for each), whose directories and values
/// pass [budget] bytes (a rational value counted as [_rationalBytes]), or
/// whose directories pass [maxEntries] entries.
void _checkTiff(Uint8List bytes, int maxFrames, int budget, int maxEntries) {
  // package:image reads up to 1 024 directories, its EXIF reader the
  // directories of the first 64.
  final tiff = _tiffStructure(
    bytes,
    0,
    bytes.length,
    maxDirectories: math.min(1024, maxFrames + 1),
    subDirectoriesOf: 64,
  );
  if (tiff.directories > maxFrames) {
    throw ImageTooLargeException(
      'The image has more than $maxFrames pages, past the limit of '
      '$maxFrames (MEDIA_MAX_IMAGE_FRAMES); it was not converted.',
    );
  }
  _checkShared('The TIFF', tiff.all, bytes.length);
  if (tiff.cost > budget) {
    throw ImageTooLargeException(
      'The TIFF\'s directories and tag values count as ${tiff.cost} bytes, '
      'past the limit of $budget bytes of metadata; it was not converted.',
    );
  }
  _checkEntries(tiff.entries, 1, maxEntries);
}

/// Refuses [entries] directory entries, parsed for each of [frames]
/// frames, past [maxEntries].
void _checkEntries(int entries, int frames, int maxEntries) {
  if (entries * frames > maxEntries) {
    throw ImageTooLargeException(
      'The image\'s metadata has $entries directory entries'
      '${frames > 1 ? ' for each of its $frames frames' : ''}, past the '
      'limit of $maxEntries; it was not converted.',
    );
  }
}

/// Refuses an EXIF block of [length] bytes, or a TIFF file, whose
/// directories and values come to [all] bytes, more than the block holds
/// apart.
void _checkShared(String what, int all, int length) {
  if (all > length + sharedMetadataSlack) {
    throw ImageTooLargeException(
      '$what\'s directories and tag values come to $all bytes, more than '
      'the $length bytes that hold them: they share their data, which would '
      'be read again for each; it was not converted.',
    );
  }
}

/// Refuses the EXIF block in [bytes] from [start] to [end] whose
/// directories share their values (see [_checkShared]); returns its
/// directory entries, and what its rational values count as beyond their
/// bytes ([_rationalBytes]).
({int entries, int rationals}) _checkExif(Uint8List bytes, int start, int end) {
  final exif = _tiffStructure(
    bytes,
    start,
    end,
    maxDirectories: 64,
    subDirectoriesOf: 64,
  );
  _checkShared('The EXIF block', exif.all, end - start);
  return (entries: exif.entries, rationals: exif.cost - exif.all);
}

/// Refuses metadata of [perFrame] bytes, kept for each of [frames] frames,
/// past [budget].
void _checkKept(int perFrame, int frames, int budget) {
  if (perFrame * frames > budget) {
    throw ImageTooLargeException(
      'The image keeps $perFrame bytes of metadata (an ICC profile, EXIF, '
      'text)${frames > 1 ? ' for each of its $frames frames' : ''}, past '
      'the limit of $budget bytes of metadata; it was not converted.',
    );
  }
}

/// What a text chunk costs on top of its bytes: the entry of the map
/// `package:image` gives each frame.
const int _textEntryBytes = 64;

/// Refuses a PNG whose iCCP and tEXt chunks, which `package:image` keeps
/// with every frame of an animation, pass [budget] once counted for each
/// frame (fcTL chunk).
void _checkPng(Uint8List bytes, int budget) {
  final data = ByteData.sublistView(bytes);
  var kept = 0;
  var frames = 0;
  var offset = 8;
  while (offset + 8 <= bytes.length) {
    final length = data.getUint32(offset);
    final type = String.fromCharCodes(bytes, offset + 4, offset + 8);
    switch (type) {
      case 'iCCP':
        kept += length;
      case 'tEXt':
        kept += length + _textEntryBytes;
      case 'fcTL':
        frames++;
      case 'IEND':
        offset = bytes.length;
    }
    offset += 12 + length;
  }
  _checkKept(kept, math.max(1, frames), budget);
}

/// Refuses a WebP whose ICCP and EXIF chunks, which `package:image` keeps
/// with every frame of an animation, pass [budget] once counted for each
/// frame (ANMF chunk), a rational value of the EXIF as [_rationalBytes];
/// whose EXIF, which it parses again for each frame, passes [maxEntries]
/// entries counted so; or whose EXIF directories share their values.
void _checkWebP(Uint8List bytes, int budget, int maxEntries) {
  final data = ByteData.sublistView(bytes);
  var kept = 0;
  var entries = 0;
  var frames = 0;
  var offset = 12;
  while (offset + 8 <= bytes.length) {
    final size = data.getUint32(offset + 4, Endian.little);
    final type = String.fromCharCodes(bytes, offset, offset + 4);
    final end = math.min(bytes.length, offset + 8 + size);
    switch (type) {
      case 'ICCP':
        kept += size;
      case 'EXIF':
        final exif = _checkExif(bytes, offset + 8, end);
        kept += size + exif.rationals;
        entries += exif.entries;
      case 'ANMF':
        frames++;
    }
    offset += 8 + size + (size & 1);
  }
  _checkKept(kept, math.max(1, frames), budget);
  _checkEntries(entries, math.max(1, frames), maxEntries);
}

/// Walks a JPEG's segments before it is decoded: returns its scans and
/// the size of its frame header, and refuses EXIF and Huffman tables that
/// would make decoding slow. [_checkJpegScans] then refuses one with more
/// scans than its size allows: each scan is a pass over the frame, so a
/// small file of many scans takes a long time to decode, and the pixel
/// limit does not bound it.
///
/// - The segments are walked as the decoder reads them ([jpegScanBound]):
///   by their markers and lengths, stepping back three bytes after an
///   unknown marker where the decoder does, from the start of image to the
///   end of image or to where the decoder throws. What APPn and COM carry
///   (an EXIF thumbnail included) is passed over, and what follows the end
///   of image (the video of a motion photo, a second image) is not read.
///   The walk is linear in the file.
/// - Each APP1 the decoder parses as EXIF is read as `package:image`'s
///   EXIF reader reads it ([ExifReads]), and refused past [maxEntries]
///   entries read in all of them (twice for a stream decoded again), or
///   when the directories and values they read come to more than the
///   blocks hold ([_exifCheck]).
/// - A Huffman table (`FF C4`) whose 17 bytes and values run past its
///   segment fails the conversion as a damaged file: `package:image` would
///   read its values from the bytes after it, up to the end of the file,
///   and build a table of up to 4 080 codes from a segment of 21 bytes
///   (100 000 of them took about 6 s to decode, measured, indicative only).
///   No real file has one.
/// - Each scan counts the pixels of the 8 x 8 blocks it goes over: those
///   of the components its header names, as many times as it names each,
///   padded to whole MCUs as `package:image` lays them out, rounded up to
///   whole restart intervals (the decoder goes over every MCU of an
///   interval, whatever the size of the frame), and at least the blocks of
///   frame's size. An AC scan of a
///   progressive frame going more than 63 steps a block (its spectral end
///   up to 79, the end of the decoder's zigzag table) counts its steps in
///   63rds.
/// - A baseline JPEG the decoder decodes again (a second scan after a
///   first of every component) counts its first scan once more, and its
///   frame as [framePassScans] scans.
/// - At most `16 x maxPixels` scanned pixels: 16 scans of a grey 40 MP
///   frame, 64 of a 10 MP one. Measured (indicative only, on a shared
///   machine), the costliest files at the limit, 16 AC refinement scans of
///   a grey 40 MP frame, took about 2.4 to 3.4 s; a frame of 8 x 8 with a
///   restart interval of 65 535, a baseline 40 MP frame decoded again, or
///   scans naming a component four times took less. Real progressive JPEGs
///   (5 to 12 `FF DA`) stayed under a third of it.
JpegScans _walkJpeg(Uint8List bytes, int maxPixels, int maxEntries) {
  final reads = ExifReads(bytes, ExifTally(maxEntries: maxEntries));
  final counted = jpegScanBound(
    bytes,
    null,
    null,
    maxPixels,
    onExif: _exifCheck(reads),
  );
  if (counted.table >= 0) {
    throw ImageConversionException(
      'A Huffman table of the JPEG runs past its segment (at byte '
      '${counted.table}); it was not converted.',
    );
  }
  _checkDecodedAgain(reads, counted);
  return counted;
}

/// The budget of [_walkJpeg]'s scans, once the image's size is checked.
void _checkJpegScans(JpegScans counted, int maxPixels) {
  final again = (counted.decodes - 1) * framePassScans * counted.frame;
  if (counted.cost + again > maxPixels * 16.0) {
    throw ImageTooLargeException(
      'The JPEG holds up to ${counted.scans} scans of ${counted.width} x '
      '${counted.height} pixels, more than its size allows; it was not '
      'converted.',
    );
  }
}

/// The check of each EXIF block [reads] reads in a JPEG stream: refuses
/// one past the tally's entries (each entry becomes an object of its own)
/// or whose directories and values come to more than the blocks that hold
/// them (they share their data, read again for each).
void Function(int start, int end) _exifCheck(ExifReads reads) => (start, end) {
  reads.read(start, end);
  _checkExifTally(reads.tally);
};

void _checkExifTally(ExifTally tally) {
  if (tally.over) {
    throw ImageTooLargeException(
      'The image\'s EXIF has more than ${tally.maxEntries} directory '
      'entries to read, past the limit of ${tally.maxEntries}; it was not '
      'converted.',
    );
  }
  _checkShared('The EXIF', tally.structure, tally.held);
}

/// A stream the decoder decodes again reads its EXIF again, with a reader
/// of its own: its entries count twice.
void _checkDecodedAgain(ExifReads reads, JpegScans counted) {
  if (counted.decodes > 1) {
    reads.tally.entries += reads.entries;
    _checkExifTally(reads.tally);
  }
}

/// What decoding a JPEG frame does once with all of its blocks (laying
/// them out, the inverse transform, writing the pixels) counts as this
/// many scans of it against the budget of a JPEG-compressed TIFF's tiles,
/// and of a JPEG decoded again. Measured with `package:image` 4.13.1:
/// about 0.8 us a block, against about 0.34 us a block for the costliest
/// scans (16 scans of a 40 MP JPEG at the limit in about 3.4 s).
const int framePassScans = 3;

/// For a TIFF whose pages are JPEG-compressed (`Compression` 7, or 6 for
/// old-style JPEG), the scans of every tile or strip, each a JPEG stream
/// that `package:image` decodes on its own (allowing it up to 100 scans),
/// held to one budget for the whole file: the same `16 x maxPixels`
/// scanned pixels as a JPEG file ([_checkJpegScans]). Each stream counts
/// as [jpegScanBound] counts a JPEG file, on its own frame: at least the
/// tile's size, and the frame headers of at most the tile's pixels, the
/// limit its decoder holds a frame to; its EXIF and Huffman tables are
/// checked as a JPEG file's. Each stream's frame counts
/// [framePassScans] scans more: decoding lays out, transforms and
/// writes all of its blocks once, whatever its scans (twice for a stream
/// decoded again, `JpegScans.decodes`). A JPEG file has one
/// frame, held to `maxPixels`; the frames of tiles add up, and a tile's
/// frame may have more blocks than the tile (8 times for a grey 1 x 65 535
/// in a tile of 256 x 256).
///
/// A tile is refused, before any is decoded, when its bytes lie outside
/// [bytes] (the decoder would read them from the buffer behind a view),
/// and when the tiles' bytes come to more than [bytes] holds (they share
/// them): the walk then reads no more than the file. Each stream is walked
/// once, in the order the decoder reads them.
void _checkTiffJpegScans(
  Uint8List bytes,
  List<img.TiffImage> pages,
  int maxPixels,
  int maxEntries,
) {
  final budget = maxPixels * 16.0;
  final tally = ExifTally(maxEntries: maxEntries);
  var scanned = 0.0;
  var walked = 0;
  for (final page in pages) {
    if (page.compression != img.TiffCompression.jpeg &&
        page.compression != img.TiffCompression.oldJpeg) {
      continue;
    }
    final offsets = page.tileOffsets ?? const <int>[];
    final counts = page.tileByteCounts ?? const <int>[];
    if (page.tileWidth < 1 || page.tileHeight < 1) {
      continue;
    }
    final tiles =
        ((page.width + page.tileWidth - 1) ~/ page.tileWidth) *
        ((page.height + page.tileHeight - 1) ~/ page.tileHeight);
    final streams = math.min(tiles, math.min(offsets.length, counts.length));
    for (var i = 0; i < streams; i++) {
      final start = offsets[i];
      final count = counts[i];
      if (count < 1) {
        continue;
      }
      if (start < 0 || start + count > bytes.length) {
        throw ImageConversionException(
          'A JPEG tile of the TIFF lies outside the file (bytes $start to '
          '${start + count} of ${bytes.length}); it was not converted.',
        );
      }
      walked += count;
      if (walked > bytes.length) {
        throw const ImageTooLargeException(
          'The JPEG tiles of the TIFF share their bytes; it was not '
          'converted.',
        );
      }
      final stream = Uint8List.sublistView(bytes, start, start + count);
      final reads = ExifReads(stream, tally);
      final counted = jpegScanBound(
        stream,
        page.tileWidth,
        page.tileHeight,
        page.tileWidth * page.tileHeight,
        onExif: _exifCheck(reads),
      );
      _checkDecodedAgain(reads, counted);
      if (counted.table >= 0) {
        throw ImageConversionException(
          'A Huffman table of a JPEG tile of the TIFF runs past its segment '
          '(at byte ${start + counted.table}); it was not converted.',
        );
      }
      scanned +=
          counted.cost + counted.decodes * framePassScans * counted.frame;
      if (scanned > budget) {
        throw ImageTooLargeException(
          'The JPEG tiles of the TIFF hold more scans than its size allows '
          '(up to ${counted.scans} scans of ${counted.width} x '
          '${counted.height} pixels in one); it was not converted.',
        );
      }
    }
  }
}
