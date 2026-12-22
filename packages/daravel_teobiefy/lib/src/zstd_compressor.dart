import 'dart:typed_data';

/// Compresses [data] into one Zstandard frame (RFC 8878) that any zstd
/// decoder reads: `zstd_uncompress`, the `zstd` command line, a browser's
/// or a mobile library's. Pure Dart, so the server needs no native library.
///
/// LZ77 over a 1 MiB window (a hash chain, lazy matching, the three repeat
/// offsets), sequences coded with the predefined FSE tables or, where a
/// block gains by it, tables of its own, and literals Huffman-coded where
/// that is smaller. A block that would not be smaller is stored as it is
/// (a raw block, or an RLE block for one repeated byte), so the frame is at
/// most a few bytes larger than [data].
///
/// A frame of up to 1 MiB is a single segment, its window the content
/// size, as `zstd` writes it; a larger one declares a 1 MiB window, so a
/// decoder needs about that much memory beside the output whatever the
/// size. The content size is always in the header; there is no checksum
/// and no dictionary.
Uint8List zstdCompress(List<int> data) {
  final source = data is Uint8List ? data : Uint8List.fromList(data);
  return _Encoder(source).frame();
}

/// `TEOBIEFY_ZSTD`: true for `stored`, false for `compressed` or no value
/// (the default), null for anything else. Case and spaces are ignored.
bool? zstdStoredSetting(String? value) => switch (value?.trim().toLowerCase()) {
  null || '' || 'compressed' => false,
  'stored' => true,
  _ => null,
};

/// The warning for a `TEOBIEFY_ZSTD` that [zstdStoredSetting] does not
/// know, which leaves responses compressed.
String? zstdSettingWarning(String? value) => zstdStoredSetting(value) == null
    ? 'Teobiefy: TEOBIEFY_ZSTD=$value is neither "compressed" nor "stored"; '
          'responses stay compressed.'
    : null;

const int _maxBlock = 128 * 1024;
const int _windowLog = 20;
const int _window = 1 << _windowLog;
const int _minMatch = 4;

/// Chain steps per position: more finds longer matches, more slowly.
const int _searchDepth = 8;

/// Literals in a row after which the search skips ahead, for data with
/// nothing to match (random or already compressed bytes).
const int _skipLog = 8;

/// A growable byte buffer.
final class _Bytes {
  _Bytes(int capacity) : buffer = Uint8List(capacity < 16 ? 16 : capacity);

  Uint8List buffer;
  int length = 0;

  void ensure(int extra) {
    if (length + extra <= buffer.length) {
      return;
    }
    var capacity = buffer.length * 2;
    while (capacity < length + extra) {
      capacity *= 2;
    }
    buffer = Uint8List(capacity)..setRange(0, length, buffer);
  }

  void byte(int value) {
    ensure(1);
    buffer[length++] = value;
  }

  /// [value] as [count] little-endian bytes.
  void little(int value, int count) {
    ensure(count);
    for (var i = 0; i < count; i++) {
      buffer[length++] = (value >>> (8 * i)) & 0xFF;
    }
  }

  void bytes(Uint8List source, int start, int end) {
    ensure(end - start);
    buffer.setRange(length, length + end - start, source, start);
    length += end - start;
  }

  /// Overwrites [count] little-endian bytes at [at].
  void patch(int at, int value, int count) {
    for (var i = 0; i < count; i++) {
      buffer[at + i] = (value >>> (8 * i)) & 0xFF;
    }
  }
}

/// A forward bitstream, least significant bit first, that zstd's decoders
/// read from its end: closed with a 1 bit above the data.
final class _BitWriter {
  _BitWriter(this.out);

  final _Bytes out;
  int _container = 0;
  int _count = 0;

  /// The low [count] bits of [value] (at most 31).
  void add(int value, int count) {
    _container |= (value & ((1 << count) - 1)) << _count;
    _count += count;
    if (_count >= 32) {
      out.ensure(4);
      final buffer = out.buffer;
      var at = out.length;
      buffer[at++] = _container & 0xFF;
      buffer[at++] = (_container >>> 8) & 0xFF;
      buffer[at++] = (_container >>> 16) & 0xFF;
      buffer[at++] = (_container >>> 24) & 0xFF;
      out.length = at;
      _container >>>= 32;
      _count -= 32;
    }
  }

  void close() {
    add(1, 1);
    while (_count > 0) {
      out.byte(_container & 0xFF);
      _container >>>= 8;
      _count -= 8;
    }
    _container = 0;
    _count = 0;
  }
}

/// An FSE encoding table (zstd's `FSE_buildCTable`), or one symbol in
/// `RLE_Mode`, which costs no bits.
final class _FseTable {
  _FseTable._(this.log, this.states, this.deltaBits, this.deltaState, this.rle);

