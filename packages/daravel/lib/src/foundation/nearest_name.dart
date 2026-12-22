import 'dart:math' show max, min;

/// Looks for the name that [NearestName.new] was given mistyped, among the
/// names that exist: a validation rule, a segment of a route.
///
/// Letter case and separators do not count (`requiredIf` for
/// `required_if`, `starts-with`), and one typing slip in three letters is
/// forgiven. Text longer than 40 characters is near nothing, so what a
/// client sends does not make the search long.
final class NearestName {
  /// The search for what [written] means.
  NearestName(String written) : _wanted = _plain(written);

  final String _wanted;

  /// The slips forgiven.
  late final int _allowed = max(1, _wanted.length ~/ 3);

  /// The one of [names] that is nearest, the first of equals, or null when
  /// none is near.
  String? among(Iterable<String> names) {
    String? best;
    int? least;
    for (final name in names) {
      final slips = this.slips(name);
      if (slips != null && (least == null || slips < least)) {
        least = slips;
        best = name;
      }
    }
    return best;
  }

  /// The slips between what was written and [name], or null when they are
  /// more than are forgiven.
  int? slips(String name) {
    if (_wanted.length < 2 || _wanted.length > 40) {
      return null;
    }
    final plain = _plain(name);
    // Each letter more or less is a slip already.
    if ((plain.length - _wanted.length).abs() > _allowed) {
      return null;
    }
    final slips = _distance(_wanted, plain);
    return slips > _allowed ? null : slips;
  }

  static final RegExp _separators = RegExp('[_ -]');

  static String _plain(String name) =>
      name.toLowerCase().replaceAll(_separators, '');

  /// Insertions, deletions, replacements and swaps of neighbours between
  /// [a] and [b].
  static int _distance(String a, String b) {
    var beforeLast = List<int>.filled(b.length + 1, 0);
    var last = List<int>.generate(b.length + 1, (i) => i);
    for (var i = 1; i <= a.length; i++) {
      final row = List<int>.filled(b.length + 1, i);
      for (var j = 1; j <= b.length; j++) {
        final same = a[i - 1] == b[j - 1];
        row[j] = min(
          min(row[j - 1], last[j]) + 1,
          last[j - 1] + (same ? 0 : 1),
        );
        if (i > 1 && j > 1 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1]) {
          row[j] = min(row[j], beforeLast[j - 2] + 1);
        }
      }
      beforeLast = last;
      last = row;
    }
    return last[b.length];
  }
}
