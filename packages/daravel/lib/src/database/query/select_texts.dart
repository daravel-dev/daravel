import 'package:meta/meta.dart';

/// The SQL of the selects compiled before: an application has few shapes of
/// them, and sends each again and again with other values.
///
/// A text is asked for by the pieces it is made of, in order: the quoted
/// names, the words, the placeholders, the length of a list of values. The
/// grammar writes a statement as pieces and nothing else, and the text is
/// made from them alone, so there is no part of a statement that the key
/// could leave out: two statements with the same pieces are the same text,
/// for any dialect, connection, prefix or scope.
@internal
abstract final class SelectTexts {
  /// The places for a text, in pairs. A power of two.
  static const int places = 1024;

  /// A longer text is not kept, nor one of more pieces: the memory they can
  /// take in all has a bound.
  static const int maxLength = 4000, maxPieces = 200;

  static final List<_Kept?> _kept = List.filled(places, null);

  /// Whether texts are looked for; a test compares with and without.
  @visibleForTesting
  static bool enabled = true;

  /// Forgets every text.
  @visibleForTesting
  static void clear() => _kept.fillRange(0, places, null);

  /// The texts kept.
  @visibleForTesting
  static int get length => _kept.nonNulls.length;

  /// The text of the first [count] of [pieces], made by [render] when it is
  /// not known. The caller leaves [pieces] alone from here on.
  static String of(
    List<Object?> pieces,
    int count,
    String Function(List<Object?> pieces, int start, int end) render,
  ) {
    if (count > maxPieces || !enabled) {
      return render(pieces, 0, count);
    }
    var hash = count;
    for (var i = 0; i < count; i++) {
      hash = (hash ^ pieces[i].hashCode) * 0x2545F4914F6CDD1D;
      hash ^= hash >>> 32;
    }
    // Two places for each hash, the one used last in front: a statement that
    // is asked for again stays while others that never return pass by.
    final at = hash & (places - 2);
    final first = _kept[at];
    if (first != null && first.isOf(hash, pieces, count)) {
      return first.sql;
    }
    final second = _kept[at + 1];
    if (second != null && second.isOf(hash, pieces, count)) {
      _kept[at + 1] = first;
      _kept[at] = second;
      return second.sql;
    }
    final sql = render(pieces, 0, count);
    if (sql.length <= maxLength) {
      _kept[at + 1] = first;
      _kept[at] = _Kept(hash, pieces, count, sql);
    }
    return sql;
  }
}

final class _Kept {
  const _Kept(this.hash, this.pieces, this.count, this.sql);

  final int hash;
  final List<Object?> pieces;
  final int count;
  final String sql;

  /// Whether this is the text of the first [count] of [pieces]: each of them
  /// is compared, the hash only saves the work where it differs.
  bool isOf(int hash, List<Object?> pieces, int count) {
    if (this.hash != hash || this.count != count) {
      return false;
    }
    final own = this.pieces;
    for (var i = 0; i < count; i++) {
      final a = own[i];
      final b = pieces[i];
      if (!identical(a, b) && a != b) {
        return false;
      }
    }
    return true;
  }
}