  factory _FseTable.rle() =>
      _FseTable._(0, Uint16List(0), Int32List(0), Int32List(0), true);

  /// The table of a normalized distribution ([counts] sum to `1 << log`,
  /// `-1` standing for a probability below one, as the decoder reads it).
  factory _FseTable(List<int> counts, int log) {
    final size = 1 << log;
    final mask = size - 1;
    final symbolCount = counts.length;
    final spread = Uint8List(size);
    final cumulative = Int32List(symbolCount + 1);
    var high = size - 1;
    for (var s = 0; s < symbolCount; s++) {
      if (counts[s] == -1) {
        cumulative[s + 1] = cumulative[s] + 1;
        spread[high--] = s;
      } else {
        cumulative[s + 1] = cumulative[s] + counts[s];
      }
    }
    final step = (size >> 1) + (size >> 3) + 3;
    var position = 0;
    for (var s = 0; s < symbolCount; s++) {
      for (var n = 0; n < counts[s]; n++) {
        spread[position] = s;
        do {
          position = (position + step) & mask;
        } while (position > high);
      }
    }
    final states = Uint16List(size);
    for (var u = 0; u < size; u++) {
      states[cumulative[spread[u]]++] = size + u;
    }
    final deltaBits = Int32List(symbolCount);
    final deltaState = Int32List(symbolCount);
    var total = 0;
    for (var s = 0; s < symbolCount; s++) {
      final count = counts[s];
      if (count == 0) {
        deltaBits[s] = ((log + 1) << 16) - size;
      } else if (count == -1 || count == 1) {
        deltaBits[s] = (log << 16) - size;
        deltaState[s] = total - 1;
        total++;
      } else {
        final maxBitsOut = log - ((count - 1).bitLength - 1);
        final minStatePlus = count << maxBitsOut;
        deltaBits[s] = (maxBitsOut << 16) - minStatePlus;
        deltaState[s] = total - count;
        total += count;
      }
    }
    return _FseTable._(log, states, deltaBits, deltaState, false);
  }

  final int log;
  final Uint16List states;
  final Int32List deltaBits;
  final Int32List deltaState;
  final bool rle;

  /// The state that first encodes [symbol] (`FSE_initCState2`).
  int start(int symbol) {
    if (rle) {
      return 0;
    }
    final delta = deltaBits[symbol];
    final bits = (delta + (1 << 15)) >> 16;
    final value = (bits << 16) - delta;
    return states[(value >> bits) + deltaState[symbol]];
  }

  /// Writes the bits that move [state] to [symbol]; answers the new state.
  int encode(_BitWriter writer, int state, int symbol) {
    if (rle) {
      return 0;
    }
    final bits = (state + deltaBits[symbol]) >> 16;
    writer.add(state, bits);
    return states[(state >> bits) + deltaState[symbol]];
  }

  void flush(_BitWriter writer, int state) {
    if (!rle) {
      writer.add(state, log);
    }
  }
}

/// The predefined distributions (RFC 8878 §3.1.1.3.2.2).
const List<int> _llDefaultCounts = [
  4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, //
  2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1,
];
const List<int> _ofDefaultCounts = [
  1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, //
  -1, -1, -1, -1, -1,
];
const List<int> _mlDefaultCounts = [
  1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, //
  1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1,
  -1, -1, -1, -1, -1,
];
const int _llDefaultLog = 6;
const int _ofDefaultLog = 5;
const int _mlDefaultLog = 6;

final _FseTable _llDefault = _FseTable(_llDefaultCounts, _llDefaultLog);
final _FseTable _ofDefault = _FseTable(_ofDefaultCounts, _ofDefaultLog);
final _FseTable _mlDefault = _FseTable(_mlDefaultCounts, _mlDefaultLog);

const List<int> _llBase = [
  0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, //
  24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384,
  32768, 65536,
];
const List<int> _llExtra = [
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, //
  3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
];

/// Match length codes start at 3; these are the baselines minus 3.
const List<int> _mlBase = [
  0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, //
  20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 34, 36, 38, 40, 44,
  48, 56, 64, 80, 96, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768,
  65536,
];
const List<int> _mlExtra = [
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, //
  0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 3, 3, //
  4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
];

/// The code of each literal length below 64.
final Uint8List _llCodes = () {
  final codes = Uint8List(64);
  var code = 0;
  for (var length = 0; length < 64; length++) {
    while (code + 1 < _llBase.length && _llBase[code + 1] <= length) {
      code++;
    }
    codes[length] = code;
  }
  return codes;
}();

/// The code of each match length minus 3 below 128.
final Uint8List _mlCodes = () {
  final codes = Uint8List(128);
  var code = 0;
  for (var length = 0; length < 128; length++) {
    while (code + 1 < _mlBase.length && _mlBase[code + 1] <= length) {
      code++;
    }
    codes[length] = code;
  }
  return codes;
}();

