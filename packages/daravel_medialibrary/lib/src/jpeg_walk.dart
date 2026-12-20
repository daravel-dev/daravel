/// The walk the conversion follows through a JPEG before decoding it, for
/// its checks. Not exported: the conversion's own, tested by its own tests.
library;

import 'dart:math' as math;
import 'dart:typed_data';

/// The next marker from [at]: every byte up to an `FF` is passed over,
/// then the `FF` fill bytes after it, and `FF 00` is no marker (the search
/// goes on), as ITU-T T.81 defines markers (B.1.1.2, B.1.1.3). [at] of the
/// result is the marker byte, [after] the byte after it. Null when the
/// bytes end first or right after the marker.
({int marker, int at, int after})? jpegMarker(Uint8List bytes, int at) {
  final n = bytes.length;
  var i = at;
  if (i >= n) {
    return null;
  }
  int c;
  do {
    do {
      c = bytes[i++];
    } while (c != 0xFF && i < n);
    if (i >= n) {
      return null;
    }
    do {
      c = bytes[i++];
    } while (c == 0xFF && i < n);
  } while (c == 0 && i < n);
  if (i >= n) {
    return null;
  }
  return (marker: c, at: i - 1, after: i);
}

/// The segments of a JPEG after its start of image ([from]): each marker
/// found by [jpegMarker]; RSTn and TEM have no length; EOI ends the walk;
/// any other marker is followed by a 16-bit length that counts itself, and
/// the next marker is searched after the block it covers. [next] is where
/// the following search starts; [length] is -1 without a length. The walk
/// ends after a length below 2 or when the bytes end. Entropy-coded data
/// after a scan is passed over by the next search, byte by byte.
///
/// An SOI after the first is read with a length, and the scan count treats
/// it as a marker it does not follow (counting every scan of the file).
Iterable<({int marker, int at, int next, int length})> jpegSegments(
  Uint8List bytes,
  int from,
) sync* {
  final n = bytes.length;
  var at = from;
  while (true) {
    final found = jpegMarker(bytes, at);
    if (found == null) {
      return;
    }
    final (:marker, at: markerAt, :after) = found;
    final standalone =
        (marker >= 0xD0 && marker <= 0xD7) || marker == 0x01 || marker == 0xD9;
    if (standalone) {
      yield (marker: marker, at: markerAt, next: after, length: -1);
      if (marker == 0xD9) {
        return;
      }
      at = after;
      continue;
    }
    if (after + 2 > n) {
      return; // the length is cut off
    }
    final length = (bytes[after] << 8) | bytes[after + 1];
    yield (marker: marker, at: markerAt, next: after + length, length: length);
    if (length < 2) {
      return;
    }
    at = after + length;
  }
}

/// A start of frame marker: `FF Cn`, n from 0 to 15 but 4 (DHT), 8 (JPG)
/// and 12 (DAC).
bool isJpegFrame(int marker) =>
    marker >= 0xC0 &&
    marker <= 0xCF &&
    marker != 0xC4 &&
    marker != 0xC8 &&
    marker != 0xCC;

/// What [jpegScanBound] counts in a JPEG: its [scans], what decoding them
/// goes over ([cost], in pixels of whole 8 x 8 blocks), the largest frame
/// it counted them on ([width] x [height], for messages, and [frame], the
/// pixels of the blocks of all its components), how many times the
/// decoder decodes the stream ([decodes]: 2 when it starts over), and
/// where the first Huffman table that runs past its segment starts
/// ([table], -1 for none).
typedef JpegScans = ({
  int scans,
  double cost,
  int width,
  int height,
  double frame,
  int decodes,
  int table,
});

