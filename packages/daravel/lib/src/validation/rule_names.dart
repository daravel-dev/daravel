import 'dart:math';

/// The names of the string rules, for the suggestion in the error of an
/// unknown one. `rule_names_lint_test.dart` keeps them equal to the ones
/// `RuleParser` parses, and [nearest] to the lint's copy.
abstract final class RuleNames {
  /// Every name `RuleParser.parseOne` accepts.
  static const Set<String> all = <String>{
    'required',
    'nullable',
    'sometimes',
    'bail',
    'present',
    'filled',
    'prohibited',
    'accepted',
    'accepted_if',
    'active_url',
    'current_password',
    'dimensions',
    'declined',
    'declined_if',
    'required_if',
    'required_unless',
    'required_with',
    'required_without',
    'string',
    'integer',
    'int',
    'numeric',
    'boolean',
    'bool',
    'array',
    'list',
    'map',
    'object',
    'email',
    'url',
    'file',
    'image',
    'mimes',
    'mimetypes',
    'extensions',
    'uuid',
    'ulid',
    'ip',
    'ipv4',
    'ipv6',
    'json',
    'alpha',
    'alpha_num',
    'alpha_dash',
    'ascii',
    'lowercase',
    'uppercase',
    'regex',
    'not_regex',
    'min',
    'max',
    'between',
    'size',
    'digits',
    'digits_between',
    'gt',
    'gte',
    'lt',
    'lte',
    'decimal',
    'multiple_of',
    'min_digits',
    'max_digits',
    'max_bytes',
    'date_equals',
    'timezone',
    'required_with_all',
    'required_without_all',
    'required_if_accepted',
    'present_if',
    'prohibited_if',
    'prohibited_unless',
    'prohibits',
    'missing',
    'missing_if',
    'missing_unless',
    'missing_with',
    'missing_with_all',
    'present_unless',
    'present_with',
    'present_with_all',
    'prohibited_if_accepted',
    'prohibited_if_declined',
    'required_if_declined',
    'required_array_keys',
    'contains',
    'doesnt_contain',
    'doesnt_start_with',
    'doesnt_end_with',
    'in_array',
    'in_array_keys',
    'array_keys',
    'hex_color',
    'mac_address',
    'encoding',
    'base64',
    'exclude',
    'exclude_if',
    'exclude_unless',
    'exclude_with',
    'exclude_without',
    'in',
    'not_in',
    'distinct',
    'confirmed',
    'same',
    'different',
    'starts_with',
    'ends_with',
    'date',
    'date_format',
    'after',
    'after_or_equal',
    'before',
    'before_or_equal',
    'unique',
    'exists',
    'password',
  };

  /// The rule [written] most likely means, or null when none is near:
  /// letter case and separators do not count (`requiredIf`, `starts-with`),
  /// and one typing slip in three letters is forgiven.
  static String? nearest(String written) {
    final wanted = _plain(written);
    // Longer than any rule by more than the slips forgiven.
    if (wanted.length < 2 || wanted.length > 40) {
      return null;
    }
    String? best;
    var least = max(1, wanted.length ~/ 3) + 1;
    for (final name in all) {
      final distance = _distance(wanted, _plain(name));
      if (distance < least) {
        least = distance;
        best = name;
      }
    }
    return best;
  }

  static String _plain(String name) =>
      name.toLowerCase().replaceAll(RegExp('[_ -]'), '');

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