int _llCode(int length) =>
    length < 64 ? _llCodes[length] : length.bitLength - 1 + 19;

int _mlCode(int base) => base < 128 ? _mlCodes[base] : base.bitLength - 1 + 36;

/// `log2(x)` with eight fractional bits, for cost estimates.
int _log2Fixed(int x) {
  if (x <= 0) {
    return 0;
  }
  final high = x.bitLength - 1;
  // Linear between powers of two: close enough to rank choices.
  final fraction = high >= 8
      ? (x >> (high - 8)) & 0xFF
      : (x << (8 - high)) & 0xFF;
  return (high << 8) + fraction;
}

/// [counts] (of [total] symbols) scaled to sum to `1 << log`, each present
/// symbol keeping at least one slot; null when they cannot all fit.
Int32List? _normalize(Int32List counts, int symbols, int total, int log) {
  final size = 1 << log;
  final normalized = Int32List(symbols);
  var present = 0;
  var sum = 0;
  for (var s = 0; s < symbols; s++) {
    final count = counts[s];
    if (count == 0) {
      continue;
    }
    present++;
    var slots = (count * size) ~/ total;
    if (slots < 1) {
      slots = 1;
    }
    normalized[s] = slots;
    sum += slots;
  }
  if (present > size) {
    return null;
  }
  // Hand out or take back the difference one slot at a time, where it
  // costs least: a slot is worth count * log2((n + 1) / n) bits.
  while (sum != size) {
    var best = -1;
    var bestScore = 0;
    for (var s = 0; s < symbols; s++) {
      final n = normalized[s];
      if (n == 0 || (sum > size && n == 1)) {
        continue;
      }
      final score = sum < size
          ? counts[s] * (_log2Fixed(n + 1) - _log2Fixed(n))
          : -counts[s] * (_log2Fixed(n) - _log2Fixed(n - 1));
      if (best == -1 || score > bestScore) {
        best = s;
        bestScore = score;
      }
    }
    if (best == -1) {
      return null;
    }
    if (sum < size) {
      normalized[best]++;
      sum++;
    } else {
      normalized[best]--;
      sum--;
    }
  }
  return normalized;
}

/// zstd's `FSE_optimalTableLog`.
int _tableLog(int maxLog, int total, int maxSymbol) {
  final fromSource = (total - 1).bitLength - 1 - 2;
  final fromSize = total.bitLength;
  final fromSymbols = maxSymbol.bitLength + 1;
  final minimum = fromSize < fromSymbols ? fromSize : fromSymbols;
  var log = maxLog;
  if (fromSource < log) {
    log = fromSource;
  }
  if (minimum > log) {
    log = minimum;
  }
  if (log < 5) {
    log = 5;
  }
  return log > maxLog ? maxLog : log;
}

/// Writes the description of a normalized distribution (zstd's
/// `FSE_writeNCount`).
void _writeCounts(_Bytes out, Int32List normalized, int symbols, int log) {
  final size = 1 << log;
  var container = log - 5;
  var count = 4;
  var remaining = size + 1;
  var threshold = size;
  var bits = log + 1;
  var symbol = 0;
  var previousZero = false;
  void flush16() {
    if (count > 16) {
      out
        ..byte(container & 0xFF)
        ..byte((container >>> 8) & 0xFF);
      container >>>= 16;
      count -= 16;
    }
  }

  while (symbol < symbols && remaining > 1) {
    if (previousZero) {
      var start = symbol;
      while (symbol < symbols && normalized[symbol] == 0) {
        symbol++;
      }
      if (symbol == symbols) {
        break;
      }
      while (symbol >= start + 24) {
        start += 24;
        container |= 0xFFFF << count;
        count += 16;
        flush16();
      }
      while (symbol >= start + 3) {
        start += 3;
        container |= 3 << count;
        count += 2;
      }
      container |= (symbol - start) << count;
      count += 2;
      flush16();
    }
    var value = normalized[symbol++];
    final max = (2 * threshold - 1) - remaining;
    remaining -= value < 0 ? -value : value;
    value++;
    if (value >= threshold) {
      value += max;
    }
    container |= value << count;
    count += bits;
    if (value < max) {
      count--;
    }
    previousZero = value == 1;
    while (remaining < threshold) {
      bits--;
      threshold >>= 1;
    }
    flush16();
  }
  while (count > 0) {
    out.byte(container & 0xFF);
    container >>>= 8;
    count -= 8;
  }
}

/// The cost in 1/256 bits of coding [counts] with [normalized] at [log].
int _cost(Int32List counts, List<int> normalized, int symbols, int log) {
  var cost = 0;
  final top = log << 8;
  for (var s = 0; s < symbols; s++) {
    final count = counts[s];
    if (count == 0) {
      continue;
    }
    final n = normalized[s];
    if (n == 0) {
      return -1;
    }
    cost += count * (top - _log2Fixed(n < 0 ? 1 : n));
  }
  return cost;
}