/// The scans the conversion counts in [bytes] before decoding them, and
/// what decoding them goes over, as `package:image` 4.13.1 reads a JPEG
/// (`JpegData`) and lays out the blocks of its frame (`JpegFrame.prepare`):
/// each component padded to whole MCUs of 8 x the largest sampling
/// factors, its blocks those of its own sampling.
///
/// The segments are walked as the decoder reads them, from the start of
/// image to the end of image (`FF D9`), where the walk ends: what follows
/// it (the video of a motion photo, a second image) is not read. Each scan
/// goes over the blocks of the components its header names, each as many
/// times as it is named, and at least the blocks of [width] x [height]
/// (read from the header, or a TIFF tile's size: the least the decoder may
/// go over). With a restart interval in force (`FF DD`, the last before
/// the scan), the decoder goes over whole intervals of MCUs (of blocks, in
/// a scan of one component) whatever the size of the frame, so a scan
/// counts its MCUs rounded up to the interval. A frame header lists its
/// components as the decoder's map keeps them: the last entry of an id
/// counts. One listing more than four entries (an id listed more than
/// once) counts as four components of the most blocks any sampling would
/// lay out, rather than read up to 255 of them. A scan whose header names
/// a component the frame does not have, or cannot be read, counts all of
/// the frame's components, or as many times its largest one as it names
/// (four when unreadable), whichever is more. An AC scan of a progressive
/// frame whose spectral selection goes more than 63 steps a block (to 79,
/// the end of the decoder's zigzag table) counts that many 63rds of it.
///
/// `package:image` reads the values of a Huffman table (`FF C4`) to the
/// end of the file, not of its segment, so a segment of 21 bytes may make
/// it build a table of 4 080 codes from the bytes that follow: [table] is
/// where the first table whose 17 bytes and values run past its segment
/// starts. No real file has one.
///
/// A baseline JPEG whose first scan names every component is decoded a
/// band at a time; a second scan, or EXIF or Adobe data (APP1, APP14)
/// after it, makes the decoder decode the whole stream again: its first
/// scan counts once more, and [decodes] is 2.
///
/// Anything the walk does not follow (no start of image, a length below 2,
/// a marker other than those of a baseline, extended or progressive JPEG,
/// a second frame header, a frame header the decoder refuses, a scan
/// before the frame) makes every `FF DA` of the whole file count, from its
/// first byte to its last, on every frame header candidate (`FF Cn`,
/// [isJpegFrame]) of at least 1 x 1 and at most [maxPixels] pixels (the
/// limit its decoder holds a frame to; one past it is refused when it is
/// read, and is no frame of this stream), and every `FF C4` read for its
/// tables. Each scan counts its MCUs (blocks, for one component) plus the
/// largest restart interval any `FF DD` defines, at least what rounding
/// them up to any interval up to it gives: on the one candidate as above,
/// or with more than one on the largest of them, each scan all of its
/// components or as many times its largest component as it names.
/// Counting more can only refuse.
///
/// The walk keeps running values only, whatever the number of markers.
JpegScans jpegScanBound(Uint8List bytes, int width, int height, int maxPixels) {
  final least = _Frame.grey(width, height);
  return _walk(bytes, least, maxPixels) ?? _countAll(bytes, least, maxPixels);
}

/// The scans of [bytes] walked as the decoder reads them; null for
/// anything the walk does not follow.
JpegScans? _walk(Uint8List bytes, _Frame least, int maxPixels) {
  final n = bytes.length;
  final start = jpegMarker(bytes, 0);
  if (start == null || start.marker != 0xD8) {
    return null;
  }
  _Frame? frame;
  var baseline = false;
  var progressive = false;
  var interval = 0;
  var scans = 0;
  var cost = 0.0;
  // The first scan's cost, whether it is decoded a band at a time, and
  // whether the decoder then starts over.
  var first = 0.0;
  var banded = false;
  var again = false;
  var table = -1;
  walk:
  for (final (:marker, :at, next: _, :length) in jpegSegments(
    bytes,
    start.after,
  )) {
    if (length != -1 && length < 2) {
      return null;
    }
    final ff = at - 1;
    switch (marker) {
      case 0xD9:
        break walk; // the end of the image
      case 0xE1 || 0xEE: // APP1, APP14
        again = again || banded;
      case >= 0xD0 && <= 0xD7 || 0x01: // RSTn, TEM
      case >= 0xE0 && <= 0xEF || 0xFE: // APPn, COM
      case 0xDB: // DQT
        break;
      case 0xC4: // DHT
        if (table < 0) {
          table = _tableRunningPast(bytes, ff);
        }
      case 0xDD: // DRI
        interval = ff + 5 < n ? (bytes[ff + 4] << 8) | bytes[ff + 5] : 0;
      case 0xC0 || 0xC1 || 0xC2: // the frame types converted
        if (frame != null) {
          return null;
        }
        frame = _Frame.read(bytes, ff, maxPixels);
        if (frame == null) {
          return null;
        }
        baseline = marker != 0xC2;
        progressive = marker == 0xC2;
      case 0xDA:
        final f = frame;
        if (f == null) {
          return null;
        }
        final ids = _scanIds(bytes, ff);
        final scan =
            math.max(least.all, f.scan(ids, interval)) *
            (progressive ? _steps(bytes, ff) : 1);
        scans++;
        cost += scan;
        if (scans == 1) {
          first = scan;
          banded = baseline && f.banded(ids);
        } else {
          again = again || banded;
        }
      default:
        return null;
    }
  }
  final shown = frame != null && frame.all > least.all ? frame : least;
  return (
    scans: scans,
    cost: again ? cost + first : cost,
    width: shown.width,
    height: shown.height,
    frame: shown.all,
    decodes: again ? 2 : 1,
    table: table,
  );
}

