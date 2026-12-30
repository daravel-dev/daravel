/// A URI template of RFC 6570 levels 1 and 2, as resource templates use
/// them: `docs://products/{sku}` and `files://{+path}`.
///
/// `{name}` matches one percent-decoded value without `/`, `?` or `#`;
/// `{+name}` also matches `/`. Two expressions need literal text between
/// them (`{a}{b}` is refused: nothing says where `a` ends).
///
/// Matching never backtracks: each value ends at the first occurrence of
/// the literal after it (the last one at the end of the URI), so a URI is
/// matched in time linear in its length times the expressions, whatever
/// a client sends. A regular expression of the same template could take
/// polynomial time on a crafted URI.
final class McpUriTemplate {
  /// Parses [template]; a malformed one is an [ArgumentError].
  McpUriTemplate(this.template) {
    var index = 0;
    final names = <String>{};
    for (final match in _expression.allMatches(template)) {
      final literal = template.substring(index, match.start);
      if (literal.contains('{') || literal.contains('}')) {
        throw _malformed();
      }
      if (_parts.isNotEmpty && literal.isEmpty) {
        throw ArgumentError.value(
          template,
          'template',
          'needs literal text between two expressions',
        );
      }
      _literals.add(literal);
      final name = match[2]!;
      if (!names.add(name)) {
        throw ArgumentError.value(template, 'template', 'names {$name} twice');
      }
      _parts.add((name: name, reserved: match[1] == '+'));
      index = match.end;
    }
    final rest = template.substring(index);
    if (rest.contains('{') || rest.contains('}')) {
      throw _malformed();
    }
    _literals.add(rest);
  }

  static final RegExp _expression = RegExp(r'\{(\+?)([A-Za-z0-9_]+)\}');

  ArgumentError _malformed() => ArgumentError.value(
    template,
    'template',
    'is not a URI template of {name} and {+name} expressions',
  );

  /// The template as written.
  final String template;

  /// The literal text around the expressions: one more than [_parts].
  final List<String> _literals = <String>[];
  final List<({String name, bool reserved})> _parts =
      <({String name, bool reserved})>[];

  /// The variable names, in order.
  List<String> get variables => [for (final part in _parts) part.name];

  static final RegExp _separator = RegExp(r'[/\\]');

  /// The variables of [uri] when it matches this template, else null. A
  /// value that is not valid percent-encoding, or holds a NUL, makes [uri]
  /// not match, and so does a `/` or `\` in the value of a `{name}`,
  /// percent-encoded or not.
  Map<String, String>? match(String uri) {
    if (!uri.startsWith(_literals.first)) {
      return null;
    }
    var position = _literals.first.length;
    final values = <String, String>{};
    for (var i = 0; i < _parts.length; i++) {
      final part = _parts[i];
      final after = _literals[i + 1];
      final last = i == _parts.length - 1;
      final int end;
      if (last) {
        if (!uri.endsWith(after) || uri.length - after.length < position) {
          return null;
        }
        end = uri.length - after.length;
      } else {
        end = uri.indexOf(after, position);
        if (end < 0) {
          return null;
        }
      }
      final raw = uri.substring(position, end);
      if (raw.contains('?') ||
          raw.contains('#') ||
          (!part.reserved && raw.contains('/'))) {
        return null;
      }
      final String value;
      try {
        value = Uri.decodeComponent(raw);
      } on ArgumentError {
        return null;
      } on FormatException {
        return null; // Bytes that are no UTF-8.
      }
      if (value.contains('\x00')) {
        return null; // The system ends the path of a file there.
      }
      if (!part.reserved && value.contains(_separator)) {
        return null; // One value, also where `%2F` stands for the `/`.
      }
      values[part.name] = value;
      position = end + after.length;
    }
    if (_parts.isEmpty) {
      return uri == template ? values : null;
    }
    return position == uri.length ? values : null;
  }

  /// The template with [values] substituted, percent-encoded (`{+name}`
  /// keeps `/`).
  String expand(Map<String, String> values) =>
      template.replaceAllMapped(_expression, (match) {
        final encoded = Uri.encodeComponent(values[match[2]!] ?? '');
        return match[1] == '+' ? encoded.replaceAll('%2F', '/') : encoded;
      });

  @override
  String toString() => template;
}