/// The code lengths of a Huffman code of [counts], none above [limit] bits,
/// complete (the decoder infers the last weight from that).
Uint8List _huffmanLengths(Int32List counts, int limit) {
  final lengths = Uint8List(256);
  final sorted = <int>[
    for (var s = 0; s < 256; s++)
      if (counts[s] > 0) counts[s] * 256 + s,
  ]..sort();
  final leaves = sorted.length;
  // Two queues: the leaves in order, then the inner nodes as made.
  final weight = Int64List(2 * leaves);
  final parent = Int32List(2 * leaves);
  for (var i = 0; i < leaves; i++) {
    weight[i] = sorted[i] >> 8;
  }
  var leaf = 0;
  var inner = leaves;
  for (var next = leaves; next < 2 * leaves - 1; next++) {
    int pick() {
      if (leaf < leaves && (inner >= next || weight[leaf] <= weight[inner])) {
        return leaf++;
      }
      return inner++;
    }

    final a = pick();
    final b = pick();
    weight[next] = weight[a] + weight[b];
    parent[a] = next;
    parent[b] = next;
  }
  final depth = Int32List(2 * leaves);
  for (var i = 2 * leaves - 3; i >= 0; i--) {
    depth[i] = depth[parent[i]] + 1;
  }
  var kraft = 0;
  final full = 1 << limit;
  for (var i = 0; i < leaves; i++) {
    final length = depth[i] > limit ? limit : depth[i];
    lengths[sorted[i] & 0xFF] = length;
    kraft += 1 << (limit - length);
  }
  // Too long codes were cut to the limit: lengthen the rarest shorter ones
  // until the code fits, then shorten the commonest while room is left.
  while (kraft > full) {
    for (var i = 0; i < leaves && kraft > full; i++) {
      final s = sorted[i] & 0xFF;
      if (lengths[s] < limit) {
        kraft -= 1 << (limit - lengths[s] - 1);
        lengths[s]++;
      }
    }
  }
  while (kraft < full) {
    for (var i = leaves - 1; i >= 0 && kraft < full; i--) {
      final s = sorted[i] & 0xFF;
      final gain = 1 << (limit - lengths[s]);
      if (lengths[s] > 1 && kraft + gain <= full) {
        kraft += gain;
        lengths[s]--;
      }
    }
  }
  return lengths;
}

final class _Encoder {
  _Encoder(this.source)
    : _view = ByteData.sublistView(source),
      _blockSize = source.length < _maxBlock ? source.length : _maxBlock {
    final n = source.length;
    var hashLog = (n - 1).bitLength;
    hashLog = hashLog < 10 ? 10 : (hashLog > 16 ? 16 : hashLog);
    _hashShift = 32 - hashLog;
    _head = Int32List(1 << hashLog);
    var chainLog = (n - 1).bitLength;
    chainLog = chainLog < 8 ? 8 : (chainLog > 17 ? 17 : chainLog);
    _chainSize = 1 << chainLog;
    _chain = Int32List(_chainSize);
    _literals = Uint8List(_blockSize + 8);
    final maxSequences = _blockSize ~/ _minMatch + 1;
    _litLengths = Int32List(maxSequences);
    _matchLengths = Int32List(maxSequences);
    _offsets = Int32List(maxSequences);
  }

  final Uint8List source;
  final ByteData _view;
  final int _blockSize;
  late final int _hashShift;
  late final Int32List _head;
  late final Int32List _chain;
  late final int _chainSize;
  int _inserted = 0;

  late final Uint8List _literals;
  int _literalCount = 0;
  late final Int32List _litLengths;
  late final Int32List _matchLengths;
  late final Int32List _offsets;
  int _sequenceCount = 0;

  int _rep0 = 1;
  int _rep1 = 4;
  int _rep2 = 8;

  // The result of a search.
  int _foundLength = 0;
  int _foundOffset = 0;

  Uint8List frame() {
    final n = source.length;
    final out = _Bytes(n + 3 * (n ~/ _maxBlock + 1) + 16)
      ..little(0xFD2FB528, 4);
    final single = n <= _window;
    final int fcsFlag;
    final int fcsBytes;
    if (single && n < 256) {
      (fcsFlag, fcsBytes) = (0, 1);
    } else if (n >= 256 && n < 65536 + 256) {
      (fcsFlag, fcsBytes) = (1, 2);
    } else if (n < 0x100000000) {
      (fcsFlag, fcsBytes) = (2, 4);
    } else {
      (fcsFlag, fcsBytes) = (3, 8);
    }
    out.byte((fcsFlag << 6) | (single ? 0x20 : 0));
    if (!single) {
      out.byte((_windowLog - 10) << 3);
    }
    out.little(fcsFlag == 1 ? n - 256 : n, fcsBytes);
    if (n == 0) {
      // One empty raw block, the last.
      out.little(1, 3);
      return out.buffer.sublist(0, out.length);
    }
    final scratch = _Bytes(_blockSize + 1024);
    for (var start = 0; start < n; start += _maxBlock) {
      final end = start + _maxBlock < n ? start + _maxBlock : n;
      _block(out, scratch, start, end, end == n);
    }
    return out.buffer.sublist(0, out.length);
  }