/// Every `FF DA` of [bytes] counted, on every frame header candidate, with
/// the largest restart interval defined anywhere in them, and every
/// `FF C4` read for its tables.
JpegScans _countAll(Uint8List bytes, _Frame least, int maxPixels) {
  final n = bytes.length;
  var interval = 0;
  var table = -1;
  for (var i = 0; i + 1 < n; i++) {
    if (bytes[i] != 0xFF) {
      continue;
    }
    final marker = bytes[i + 1];
    if (marker == 0xDD && i + 5 < n) {
      interval = math.max(interval, (bytes[i + 4] << 8) | bytes[i + 5]);
    } else if (marker == 0xC4 && table < 0) {
      table = _tableRunningPast(bytes, i);
    }
  }
  // The frame candidates: how many, the first, the most all of the
  // components of one and its largest component go over in a scan, the
  // largest (for messages), and whether one is baseline.
  var frames = 0;
  _Frame? only;
  var all = 0.0;
  var entry = 0.0;
  var shown = least;
  var baseline = false;
  for (var i = 0; i + 1 < n; i++) {
    if (bytes[i] != 0xFF || !isJpegFrame(bytes[i + 1])) {
      continue;
    }
    // A fence: only raises the count (in entropy-coded data `FF` is
    // followed by `00`).
    final frame = _Frame.read(bytes, i, maxPixels);
    if (frame == null) {
      continue;
    }
    frames++;
    only ??= frame;
    all = math.max(all, frame.allIn(interval, upTo: true));
    entry = math.max(entry, frame.entryIn(interval, upTo: true));
    if (frame.all > shown.all) {
      shown = frame;
    }
    baseline = baseline || bytes[i + 1] == 0xC0 || bytes[i + 1] == 0xC1;
  }
  var scans = 0;
  var cost = 0.0;
  var most = 0.0;
  for (var i = 0; i + 1 < n; i++) {
    if (bytes[i] != 0xFF || bytes[i + 1] != 0xDA) {
      continue;
    }
    final ids = _scanIds(bytes, i);
    final scan =
        math.max(
          least.all,
          frames == 1
              ? only!.scan(ids, interval, upTo: true)
              : math.max(all, (ids?.length ?? 4) * entry),
        ) *
        _steps(bytes, i);
    scans++;
    cost += scan;
    most = math.max(most, scan);
  }
  // A baseline frame may be decoded again, its costliest scan once more.
  final again = baseline && scans > 0;
  return (
    scans: scans,
    cost: again ? cost + most : cost,
    width: shown.width,
    height: shown.height,
    frame: shown.all,
    decodes: again ? 2 : 1,
    table: table,
  );
}

