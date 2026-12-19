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
/// goes over ([cost], in pixels of whole 8 x 8 blocks), and the largest
/// frame it counted them on ([width] x [height], for messages, and [frame],
/// the pixels of the blocks of all its components).
typedef JpegScans = ({
  int scans,
  double cost,
  int width,
  int height,
  double frame,
});

/// The scans the conversion counts in [bytes] before decoding them, and
/// what decoding them goes over, as `package:image` lays out the blocks of
/// a frame (`JpegFrame.prepare`): each component padded to whole MCUs of
/// 8 x the largest sampling factors, its blocks those of its own sampling.
///
/// The frame is [width] x [height] (read from the header, or a TIFF tile's
/// size: the least the decoder may go over), and every frame header the
/// walk reads or the counting passes whose size is at least 1 x 1 and at
/// most [maxPixels] pixels, the limit its decoder holds a frame to: one
/// past it is refused when it is read, and is no frame of this stream.
///
/// A scan goes over the blocks of the components its header names, at
/// least the blocks of [width] x [height]. With more than one frame header
/// counted (a second frame, or bytes that look like one), or a scan whose
/// header names a component the frame does not have, every scan counts
/// all the components of the largest frame.
JpegScans jpegScanBound(Uint8List bytes, int width, int height, int maxPixels) {
  final n = bytes.length;
  final least = _Frame(width, height, null);
  final frames = <_Frame>[];
  // The components a scan names (null for one whose header cannot be read).
  final scans = <List<int>?>[];

  void frameAt(int ff) {
    if (ff + 8 >= n) {
      return;
    }
    final h = (bytes[ff + 5] << 8) | bytes[ff + 6];
    final w = (bytes[ff + 7] << 8) | bytes[ff + 8];
    // Both at most 65 535: the products fit.
    if (w < 1 || h < 1 || w > maxPixels ~/ h) {
      return;
    }
    List<(int, int, int)>? components;
    final count = ff + 9 < n ? bytes[ff + 9] : 0;
    if (count >= 1 && count <= 4 && ff + 9 + 3 * count < n) {
      components = [
        for (var k = 0; k < count; k++)
          (
            bytes[ff + 10 + 3 * k],
            bytes[ff + 11 + 3 * k] >> 4,
            bytes[ff + 11 + 3 * k] & 0x0F,
          ),
      ];
      if (components.any((c) => c.$2 < 1 || c.$2 > 4 || c.$3 < 1 || c.$3 > 4)) {
        components = null;
      }
    }
    frames.add(_Frame(w, h, components));
  }

  void scanAt(int ff) {
    final count = ff + 4 < n ? bytes[ff + 4] : 0;
    scans.add(
      count >= 1 && count <= 4 && ff + 4 + 2 * count < n
          ? [for (var k = 0; k < count; k++) bytes[ff + 5 + 2 * k]]
          : null,
    );
  }

  // Where every `FF DA` starts to count: after the first scan's header, or
  // from the first byte for any marker the walk does not follow.
  var countFrom = -1;
  final start = jpegMarker(bytes, 0);
  if (start == null || start.marker != 0xD8) {
    countFrom = 0;
  } else {
    walk:
    for (final (:marker, :at, :next, :length) in jpegSegments(
      bytes,
      start.after,
    )) {
      if (length != -1 && length < 2) {
        countFrom = 0;
        break walk;
      }
      switch (marker) {
        case 0xD9:
          break walk; // the end of the image, before any scan
        case >= 0xD0 && <= 0xD7 || 0x01: // RSTn, TEM
        case >= 0xE0 && <= 0xEF || 0xFE: // APPn, COM
        case 0xDB || 0xC4 || 0xDD: // DQT, DHT, DRI
          break;
        case 0xC0 || 0xC1 || 0xC2: // the frame types converted
          frameAt(at - 1);
        case 0xDA:
          scanAt(at - 1);
          countFrom = next;
          break walk;
        default:
          countFrom = 0;
          break walk;
      }
    }
  }
  if (countFrom == 0) {
    scans.clear();
  }
  if (countFrom >= 0) {
    for (var i = countFrom; i + 1 < n; i++) {
      if (bytes[i] != 0xFF) {
        continue;
      }
      final marker = bytes[i + 1];
      if (marker == 0xDA) {
        scanAt(i);
      } else if (isJpegFrame(marker)) {
        // A fence: only raises the count (in entropy-coded data `FF` is
        // followed by `00`).
        frameAt(i);
      }
    }
  }
  var largest = least;
  for (final frame in frames) {
    if (frame.all > largest.all) {
      largest = frame;
    }
  }
  var cost = 0.0;
  for (final named in scans) {
    cost += math.max(
      least.all,
      frames.length == 1 ? frames.single.named(named) : largest.all,
    );
  }
  return (
    scans: scans.length,
    cost: cost,
    width: largest.width,
    height: largest.height,
    frame: largest.all,
  );
}

/// A frame of [width] x [height] with [components] (id, horizontal and
/// vertical sampling), one of 1 x 1 when null.
final class _Frame {
  _Frame(this.width, this.height, List<(int, int, int)>? components)
    : components = components ?? const [(-1, 1, 1)] {
    final maxH = this.components.fold(1, (m, c) => math.max(m, c.$2));
    final maxV = this.components.fold(1, (m, c) => math.max(m, c.$3));
    final mcusX = (math.max(1, width) + 8 * maxH - 1) ~/ (8 * maxH);
    final mcusY = (math.max(1, height) + 8 * maxV - 1) ~/ (8 * maxV);
    for (final (id, h, v) in this.components) {
      _pixels[id] = (_pixels[id] ?? 0) + mcusX * h * 8.0 * mcusY * v * 8;
    }
    all = _pixels.values.fold(0.0, (sum, p) => sum + p);
  }

  final int width;
  final int height;
  final List<(int, int, int)> components;
  final Map<int, double> _pixels = {};

  /// The pixels of the blocks of every component.
  late final double all;

  /// The pixels of the blocks of the components [ids] names: all of them
  /// for null, or for an id the frame does not have.
  double named(List<int>? ids) {
    if (ids == null || ids.any((id) => !_pixels.containsKey(id))) {
      return all;
    }
    return ids.toSet().fold(0.0, (sum, id) => sum + _pixels[id]!);
  }
}