  void _block(_Bytes out, _Bytes scratch, int start, int end, bool last) {
    final size = end - start;
    final first = source[start];
    var same = true;
    for (var i = start + 1; i < end; i++) {
      if (source[i] != first) {
        same = false;
        break;
      }
    }
    if (same && size > 1) {
      out
        ..little((last ? 1 : 0) | (1 << 1) | (size << 3), 3)
        ..byte(first);
      return;
    }
    final rep0 = _rep0;
    final rep1 = _rep1;
    final rep2 = _rep2;
    _parse(start, end);
    scratch.length = 0;
    _writeLiterals(scratch);
    _writeSequences(scratch);
    if (scratch.length < size) {
      out
        ..little((last ? 1 : 0) | (2 << 1) | (scratch.length << 3), 3)
        ..bytes(scratch.buffer, 0, scratch.length);
      return;
    }
    // Not smaller: stored, and the decoder never sees these sequences, so
    // its recent offsets stay as they were.
    _rep0 = rep0;
    _rep1 = rep1;
    _rep2 = rep2;
    out
      ..little((last ? 1 : 0) | (size << 3), 3)
      ..bytes(source, start, end);
  }

  int _hash(int position) =>
      ((_view.getUint32(position, Endian.little) * 2654435761) & 0xFFFFFFFF) >>
      _hashShift;

  /// How many bytes at [a] and [b] agree, up to [limit] from [b].
  int _common(int a, int b, int limit) {
    final start = b;
    while (b + 8 <= limit) {
      final diff =
          _view.getUint64(a, Endian.little) ^ _view.getUint64(b, Endian.little);
      if (diff != 0) {
        return b - start + (((diff & -diff).bitLength - 1) >> 3);
      }
      a += 8;
      b += 8;
    }
    while (b < limit && source[a] == source[b]) {
      a++;
      b++;
    }
    return b - start;
  }

  /// Adds the positions before [target] that are not in the chains yet.
  void _insertUpTo(int target) {
    final last = source.length - _minMatch;
    final end = target <= last ? target : last + 1;
    final mask = _chainSize - 1;
    for (var p = _inserted; p < end; p++) {
      final h = _hash(p);
      _chain[p & mask] = _head[h];
      _head[h] = p + 1;
    }
    if (target > _inserted) {
      _inserted = target;
    }
  }

  /// The best match at [ip], within [end], into [_foundLength] and
  /// [_foundOffset]; answers its gain (0 for none). [literals] is the
  /// number of literals before it, which decides what the recent offsets
  /// cost.
  int _search(int ip, int end, int literals) {
    final limit = end;
    final maxLength = end - ip;
    var bestLength = 0;
    var bestOffset = 0;
    var bestGain = 0;
    final current = _view.getUint32(ip, Endian.little);
    // The recent offsets first: they cost the fewest bits.
    for (var r = 0; r < 3; r++) {
      final offset = r == 0 ? _rep0 : (r == 1 ? _rep1 : _rep2);
      final candidate = ip - offset;
      if (candidate < 0 || offset >= _window) {
        continue;
      }
      if (_view.getUint32(candidate, Endian.little) != current) {
        continue;
      }
      final length = _common(candidate, ip, limit);
      final gain = length * 4 - (literals == 0 && r == 0 ? 3 : 1);
      if (gain > bestGain) {
        bestGain = gain;
        bestLength = length;
        bestOffset = offset;
      }
    }
    final mask = _chainSize - 1;
    final h = _hash(ip);
    var candidate = _head[h] - 1;
    if (ip >= _inserted) {
      _chain[ip & mask] = _head[h];
      _head[h] = ip + 1;
      _inserted = ip + 1;
    } else if (candidate == ip) {
      candidate = _chain[ip & mask] - 1;
    }
    var depth = _searchDepth;
    while (candidate >= 0 && depth-- > 0) {
      final distance = ip - candidate;
      if (distance >= _window || distance <= 0) {
        break;
      }
      if (bestLength < maxLength &&
          source[candidate + bestLength] == source[ip + bestLength] &&
          _view.getUint32(candidate, Endian.little) == current) {
        final length = _common(candidate, ip, limit);
        if (length > bestLength) {
          final gain = length * 4 - (distance + 3).bitLength;
          if (gain > bestGain) {
            bestGain = gain;
            bestLength = length;
            bestOffset = distance;
            if (length == maxLength) {
              break;
            }
          }
        }
      }
      if (distance >= _chainSize) {
        break;
      }
      final next = _chain[candidate & mask] - 1;
      if (next >= candidate) {
        break;
      }
      candidate = next;
    }
    _foundLength = bestLength;
    _foundOffset = bestOffset;
    return bestLength >= _minMatch ? bestGain : 0;
  }

