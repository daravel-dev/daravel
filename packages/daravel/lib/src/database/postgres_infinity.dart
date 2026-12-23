import 'dart:async';
import 'dart:typed_data';

import 'package:postgres/postgres.dart' as pg;

/// The text PostgreSQL prints for a binary `date`, `timestamp` or
/// `timestamptz` that `package:postgres` left undecoded, which it does only
/// for the two infinities: the largest integer of the type and the smallest.
String infinityText(List<int> bytes) =>
    bytes.first < 0x80 ? 'infinity' : '-infinity';

/// The types of a driver connection: those of `package:postgres`, with date
/// arrays that can hold an infinity ([_DateArrayCodec]).
final pg.TypeRegistry postgresTypes = pg.TypeRegistry(
  codecs: const {
    1182: _DateArrayCodec(1082), // date[]
    1115: _DateArrayCodec(1114), // timestamp[]
    1185: _DateArrayCodec(1184), // timestamptz[]
  },
);

/// Reads an array of the date type [_element] whose elements may be
/// `infinity` or `-infinity`, each given as that text beside the [DateTime]s.
///
/// `package:postgres` 3.7 reads such an element as a wrong date, or throws
/// and closes the connection; 3.8 leaves the whole array undecoded. An array
/// without one, and every value written, is left to the package.
final class _DateArrayCodec implements pg.Codec {
  const _DateArrayCodec(this._element);

  final int _element;

  static final pg.TypeRegistry _builtIn = pg.TypeRegistry();

  @override
  FutureOr<pg.EncodedValue?> encode(
    pg.TypedValue input,
    pg.CodecContext context,
  ) => _builtIn.encode(input, context);

  @override
  FutureOr<Object?> decode(pg.EncodedValue input, pg.CodecContext context) {
    final bytes = input.bytes;
    if (bytes == null || !input.isBinary || !_holdsInfinity(bytes)) {
      return _builtIn.decode(input, context);
    }
    final data = ByteData.sublistView(bytes);
    final dimensions = data.getInt32(0);
    var at = _firstElement(dimensions);
    Object? read(int dimension) {
      if (dimension < dimensions) {
        // Its size, and its lower bound, which a Dart list does not have.
        final size = data.getInt32(12 + 8 * dimension);
        return [for (var i = 0; i < size; i++) read(dimension + 1)];
      }
      final length = data.getInt32(at);
      at += 4;
      if (length < 0) {
        return null;
      }
      final element = Uint8List.sublistView(bytes, at, at += length);
      return _isInfinity(ByteData.sublistView(element), 0, length)
          ? infinityText(element)
          : _builtIn.decode(
              pg.EncodedValue.binary(element, typeOid: _element),
              context,
            );
    }

    return read(0);
  }

  /// Where the elements of an array start: after the number of dimensions,
  /// the null flag, the element type, and a size and lower bound for each
  /// dimension. An element is its length (-1 for NULL) and its bytes.
  static int _firstElement(int dimensions) => 12 + 8 * dimensions;

  static bool _holdsInfinity(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    var at = _firstElement(data.getInt32(0));
    while (at < bytes.length) {
      final length = data.getInt32(at);
      at += 4;
      if (length > 0) {
        if (_isInfinity(data, at, length)) {
          return true;
        }
        at += length;
      }
    }
    return false;
  }

  static bool _isInfinity(ByteData data, int at, int length) {
    if (length == 4) {
      final days = data.getInt32(at);
      return days == 0x7FFFFFFF || days == -0x80000000;
    }
    final micros = data.getInt64(at);
    return micros == 0x7FFFFFFFFFFFFFFF || micros == -0x8000000000000000;
  }
}
