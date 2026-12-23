/// A route's host: `admin.example.com` or `{tenant}.example.com`, where
/// `{tenant:slug}` also names the column of a model binding. A parameter is
/// one label, so it cannot swallow a dot.
final class DomainPattern {
  DomainPattern._(
    this.source,
    this.names,
    this.fields,
    this._regex, {
    required this._sharesLabel,
  });

  /// A host pattern with `{param}` placeholders: `{account}.example.com`.
  factory DomainPattern(String source) {
    final names = <String>[];
    final fields = <String, String>{};
    final buffer = StringBuffer('^');
    var position = 0;
    for (final match in _parameter.allMatches(source)) {
      _literal(source, source.substring(position, match.start), buffer);
      final name = match[1]!;
      final column = match[3];
      if (names.contains(name)) {
        throw ArgumentError.value(source, 'domain', 'Repeated parameter');
      }
      names.add(name);
      if (column != null) {
        fields[name] = column;
      }
      // Nor a colon: an IPv6 address is no host name.
      buffer.write('([^.:]+)');
      position = match.end;
    }
    _literal(source, source.substring(position), buffer);
    buffer.write(r'$');
    return DomainPattern._(
      source,
      List.unmodifiable(names),
      Map.unmodifiable(fields),
      RegExp(buffer.toString(), caseSensitive: false),
      sharesLabel: source
          .split('.')
          .any((label) => _parameter.allMatches(label).length > 1),
    );
  }

  static final RegExp _parameter = RegExp(
    r'\{([A-Za-z_]\w*)(:([A-Za-z_]\w*))?\}',
  );
  static final RegExp _plain = RegExp(r'^[A-Za-z0-9.-]*$');

  static void _literal(String source, String text, StringBuffer buffer) {
    if (!_plain.hasMatch(text)) {
      throw ArgumentError.value(source, 'domain', 'Invalid domain pattern');
    }
    buffer.write(text.replaceAll('.', '[.]'));
  }

  /// The pattern as written.
  final String source;

  /// The parameters, in order.
  final List<String> names;

  /// The columns of `{tenant:slug}`, by parameter.
  final Map<String, String> fields;

  final RegExp _regex;

  /// Whether a label holds more than one parameter (`{app}-{team}`).
  final bool _sharesLabel;

  /// The parameters of [host], or `null` when it does not match.
  Map<String, String>? match(String host) {
    // Every way to divide a label among its parameters is tried, so one
    // longer than DNS allows (63) is not worth looking at.
    if (_sharesLabel && host.split('.').any((label) => label.length > 63)) {
      return null;
    }
    final found = _regex.firstMatch(host);
    if (found == null) {
      return null;
    }
    return {for (var i = 0; i < names.length; i++) names[i]: found[i + 1]!};
  }

  /// What a parameter of a host is: the characters a request's `Host` may
  /// have, without the dot that would end the label.
  static final RegExp _label = RegExp(r'^[A-Za-z0-9_-]{1,63}$');
  static final RegExp _port = RegExp(r':[0-9]{1,5}$');

  /// The host with [params] filled in; `null` values are for [missing].
  ///
  /// A value is one label of a host name: 1 to 63 letters, digits, `-` and
  /// `_` (an international name in its ASCII form, `xn--...`), as [match]
  /// finds it. Any other throws an [ArgumentError], because the rest of the
  /// URL would not be on the host of the pattern. A parameter that ends the
  /// pattern may carry a port after it (`localhost:8000`), as [match]
  /// ignores one.
  String fill(
    Map<String, Object?> params,
    Never Function(String name) missing,
  ) => source.replaceAllMapped(_parameter, (match) {
    final name = match[1]!;
    final value = '${params[name] ?? missing(name)}';
    final label = match.end == source.length
        ? value.replaceFirst(_port, '')
        : value;
    if (!_label.hasMatch(label)) {
      throw ArgumentError.value(
        value,
        name,
        'A parameter of the domain "$source" is one label of a host name '
        '(letters, digits, "-" and "_")',
      );
    }
    return value;
  });

  /// [host] without its port or the root dot, in lower case. An IPv6
  /// address, with or without its brackets, is given without them.
  static String normalize(String host) {
    var name = host.toLowerCase();
    if (name.startsWith('[')) {
      final close = name.indexOf(']');
      return close == -1 ? name : name.substring(1, close);
    }
    final colon = name.indexOf(':');
    if (colon != -1) {
      if (name.indexOf(':', colon + 1) != -1) {
        return name; // IPv6, as `Request.host` gives it.
      }
      name = name.substring(0, colon);
    }
    return name.endsWith('.') ? name.substring(0, name.length - 1) : name;
  }
}