  void _parse(int start, int end) {
    _literalCount = 0;
    _sequenceCount = 0;
    if (_inserted < start) {
      _inserted = start;
    }
    var anchor = start;
    var ip = start;
    final last = end - _minMatch;
    while (ip <= last) {
      var gain = _search(ip, end, ip - anchor);
      if (gain == 0) {
        ip += 1 + ((ip - anchor) >> _skipLog);
        continue;
      }
      var length = _foundLength;
      var offset = _foundOffset;
      // Lazy matching: a better match one or two bytes on wins.
      for (var step = 0; step < 2 && ip + 1 <= last; step++) {
        final nextGain = _search(ip + 1, end, ip + 1 - anchor);
        if (nextGain > gain + 4) {
          ip++;
          gain = nextGain;
          length = _foundLength;
          offset = _foundOffset;
        } else {
          break;
        }
      }
      // Grow the match backwards over literals that agree.
      while (ip > anchor &&
          ip - offset > 0 &&
          source[ip - 1] == source[ip - 1 - offset]) {
        ip--;
        length++;
      }
      _sequence(source, anchor, ip - anchor, offset, length);
      ip += length;
      anchor = ip;
      _insertUpTo(ip);
    }
    final rest = end - anchor;
    _literals.setRange(_literalCount, _literalCount + rest, source, anchor);
    _literalCount += rest;
  }

  /// Records [literals] bytes from [from], then a match of [length] at
  /// [offset], coding the offset against the recent ones.
  void _sequence(
    Uint8List source,
    int from,
    int literals,
    int offset,
    int length,
  ) {
    _literals.setRange(_literalCount, _literalCount + literals, source, from);
    _literalCount += literals;
    final int value;
    // RFC 8878 §3.1.2.5: with no literals, values 1 and 2 name the second
    // and third offsets, and 3 the latest minus one.
    final shift = literals == 0 ? 1 : 0;
    if (literals > 0 && offset == _rep0) {
      value = 1;
    } else if (offset == _rep1) {
      value = 2 - shift;
      _rep1 = _rep0;
      _rep0 = offset;
    } else if (offset == _rep2) {
      value = 3 - shift;
      _push(offset);
    } else if (literals == 0 && offset == _rep0 - 1) {
      value = 3;
      _push(offset);
    } else {
      value = offset + 3;
      _push(offset);
    }
    final i = _sequenceCount++;
    _litLengths[i] = literals;
    _matchLengths[i] = length - 3;
    _offsets[i] = value;
  }

  /// A new latest offset; the others move down.
  void _push(int offset) {
    _rep2 = _rep1;
    _rep1 = _rep0;
    _rep0 = offset;
  }

  void _writeLiterals(_Bytes out) {
    final count = _literalCount;
    final literals = _literals;
    if (count >= 32 && _writeHuffman(out)) {
      return;
    }
    var same = count > 1;
    for (var i = 1; i < count && same; i++) {
      same = literals[i] == literals[0];
    }
    final type = same ? 1 : 0;
    if (count < 32) {
      out.byte(type | (count << 3));
    } else if (count < 4096) {
      out.little(type | (1 << 2) | (count << 4), 2);
    } else {
      out.little(type | (3 << 2) | (count << 4), 3);
    }
    if (same) {
      out.byte(literals[0]);
    } else {
      out.bytes(literals, 0, count);
    }
  }