/// Where the first table of the Huffman table segment at [ff] (its `FF`)
/// whose 17 bytes (class and id, the 16 counts of codes by length) and
/// values run past the segment starts, as `JpegData._readDHT` reads them;
/// -1 when all of them fit, or the length is cut off (the walk ends there).
int _tableRunningPast(Uint8List bytes, int ff) {
  final n = bytes.length;
  if (ff + 3 >= n) {
    return -1;
  }
  final end = ff + 2 + ((bytes[ff + 2] << 8) | bytes[ff + 3]);
  var at = ff + 4;
  while (at < end) {
    if (at + 17 > end || at + 17 > n) {
      return at;
    }
    var values = 0;
    for (var k = 1; k <= 16; k++) {
      values += bytes[at + k];
    }
    if (at + 17 + values > end) {
      return at;
    }
    at += 17 + values;
  }
  return -1;
}

/// How many times the costliest scan of the decoder an AC scan at [ff]
/// (its `FF`) is: its steps a block (from its spectral start to its end, at
/// most 79, the end of the decoder's zigzag table) in 63rds, at least 1.
/// 1 for a DC scan (spectral start 0) or a header cut off.
double _steps(Uint8List bytes, int ff) {
  final n = bytes.length;
  final count = ff + 4 < n ? bytes[ff + 4] : 0;
  final at = ff + 5 + 2 * count;
  if (at + 1 >= n || bytes[at] == 0) {
    return 1;
  }
  final steps = math.min(bytes[at + 1], 79) - bytes[at] + 1;
  return math.max(1, steps / 63);
}

/// The component ids the scan header at [ff] (its `FF`) names, each entry
/// as listed; null for one the decoder cannot read (other than 1 to 4
/// entries, or cut off).
List<int>? _scanIds(Uint8List bytes, int ff) {
  final n = bytes.length;
  final count = ff + 4 < n ? bytes[ff + 4] : 0;
  if (count < 1 || count > 4 || ff + 4 + 2 * count >= n) {
    return null;
  }
  return [for (var k = 0; k < count; k++) bytes[ff + 5 + 2 * k]];
}

/// [units] rounded up to whole intervals of [interval] (none for 0); or,
/// [upTo], [units] plus [interval]: at least what rounding them up to any
/// interval up to [interval] gives.
int _intervals(int units, int interval, {bool upTo = false}) => upTo
    ? units + interval
    : interval > 0
    ? (units + interval - 1) ~/ interval * interval
    : units;

/// A frame of [width] x [height] with its components' sampling by id, as
/// the decoder's map keeps them, and the id listed first; or, for a header
/// listing more than four entries (null), four components of the most
/// blocks any sampling would lay out.
final class _Frame {
  _Frame._(int width, int height, this._sampling, this._firstId)
    : width = math.max(1, width),
      height = math.max(1, height) {
    for (final (h, v) in _sampling?.values ?? const <(int, int)>[]) {
      _maxH = math.max(_maxH, h);
      _maxV = math.max(_maxV, v);
      _sumHV += h * v;
      _maxHV = math.max(_maxHV, h * v);
    }
    _mcusX = _mcus(this.width, _maxH);
    _mcusY = _mcus(this.height, _maxV);
    if (_sampling == null) {
      for (var h = 1; h <= 4; h++) {
        for (var v = 1; v <= 4; v++) {
          final blocks = _mcus(this.width, h) * h * _mcus(this.height, v) * v;
          _most = math.max(_most, blocks);
        }
      }
    }
    all = allIn(0);
  }

  /// One component sampled 1 x 1.
  _Frame.grey(int width, int height)
    : this._(width, height, const {-1: (1, 1)}, -1);

