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

/// What [jpegScanBound] counts in a JPEG: its [scans], what decoding them
/// goes over ([cost], in pixels of whole 8 x 8 blocks), the frame it
/// counted them on ([width] x [height], for messages, and [frame], the
/// pixels of the blocks of all its components; at least those of the size
/// given), how many times the decoder decodes the stream ([decodes]: 2
/// when it starts over), where the first Huffman table that runs past its
/// segment starts ([table], -1 for none), and the size the first frame
/// header the decoder reads declares ([header], null when it reads none),
/// whether the decoder refuses it or not.
typedef JpegScans = ({
  int scans,
  double cost,
  int width,
  int height,
  double frame,
  int decodes,
  int table,
  ({int width, int height})? header,
});

/// The scans the conversion counts in [bytes] before decoding them, and
/// what decoding them goes over, as `package:image` 4.13.1 reads a JPEG
/// (`JpegData._read`) and lays out the blocks of its frame
/// (`JpegFrame.prepare`): each component padded to whole MCUs of 8 x the
/// largest sampling factors, its blocks those of its own sampling.
///
/// The walk follows the decoder's reading exactly, and ends where it ends
/// or throws: from the start of image, each marker as [jpegMarker] finds
/// it; RSTn and TEM have no length; any other marker is followed by a
/// 16-bit length that counts itself, and its block runs to the end of
/// the bytes at most; the next marker is searched after the block, so the
/// entropy-coded data of a scan is passed over byte by byte. After a
/// marker the decoder does not know (DNL, DAC, a second SOI, JPGn and the
/// reserved ones), it steps back three bytes when the block's third and
/// second last bytes are `FF` and `C0` to `FE`, as the decoder does, and
/// ends otherwise. It ends at the end of image (`FF D9`), so what follows
/// it (the video of a motion photo, a second image) is not read, and where
/// the decoder throws: no start of image, a length cut off or below 2, a
/// frame type it does not decode (SOF3, SOF5 to SOF15), a second frame
/// header, a frame header it refuses (see [maxPixels] below), a scan
/// before the frame, a scan header with other than 1 to 4 entries, one
/// naming a component the frame does not have, or one cut off. It goes on
/// past the decoder's 100th scan (counting more can only refuse).
///
/// Each scan goes over the blocks of the components its header names,
/// each as many times as it is named, and at least the blocks of [width] x
/// [height] (a TIFF tile's size: the least the decoder may go over; null
/// for those of the frame, as for a JPEG file). With a restart interval in
/// force (`FF DD`, the last before the scan), the decoder goes over whole
/// intervals of MCUs (of blocks, in a scan of one component) whatever the
/// size of the frame, so a scan counts its MCUs rounded up to the
/// interval. A frame header's
/// components are read as the decoder's map keeps them: the last entry of
/// an id counts; one of more than four ids, or a sampling factor outside 1
/// to 4, more than [maxPixels] pixels (the limit its decoder holds a frame
/// to) or a side of 0 is refused by the decoder. An AC scan of a
/// progressive frame whose spectral selection goes more than 63 steps a
/// block (to 79, the end of the decoder's zigzag table) counts that many
/// 63rds of it.
///
/// `package:image` reads the values of a Huffman table (`FF C4`) to the
/// end of the file, not of its segment, so a segment of 21 bytes may make
/// it build a table of 4 080 codes from the bytes that follow: [table] is
/// where the first table whose 17 bytes and values run past its segment
/// (its block, cut at the end of the bytes) starts, and the walk ends
/// there. No real file has one. [onExif] is called with where the TIFF
/// header starts and where the block ends (which may be before it: the
/// decoder reads `Exif\0\0` and the header past a short block) for each
/// APP1 segment the decoder parses as EXIF.
///
/// A baseline JPEG whose first scan names every component is decoded a
/// band at a time; a second scan, or EXIF or Adobe data (APP1, APP14)
/// after it, makes the decoder decode the whole stream again: its first
/// scan counts once more, and [decodes] is 2.
///
/// The walk is linear in the bytes: markers come in order, the blocks it
/// reads (tables, EXIF) do not overlap, and a step back goes back three
/// bytes into the block of an unknown marker only.
JpegScans jpegScanBound(
  Uint8List bytes,
  int? width,
  int? height,
  int maxPixels, {
  void Function(int start, int end)? onExif,
}) {
  final n = bytes.length;
  var least = _Frame.grey(width ?? 1, height ?? 1);
  ({int width, int height})? header;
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
  final start = jpegMarker(bytes, 0);
  var at = start != null && start.marker == 0xD8 ? start.after : n;
  walk:
  while (true) {
    final found = jpegMarker(bytes, at);
    if (found == null) {
      break; // the end of the bytes
    }
    final (:marker, at: markerAt, :after) = found;
    if (marker == 0xD9) {
      break; // the end of the image
    }
    if ((marker >= 0xD0 && marker <= 0xD7) || marker == 0x01) {
      at = after; // RSTn, TEM
      continue;
    }
    if (after + 2 > n) {
      break; // the length is cut off
    }
    final length = (bytes[after] << 8) | bytes[after + 1];
    if (length < 2) {
      break;
    }
    final end = math.min(after + length, n);
    final ff = markerAt - 1;
    at = end;
    switch (marker) {
      case 0xE1 || 0xEE: // APP1, APP14
        again = again || banded;
        if (marker == 0xE1 && onExif != null && _exif(bytes, after + 2)) {
          onExif(after + 8, end);
        }
      case >= 0xE0 && <= 0xEF || 0xFE || 0xDB: // APPn, COM, DQT
        break;
      case 0xC4: // DHT
        table = _tableRunningPast(bytes, after + 2, end);
        if (table >= 0) {
          break walk;
        }
      case 0xDD: // DRI
        if (after + 4 > n) {
          break walk;
        }
        interval = (bytes[after + 2] << 8) | bytes[after + 3];
      case 0xC0 || 0xC1 || 0xC2: // the frame types decoded
        if (frame != null) {
          break walk;
        }
        if (ff + 8 < n) {
          header ??= (
            width: (bytes[ff + 7] << 8) | bytes[ff + 8],
            height: (bytes[ff + 5] << 8) | bytes[ff + 6],
          );
        }
        frame = _Frame.read(bytes, ff, maxPixels);
        if (frame == null) {
          break walk;
        }
        if (width == null || height == null) {
          least = _Frame.grey(frame.width, frame.height);
        }
        baseline = marker != 0xC2;
        progressive = marker == 0xC2;
      case >= 0xC3 && <= 0xCF && != 0xC4 && != 0xCC: // refused frame types
        break walk;
      case 0xDA:
        final f = frame;
        final ids = _scanIds(bytes, ff);
        if (f == null || ids == null || !f.has(ids)) {
          break walk;
        }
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
      default: // a marker the decoder does not know
        if (end >= 3 &&
            bytes[end - 3] == 0xFF &&
            bytes[end - 2] >= 0xC0 &&
            bytes[end - 2] <= 0xFE) {
          at = end - 3;
        } else {
          break walk;
        }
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
    header: header,
  );
}

/// Whether the bytes at [at] are `Exif\0\0`, as `JpegData._readExifData`
/// reads them (past the block when it is shorter).
bool _exif(Uint8List bytes, int at) =>
    at + 6 <= bytes.length &&
    bytes[at] == 0x45 &&
    bytes[at + 1] == 0x78 &&
    bytes[at + 2] == 0x69 &&
    bytes[at + 3] == 0x66 &&
    bytes[at + 4] == 0 &&
    bytes[at + 5] == 0;

/// Where the first table of a Huffman table block from [at] to [end] whose
/// 17 bytes (class and id, the 16 counts of codes by length) and values
/// run past the block starts, as `JpegData._readDHT` reads them; -1 when
/// all of them fit.
int _tableRunningPast(Uint8List bytes, int at, int end) {
  while (at < end) {
    if (at + 17 > end) {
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
/// (its `FF`, its header read) is: its steps a block (from its spectral
/// start to its end, at most 79, the end of the decoder's zigzag table) in
/// 63rds, at least 1. 1 for a DC scan (spectral start 0).
double _steps(Uint8List bytes, int ff) {
  final at = ff + 5 + 2 * bytes[ff + 4];
  if (bytes[at] == 0) {
    return 1;
  }
  final steps = math.min(bytes[at + 1], 79) - bytes[at] + 1;
  return math.max(1, steps / 63);
}

/// The component ids the scan header at [ff] (its `FF`) names, each entry
/// as listed; null for one the decoder refuses: other than 1 to 4 entries,
/// or cut off before its last byte (successive approximation).
List<int>? _scanIds(Uint8List bytes, int ff) {
  final n = bytes.length;
  final count = ff + 4 < n ? bytes[ff + 4] : 0;
  if (count < 1 || count > 4 || ff + 7 + 2 * count >= n) {
    return null;
  }
  return [for (var k = 0; k < count; k++) bytes[ff + 5 + 2 * k]];
}

/// [units] rounded up to whole intervals of [interval] (none for 0).
int _intervals(int units, int interval) =>
    interval > 0 ? (units + interval - 1) ~/ interval * interval : units;

/// A frame of [width] x [height] with its components' sampling by id, as
/// the decoder's map keeps them, and the id listed first.
final class _Frame {
  _Frame._(int width, int height, this._sampling, this._firstId)
    : width = math.max(1, width),
      height = math.max(1, height) {
    for (final (h, v) in _sampling.values) {
      _maxH = math.max(_maxH, h);
      _maxV = math.max(_maxV, v);
      _sumHV += h * v;
    }
    _mcusX = _mcus(this.width, _maxH);
    _mcusY = _mcus(this.height, _maxV);
    all = _mcusX * _mcusY * _sumHV * 64.0;
  }

  /// One component sampled 1 x 1.
  _Frame.grey(int width, int height)
    : this._(width, height, const {-1: (1, 1)}, -1);

  /// The frame header at [ff] (its `FF`), null for one the decoder refuses
  /// (`JpegData._readFrame`, `_validateFrame`): a side of 0, more than
  /// [maxPixels] pixels, no component or more than four, a sampling factor
  /// outside 1 to 4 (the last entry of an id counts, as in the decoder's
  /// map), or cut off.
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
    final sampling = <int, (int, int)>{};
    for (var k = 0; k < count; k++) {
      final x = bytes[ff + 11 + 3 * k];
      sampling[bytes[ff + 10 + 3 * k]] = (x >> 4, x & 0x0F);
    }
    if (sampling.length > 4) {
      return null;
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
  final Map<int, (int, int)> _sampling;
  final int _firstId;
  var _maxH = 1;
  var _maxV = 1;
  var _sumHV = 0;
  late final int _mcusX;
  late final int _mcusY;

  /// The pixels of the blocks of every component.
  late final double all;

  static int _mcus(int side, int sampling) =>
      (side + 8 * sampling - 1) ~/ (8 * sampling);

  /// Whether the frame has every component [ids] names.
  bool has(List<int> ids) => ids.every(_sampling.containsKey);

  /// The pixels of the blocks a scan naming [ids] (components it has) goes
  /// over with a restart interval of [interval]: a scan of one component
  /// its blocks, rounded up to the interval, one of more their MCUs,
  /// rounded up, times the blocks of each id in an MCU, an id named twice
  /// counted twice.
  double scan(List<int> ids, int interval) {
    if (ids.length == 1) {
      final (h, v) = _sampling[ids.single]!;
      return _intervals(_mcusX * h * _mcusY * v, interval) * 64.0;
    }
    var blocks = 0;
    for (final id in ids) {
      final (h, v) = _sampling[id]!;
      blocks += h * v;
    }
    return _intervals(_mcusX * _mcusY, interval) * blocks * 64.0;
  }

  /// Whether a first scan naming [ids] in a baseline frame is decoded a
  /// band at a time: it names as many components as the frame has, and
  /// more than one, or the first listed is sampled 1 x 1.
  bool banded(List<int> ids) =>
      ids.length == _sampling.length &&
      (ids.length > 1 || _sampling[_firstId] == (1, 1));
}