  /// Huffman-coded literals, when that is smaller than storing them.
  bool _writeHuffman(_Bytes out) {
    final count = _literalCount;
    final literals = _literals;
    final counts = Int32List(256);
    for (var i = 0; i < count; i++) {
      counts[literals[i]]++;
    }
    var maxSymbol = 0;
    var distinct = 0;
    for (var s = 0; s < 256; s++) {
      if (counts[s] > 0) {
        maxSymbol = s;
        distinct++;
      }
    }
    if (distinct < 2) {
      return false;
    }
    final lengths = _huffmanLengths(counts, 11);
    var maxBits = 0;
    var bits = 0;
    for (var s = 0; s <= maxSymbol; s++) {
      if (lengths[s] > maxBits) {
        maxBits = lengths[s];
      }
      bits += counts[s] * lengths[s];
    }
    final four = count >= 256;
    // A cheap bound before the work: the streams alone must save something.
    if ((bits >> 3) + (four ? 10 : 1) + 8 >= count) {
      return false;
    }
    final mark = out.length;
    final int format;
    final int headerSize;
    final int sizeBits;
    if (!four) {
      (format, headerSize, sizeBits) = (0, 3, 10);
    } else if (count <= 1023) {
      (format, headerSize, sizeBits) = (1, 3, 10);
    } else if (count <= 16383) {
      (format, headerSize, sizeBits) = (2, 4, 14);
    } else {
      (format, headerSize, sizeBits) = (3, 5, 18);
    }
    out
      ..ensure(headerSize)
      ..length += headerSize;
    final body = out.length;
    final weights = Uint8List(maxSymbol);
    for (var s = 0; s < maxSymbol; s++) {
      weights[s] = lengths[s] == 0 ? 0 : maxBits + 1 - lengths[s];
    }
    if (!_writeWeights(out, weights)) {
      out.length = mark;
      return false;
    }
    // Canonical codes, as the decoder ranks them: the longest first, each
    // length in symbol order.
    final rankStart = Int32List(maxBits + 2);
    for (var s = 0; s <= maxSymbol; s++) {
      if (lengths[s] > 0) {
        rankStart[lengths[s]] += 1 << (maxBits - lengths[s]);
      }
    }
    var position = 0;
    for (var length = maxBits; length >= 1; length--) {
      final span = rankStart[length];
      rankStart[length] = position;
      position += span;
    }
    final codes = Int32List(256);
    for (var s = 0; s <= maxSymbol; s++) {
      final length = lengths[s];
      if (length > 0) {
        codes[s] = rankStart[length] >> (maxBits - length);
        rankStart[length] += 1 << (maxBits - length);
      }
    }
    void stream(int from, int to) {
      final writer = _BitWriter(out);
      for (var i = to - 1; i >= from; i--) {
        final symbol = literals[i];
        writer.add(codes[symbol], lengths[symbol]);
      }
      writer.close();
    }

    if (!four) {
      stream(0, count);
    } else {
      final jump = out.length;
      out
        ..ensure(6)
        ..length += 6;
      final part = (count + 3) >> 2;
      final sizes = <int>[];
      for (var k = 0; k < 4; k++) {
        final from = part * k;
        final to = k == 3 ? count : part * (k + 1);
        final before = out.length;
        stream(from, to);
        sizes.add(out.length - before);
      }
      if (sizes[0] > 0xFFFF || sizes[1] > 0xFFFF || sizes[2] > 0xFFFF) {
        out.length = mark;
        return false;
      }
      out
        ..patch(jump, sizes[0], 2)
        ..patch(jump + 2, sizes[1], 2)
        ..patch(jump + 4, sizes[2], 2);
    }
    final compressed = out.length - body;
    if (compressed + headerSize >= count + (count < 32 ? 1 : 3)) {
      out.length = mark;
      return false;
    }
    out.patch(
      mark,
      2 | (format << 2) | (count << 4) | (compressed << (4 + sizeBits)),
      headerSize,
    );
    return true;
  }

  /// The Huffman tree description: [weights] FSE-coded, or four bits each
  /// when that is smaller and allowed; false when neither fits.
  bool _writeWeights(_Bytes out, Uint8List weights) {
    final total = weights.length;
    final mark = out.length;
    final direct = total <= 128 ? 1 + ((total + 1) >> 1) : 1 << 30;
    if (total > 1) {
      final counts = Int32List(13);
      var maxWeight = 0;
      var top = 0;
      for (final weight in weights) {
        counts[weight]++;
        if (weight > maxWeight) {
          maxWeight = weight;
        }
      }
      for (var w = 0; w <= maxWeight; w++) {
        if (counts[w] > top) {
          top = counts[w];
        }
      }
      // All the same, or each once: nothing for FSE to gain.
      if (top < total && top > 1) {
        final log = _tableLog(6, total, maxWeight);
        final normalized = _normalize(counts, maxWeight + 1, total, log);
        if (normalized != null) {
          out
            ..ensure(1)
            ..length += 1;
          final start = out.length;
          _writeCounts(out, normalized, maxWeight + 1, log);
          final table = _FseTable(normalized, log);
          final writer = _BitWriter(out);
          // Two states, interleaved; the first holds the even weights.
          var i = total;
          int first;
          int second;
          if (total.isOdd) {
            first = table.start(weights[--i]);
            second = table.start(weights[--i]);
            first = table.encode(writer, first, weights[--i]);
          } else {
            second = table.start(weights[--i]);
            first = table.start(weights[--i]);
          }
          while (i > 0) {
            second = table.encode(writer, second, weights[--i]);
            first = table.encode(writer, first, weights[--i]);
          }
          table
            ..flush(writer, second)
            ..flush(writer, first);
          writer.close();
          final size = out.length - start;
          if (size < 128 && size + 1 < direct) {
            out.buffer[mark] = size;
            return true;
          }
          out.length = mark;
        }
      }
    }
    if (total > 128) {
      return false;
    }
    out.byte(127 + total);
    for (var i = 0; i < total; i += 2) {
      out.byte((weights[i] << 4) | (i + 1 < total ? weights[i + 1] : 0));
    }
    return true;
  }