  /// The frame header at [ff] (its `FF`), null for one the decoder refuses
  /// (`JpegData._validateFrame`): a side of 0, more than [maxPixels]
  /// pixels, no component, or cut off; with at most four entries, also a
  /// sampling factor outside 1 to 4 (the last entry of an id counts, as in
  /// the decoder's map).
  static _Frame? read(Uint8List bytes, int ff, int maxPixels) {
    final n = bytes.length;
    if (ff + 9 >= n) {
      return null;
    }
    final h = (bytes[ff + 5] << 8) | bytes[ff + 6];
    final w = (bytes[ff + 7] << 8) | bytes[ff + 8];
    // Both at most 65 535: the products fit.
    if (w < 1 || h < 1 || w > maxPixels ~/ h) {
      return null;
    }
    final count = bytes[ff + 9];
    if (count < 1 || ff + 9 + 3 * count >= n) {
      return null;
    }
    if (count > 4) {
      // Read in full, it would cost up to 255 entries a candidate.
      return _Frame._(w, h, null, -1);
    }
    final sampling = <int, (int, int)>{};
    for (var k = 0; k < count; k++) {
      final x = bytes[ff + 11 + 3 * k];
      sampling[bytes[ff + 10 + 3 * k]] = (x >> 4, x & 0x0F);
    }
    for (final (h, v) in sampling.values) {
      if (h < 1 || h > 4 || v < 1 || v > 4) {
        return null;
      }
    }
    return _Frame._(w, h, sampling, bytes[ff + 10]);
  }

  final int width;
  final int height;
  final Map<int, (int, int)>? _sampling;
  final int _firstId;
  var _maxH = 1;
  var _maxV = 1;
  var _sumHV = 0;
  var _maxHV = 1;
  // For a frame of unknown sampling, the most blocks any sampling lays out
  // for one component.
  var _most = 0;
  late final int _mcusX;
  late final int _mcusY;

  /// The pixels of the blocks of every component.
  late final double all;

  static int _mcus(int side, int sampling) =>
      (side + 8 * sampling - 1) ~/ (8 * sampling);

  /// The pixels of the blocks of every component in a scan with a restart
  /// interval of [interval] (any up to it, [upTo]).
  double allIn(int interval, {bool upTo = false}) => _sampling == null
      ? 4 * entryIn(interval)
      : _intervals(_mcusX * _mcusY, interval, upTo: upTo) * _sumHV * 64.0;

  /// The pixels of the blocks of the largest component in a scan of it
  /// among others, with a restart interval of [interval] (any up to it,
  /// [upTo]): for a frame of unknown sampling, the most of any, plus 16
  /// blocks an interval (an interval adds less than one to its MCUs, of at
  /// most 16 blocks each).
  double entryIn(int interval, {bool upTo = false}) => _sampling == null
      ? (_most + 16 * interval) * 64.0
      : _intervals(_mcusX * _mcusY, interval, upTo: upTo) * _maxHV * 64.0;

  /// The pixels of the blocks a scan naming [ids] goes over with a restart
  /// interval of [interval] (any up to it, [upTo]): a scan of one component
  /// its blocks, rounded up to the interval, one of more their MCUs,
  /// rounded up, times the blocks of each id in an MCU, an id named twice
  /// counted twice. For null, an id the frame does not have, or a frame of
  /// unknown sampling, all of the components, or the largest as many times
  /// as named (4 for null), whichever is more.
  double scan(List<int>? ids, int interval, {bool upTo = false}) {
    final sampling = _sampling;
    if (sampling == null ||
        ids == null ||
        ids.any((id) => !sampling.containsKey(id))) {
      return math.max(
        allIn(interval, upTo: upTo),
        (ids?.length ?? 4) * entryIn(interval, upTo: upTo),
      );
    }
    if (ids.length == 1) {
      final (h, v) = sampling[ids.single]!;
      return _intervals(_mcusX * h * _mcusY * v, interval, upTo: upTo) * 64.0;
    }
    var blocks = 0;
    for (final id in ids) {
      final (h, v) = sampling[id]!;
      blocks += h * v;
    }
    return _intervals(_mcusX * _mcusY, interval, upTo: upTo) * blocks * 64.0;
  }

  /// Whether a first scan naming [ids] in a baseline frame is decoded a
  /// band at a time: it names as many components as the frame has, and
  /// more than one, or the first listed is sampled 1 x 1. Always, for a
  /// frame of unknown sampling.
  bool banded(List<int>? ids) {
    final sampling = _sampling;
    return sampling == null ||
        ids != null &&
            ids.every(sampling.containsKey) &&
            ids.length == sampling.length &&
            (ids.length > 1 || sampling[_firstId] == (1, 1));
  }
}