  void _writeSequences(_Bytes out) {
    final count = _sequenceCount;
    if (count < 128) {
      out.byte(count);
    } else if (count < 0x7F00) {
      out
        ..byte((count >> 8) + 128)
        ..byte(count & 0xFF);
    } else {
      out
        ..byte(0xFF)
        ..little(count - 0x7F00, 2);
    }
    if (count == 0) {
      return;
    }
    final llCodes = Uint8List(count);
    final mlCodes = Uint8List(count);
    final ofCodes = Uint8List(count);
    final llCounts = Int32List(36);
    final mlCounts = Int32List(53);
    final ofCounts = Int32List(32);
    for (var i = 0; i < count; i++) {
      final llCode = _llCode(_litLengths[i]);
      final mlCode = _mlCode(_matchLengths[i]);
      final ofCode = _offsets[i].bitLength - 1;
      llCodes[i] = llCode;
      mlCodes[i] = mlCode;
      ofCodes[i] = ofCode;
      llCounts[llCode]++;
      mlCounts[mlCode]++;
      ofCounts[ofCode]++;
    }
    final modes = out.length;
    out.byte(0);
    final ll = _chooseTable(
      out,
      llCounts,
      count,
      _llDefaultCounts,
      _llDefaultLog,
      _llDefault,
      9,
    );
    final of = _chooseTable(
      out,
      ofCounts,
      count,
      _ofDefaultCounts,
      _ofDefaultLog,
      _ofDefault,
      8,
    );
    final ml = _chooseTable(
      out,
      mlCounts,
      count,
      _mlDefaultCounts,
      _mlDefaultLog,
      _mlDefault,
      9,
    );
    out.buffer[modes] = (ll.$2 << 6) | (of.$2 << 4) | (ml.$2 << 2);
    final llTable = ll.$1;
    final ofTable = of.$1;
    final mlTable = ml.$1;

    final writer = _BitWriter(out);
    var n = count - 1;
    var mlState = mlTable.start(mlCodes[n]);
    var ofState = ofTable.start(ofCodes[n]);
    var llState = llTable.start(llCodes[n]);
    void extra(int i) {
      final llCode = llCodes[i];
      final mlCode = mlCodes[i];
      final ofCode = ofCodes[i];
      writer
        ..add(_litLengths[i] - _llBase[llCode], _llExtra[llCode])
        ..add(_matchLengths[i] - _mlBase[mlCode], _mlExtra[mlCode])
        ..add(_offsets[i] - (1 << ofCode), ofCode);
    }

    extra(n);
    while (--n >= 0) {
      ofState = ofTable.encode(writer, ofState, ofCodes[n]);
      mlState = mlTable.encode(writer, mlState, mlCodes[n]);
      llState = llTable.encode(writer, llState, llCodes[n]);
      extra(n);
    }
    mlTable.flush(writer, mlState);
    ofTable.flush(writer, ofState);
    llTable.flush(writer, llState);
    writer.close();
  }

  /// The table of one sequence field: RLE for a single code, else the
  /// predefined one or one of this block's, whichever costs fewer bits;
  /// a table of its own is described in [out]. Answers it and its mode.
  (_FseTable, int) _chooseTable(
    _Bytes out,
    Int32List counts,
    int total,
    List<int> defaults,
    int defaultLog,
    _FseTable predefined,
    int maxLog,
  ) {
    var maxSymbol = 0;
    var distinct = 0;
    for (var s = 0; s < counts.length; s++) {
      if (counts[s] > 0) {
        maxSymbol = s;
        distinct++;
      }
    }
    if (distinct == 1 && total > 2) {
      out.byte(maxSymbol);
      return (_FseTable.rle(), 1);
    }
    final predefinedCost = maxSymbol < defaults.length
        ? _cost(counts, defaults, maxSymbol + 1, defaultLog)
        : -1;
    // Below some sequences a description never pays for itself.
    if (total < 16 && predefinedCost >= 0) {
      return (predefined, 0);
    }
    final log = _tableLog(maxLog, total, maxSymbol);
    final normalized = _normalize(counts, maxSymbol + 1, total, log);
    if (normalized == null) {
      return (predefined, 0);
    }
    final mark = out.length;
    _writeCounts(out, normalized, maxSymbol + 1, log);
    final ownCost =
        _cost(counts, normalized, maxSymbol + 1, log) +
        ((out.length - mark) << 11);
    if (predefinedCost >= 0 && predefinedCost <= ownCost) {
      out.length = mark;
      return (predefined, 0);
    }
    return (_FseTable(normalized, log), 2);
  }
}
