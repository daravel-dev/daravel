/// `url_redaction.dart` as it was before #1035 (commit ee6900a30), without
/// its comments: `url_redaction_differential_test.dart` checks that nothing
/// this version masks became readable. Frozen: do not fix it.
library;

String redactUrlPassword(String url, {bool loneUserIsPassword = false}) {
  final separator = url.indexOf('://');
  final start = separator > 0 && _isScheme(url, separator)
      ? separator + 3
      : (url.startsWith('//') ? 2 : 0);
  return _replaceSpans(
    url,
    _urlSpans(
      url,
      start,
      const [],
      loneUser: loneUserIsPassword ? .password : .keep,
    ),
  );
}

bool _endsAuthority(int c) => c == 0x2f || c == 0x3f || c == 0x23;

bool _isParameterCharacter(int c) => c == 0x26 || c == 0x3d || c == 0x3b;

int _userInfoEnd(String url, int at, int limit) {
  var last = at;
  for (var i = at + 1; i < limit; i++) {
    final c = url.codeUnitAt(i);
    if (_endsAuthority(c)) {
      break;
    }
    if (c == 0x40) {
      last = i;
    }
  }
  return last;
}

typedef _Span = (int, int, String);

enum _LoneUser { keep, authority, nested, password }

void _passwordSpans(
  String url,
  int start,
  int limit,
  List<_Span> spans, {
  required _LoneUser loneUser,
}) {
  var end = start;
  while (end < limit && !_endsAuthority(url.codeUnitAt(end))) {
    end++;
  }
  final lone = _loneUserSpan(url, start, end, limit, loneUser);
  if (lone != null) {
    spans.add((lone.$1, lone.$2, '***'));
  }
  final user = _userInfoSpan(url, start, end, limit) ?? lone;
  var path = end;
  if (user != null) {
    if (user != lone) {
      spans.add((user.$1, user.$2, '***'));
    }
    path = user.$2;
    while (path < limit && !_endsAuthority(url.codeUnitAt(path))) {
      path++;
    }
  }
  final segment = _pathSegmentSpan(url, path, limit);
  if (segment != null) {
    spans.add((segment.$1, segment.$2, '***'));
  }
}

(int, int)? _userInfoSpan(String url, int start, int end, int limit) {
  final at = _lastIn(url, 0x40, start, end);
  if (at >= 0) {
    final colon = _firstIn(url, 0x3a, start, at);
    return colon >= 0 ? (colon + 1, at) : null;
  }
  final colon = _authorityColon(url, start, end);
  if (colon >= 0) {
    if (!_isPort(url, colon + 1, end)) {
      final first = _firstIn(url, 0x40, end, limit);
      return first < 0 ? null : (colon + 1, _userInfoEnd(url, first, limit));
    }
    if (end < limit && url.codeUnitAt(end) == 0x2f) {
      for (var i = end + 1; i < limit; i++) {
        final c = url.codeUnitAt(i);
        if (_endsAuthority(c) || _isParameterCharacter(c)) {
          break;
        }
        if (c == 0x40) {
          if (i == end + 1) {
            break;
          }
          return (colon + 1, _userInfoEnd(url, i, limit));
        }
      }
    }
    return null;
  }
  return null;
}

(int, int)? _loneUserSpan(
  String url,
  int start,
  int end,
  int limit,
  _LoneUser loneUser,
) {
  if (loneUser == _LoneUser.keep) {
    return null;
  }
  final last = _lastIn(url, 0x40, start, end);
  if (last >= 0) {
    final colon = _firstIn(url, 0x3a, start, last);
    final at = colon >= 0
        ? _lastIn(url, 0x40, start, colon)
        : loneUser == _LoneUser.nested
        ? _nestedUserEnd(url, start, last, end)
        : last;
    return at > start ? (start, at) : null;
  }
  if (loneUser != _LoneUser.password ||
      _authorityColon(url, start, end) >= 0 ||
      (start < end && url.codeUnitAt(start) == 0x5b)) {
    return null;
  }
  final first = _firstIn(url, 0x40, end, limit);
  return first < 0 ? null : (start, _userInfoEnd(url, first, limit));
}

int _nestedUserEnd(String url, int start, int last, int end) {
  if (!_isWebScheme(url, start) || _portOrPathFollows(url, last + 1, end)) {
    return last;
  }
  var separator = -1;
  var equals = false;
  for (var i = start; i < last; i++) {
    final c = url.codeUnitAt(i);
    if (c == 0x26 || c == 0x3b) {
      separator = i;
      equals = false;
    } else if (separator >= 0) {
      final encoded = _isEncodedEquals(url, i);
      if (c == 0x3d || encoded) {
        equals = true;
        i += encoded ? 2 : 0;
      } else if (equals && c != 0x40) {
        return _lastIn(url, 0x40, start, separator);
      }
    }
  }
  return last;
}

bool _isWebScheme(String url, int start) {
  final from = _schemeStart(url, start - 3);
  return const {
    'http',
    'https',
    'ws',
    'wss',
  }.contains(url.substring(from, start - 3).toLowerCase());
}

bool _portOrPathFollows(String url, int from, int end) {
  if (from < end && url.codeUnitAt(from) == 0x5b) {
    return true;
  }
  for (var i = from; i < end; i++) {
    final c = url.codeUnitAt(i);
    if (_isParameterCharacter(c)) {
      return false;
    }
    if (c == 0x3a) {
      return i + 1 < end && _isPort(url, i + 1, i + 2);
    }
  }
  return end < url.length && url.codeUnitAt(end) == 0x2f;
}

bool _isEncodedEquals(String url, int i) =>
    url.startsWith('%3D', i) || url.startsWith('%3d', i);

(int, int)? _pathSegmentSpan(String url, int from, int limit) {
  var colonInSegment = -1;
  var parameter = false;
  for (var i = from; i < limit; i++) {
    final c = url.codeUnitAt(i);
    if (c == 0x3f || c == 0x23) {
      return null;
    }
    if (c == 0x2f) {
      colonInSegment = -1;
      parameter = false;
    } else if (c == 0x40) {
      if (colonInSegment >= 0 && !parameter) {
        return (colonInSegment + 1, _userInfoEnd(url, i, limit));
      }
    } else if (c == 0x3a) {
      if (colonInSegment < 0) {
        colonInSegment = i;
      }
    } else if (_isParameterCharacter(c)) {
      parameter = true;
    }
  }
  return null;
}

int _firstIn(String url, int c, int from, int to) {
  for (var i = from; i < to; i++) {
    if (url.codeUnitAt(i) == c) {
      return i;
    }
  }
  return -1;
}

int _lastIn(String url, int c, int from, int to) {
  for (var i = to - 1; i >= from; i--) {
    if (url.codeUnitAt(i) == c) {
      return i;
    }
  }
  return -1;
}

int _authorityColon(String url, int start, int end) {
  if (start < end && url.codeUnitAt(start) == 0x5b) {
    final close = _firstIn(url, 0x5d, start + 1, end);
    return close < 0 ? -1 : _firstIn(url, 0x3a, close + 1, end);
  }
  return _firstIn(url, 0x3a, start, end);
}

bool _isPort(String url, int from, int to) {
  if (from >= to) {
    return false;
  }
  for (var i = from; i < to; i++) {
    final c = url.codeUnitAt(i);
    if (c < 0x30 || c > 0x39) {
      return false;
    }
  }
  return true;
}

bool _isScheme(String url, int end) {
  if (end == 0) {
    return false;
  }
  for (var i = 0; i < end; i++) {
    final c = url.codeUnitAt(i);
    final letter = (c | 0x20) >= 0x61 && (c | 0x20) <= 0x7a;
    if (!letter &&
        (i == 0 ||
            !((c >= 0x30 && c <= 0x39) ||
                c == 0x2b ||
                c == 0x2d ||
                c == 0x2e))) {
      return false;
    }
  }
  return true;
}

const List<String> sensitiveKeyNames = <String>[
  'password',
  'passwd',
  'pwd',
  'token',
  'authorization',
  'bearer',
  'cookie',
  'secret',
  'api_key',
  'apikey',
  'jwt',
  'session_id',
  'private_key',
  'credentials',
  'dsn',
  'signature',
];

String normalizeKeyName(String key) =>
    key.toLowerCase().replaceAll('-', '').replaceAll('_', '');

bool isSensitiveKeyName(String key, [List<String> names = sensitiveKeyNames]) {
  final normalized = normalizeKeyName(key);
  return names.any((name) => normalized.contains(normalizeKeyName(name)));
}

const Set<String> _exactUrlKeyNames = {'sig', 'key', 'code', 'auth', 'pass'};

String redactUrl(
  String url, {
  bool loneUserIsPassword = false,
  List<String> names = sensitiveKeyNames,
}) {
  final separator = url.indexOf('://');
  final start = separator > 0 && _isScheme(url, separator)
      ? separator + 3
      : (url.startsWith('//') ? 2 : 0);
  final passwords = _urlSpans(
    url,
    start,
    _urlStarts(url),
    loneUser: loneUserIsPassword ? .password : .keep,
  );
  return _replaceSpans(url, [
    ...passwords,
    ..._pairSpans(url, 0, names),
    if (_holdSeparator(url, passwords))
      ..._pairSpans(url, 0, names, passwords: passwords),
  ]);
}

int _schemeStart(String text, int separator) {
  var start = separator;
  while (start > 0 && _isSchemeCharacter(text.codeUnitAt(start - 1))) {
    start--;
  }
  while (start < separator && !_isLetter(text.codeUnitAt(start))) {
    start++;
  }
  return start;
}

List<(int, int)> _urlStarts(String text) {
  final starts = <(int, int)>[];
  var separator = text.indexOf('://');
  while (separator >= 0) {
    final schemeStart = _schemeStart(text, separator);
    if (schemeStart < separator) {
      starts.add((schemeStart, separator + 3));
    }
    separator = text.indexOf('://', separator + 3);
  }
  return starts;
}

List<_Span> _urlSpans(
  String text,
  int start,
  List<(int, int)> starts, {
  _LoneUser loneUser = .keep,
}) {
  final authorities = <int>[start];
  final limits = <int>[];
  for (final (schemeStart, authority) in starts) {
    if (authority <= start) {
      continue;
    }
    if (schemeStart == authorities.last) {
      continue; // user info of the URL before
    }
    limits.add(schemeStart);
    authorities.add(authority);
  }
  limits.add(text.length);
  final spans = <_Span>[];
  var inQuery = false;
  for (var i = 0; i < authorities.length; i++) {
    final own = spans.length;
    _passwordSpans(
      text,
      authorities[i],
      limits[i],
      spans,
      loneUser: switch (loneUser) {
        .password when i > 0 => .keep,
        .authority when inQuery => .nested,
        _ => loneUser,
      },
    );
    if (loneUser == .authority && !inQuery) {
      var from = authorities[i];
      for (final (start, end, _) in spans.skip(own)) {
        inQuery = inQuery || _queryStart(text, from, start) >= 0;
        from = end;
      }
      inQuery = inQuery || _queryStart(text, from, limits[i]) >= 0;
    }
  }
  return spans;
}

String _replaceSpans(String text, List<_Span> spans) {
  if (spans.isEmpty) {
    return text;
  }
  spans.sort((a, b) => a.$1.compareTo(b.$1));
  final out = StringBuffer();
  var copied = 0;
  var i = 0;
  while (i < spans.length) {
    var (from, to, shown) = spans[i];
    for (i++; i < spans.length && spans[i].$1 <= to; i++) {
      if (spans[i].$2 > to) {
        to = spans[i].$2;
      }
      if (spans[i].$3 != shown) {
        shown = '***';
      }
    }
    out
      ..write(text.substring(copied, from))
      ..write(shown);
    copied = to;
  }
  out.write(text.substring(copied));
  return out.toString();
}

int _queryStart(String text, int from, int to) {
  for (var i = from; i < to; i++) {
    final c = text.codeUnitAt(i);
    if (c == 0x3f || c == 0x23) {
      return i;
    }
  }
  return -1;
}

bool _holdSeparator(String text, List<_Span> passwords) {
  for (final (from, to, _) in passwords) {
    for (var i = from; i < to; i++) {
      final c = text.codeUnitAt(i);
      if (c == 0x26 || c == 0x3b || c == 0x3f || c == 0x23) {
        return true;
      }
    }
  }
  return false;
}

List<_Span> _pairSpans(
  String text,
  int from,
  List<String> names, {
  List<_Span> passwords = const [],
}) {
  final spans = <_Span>[];
  final password = passwords.iterator;
  var more = password.moveNext();
  bool separates(int i, {required bool inValue}) {
    final c = text.codeUnitAt(i);
    if (c != 0x26 && c != 0x23 && (inValue || (c != 0x3f && c != 0x3b))) {
      return false;
    }
    while (more && password.current.$2 <= i) {
      more = password.moveNext();
    }
    return !more || i < password.current.$1;
  }

  var pairStart = -1;
  for (var i = from; i <= text.length; i++) {
    if (i < text.length && !separates(i, inValue: false)) {
      continue;
    }
    if (pairStart >= 0) {
      final pair = text.substring(pairStart, i);
      final sensitive = _sensitivePair(pair, names);
      if (sensitive != null) {
        while (i < text.length && !separates(i, inValue: true)) {
          i++;
        }
        final (offset, shown) = sensitive;
        spans.add((pairStart + offset, i, shown));
      } else if (pair.contains('://')) {
        final offset = pairStart + pair.indexOf('=') + 1;
        for (final (start, end, shown) in _valueSpans(
          text.substring(offset, i),
        )) {
          spans.add((offset + start, offset + end, shown));
        }
      }
    } else if (i < text.length &&
        (text.codeUnitAt(i) == 0x26 || text.codeUnitAt(i) == 0x3b)) {
      continue; // the pairs begin at the first `?` or `#`
    }
    pairStart = i + 1;
  }
  return spans;
}

String redactUrlInText(String text, {List<String> names = sensitiveKeyNames}) {
  final out = StringBuffer();
  var start = 0;
  for (var i = 0; i <= text.length; i++) {
    if (i != text.length && !_isTextBoundary(text.codeUnitAt(i))) {
      continue;
    }
    final token = text.substring(start, i);
    out.write(_redactTextToken(token, names));
    if (i < text.length) {
      out.writeCharCode(text.codeUnitAt(i));
    }
    start = i + 1;
  }
  return out.toString();
}

String _redactTextToken(String token, List<String> names) {
  final starts = _urlStarts(token);
  if (starts.isEmpty) {
    return token;
  }
  final first = starts.first.$1;
  final passwords = _urlSpans(
    token,
    starts.first.$2,
    starts,
    loneUser: .authority,
  );
  return _replaceSpans(token, [
    ...passwords,
    ..._pairSpans(token, first, names),
    if (_holdSeparator(token, passwords))
      ..._pairSpans(token, first, names, passwords: passwords),
  ]);
}

bool _isLetter(int c) => (c | 0x20) >= 0x61 && (c | 0x20) <= 0x7a;

bool _isSchemeCharacter(int c) {
  final letter = (c | 0x20) >= 0x61 && (c | 0x20) <= 0x7a;
  return letter ||
      (c >= 0x30 && c <= 0x39) ||
      c == 0x2b ||
      c == 0x2d ||
      c == 0x2e;
}

bool _isTextBoundary(int c) =>
    c <= 0x20 || c == 0x22 || c == 0x7b || c == 0x7d || c == 0x3c || c == 0x3e;

(int, String)? _sensitivePair(String pair, List<String> names) {
  final equals = pair.indexOf('=');
  final raw = equals < 0 ? pair : pair.substring(0, equals);
  for (final skip in _brokenSkips(raw)) {
    final decoded = _decodedName(raw, skip);
    final inner = decoded.indexOf('=');
    if (inner > 0 && _isSensitiveUrlName(decoded.substring(0, inner), names)) {
      return (0, '${decoded.substring(0, inner)}=***');
    }
    if (equals >= 0 && _isSensitiveUrlName(decoded, names)) {
      return (equals + 1, '***');
    }
  }
  return null;
}

bool _isSensitiveUrlName(String name, List<String> names) {
  bool matches(String value) =>
      isSensitiveKeyName(value, names) ||
      _exactUrlKeyNames.contains(normalizeKeyName(value));
  if (matches(name)) {
    return true;
  }
  final open = name.indexOf('[');
  if (open < 0) {
    return false;
  }
  if (open > 0 && matches(name.substring(0, open))) {
    return true;
  }
  var last = -1;
  for (var i = open; i < name.length; i++) {
    final c = name.codeUnitAt(i);
    if (c == 0x5b) {
      last = i;
    } else if (c == 0x5d && last >= 0) {
      if (i > last + 1 && matches(name.substring(last + 1, i))) {
        return true;
      }
      last = -1;
    }
  }
  return false;
}

List<int> _brokenSkips(String raw) {
  for (var i = raw.indexOf('%'); i >= 0; i = raw.indexOf('%', i + 1)) {
    if (_isBrokenEscape(raw, i)) {
      return const [2, 1, 0];
    }
  }
  return const [2];
}

bool _isBrokenEscape(String raw, int i) =>
    !(i + 2 < raw.length &&
        _isHex(raw.codeUnitAt(i + 1)) &&
        _isHex(raw.codeUnitAt(i + 2)));

String _decodedName(String raw, int skip) {
  final out = StringBuffer();
  for (var i = 0; i < raw.length; i++) {
    var c = raw.codeUnitAt(i);
    if (c == 0x25) {
      if (_isBrokenEscape(raw, i)) {
        i += (raw.length - 1 - i).clamp(0, skip);
        continue;
      }
      c =
          _hexValue(raw.codeUnitAt(i + 1)) << 4 |
          _hexValue(raw.codeUnitAt(i + 2));
      i += 2;
    }
    if (_isNameCharacter(c)) {
      out.writeCharCode(c);
    }
  }
  return out.toString();
}

int _hexValue(int c) => c <= 0x39 ? c - 0x30 : (c | 0x20) - 0x57;

bool _isNameCharacter(int c) =>
    (c >= 0x30 && c <= 0x39) ||
    ((c | 0x20) >= 0x61 && (c | 0x20) <= 0x7a) ||
    c == 0x2d ||
    c == 0x5f ||
    c == 0x5b ||
    c == 0x5d ||
    c == 0x3d;

bool _isHex(int c) =>
    (c >= 0x30 && c <= 0x39) || ((c | 0x20) >= 0x61 && (c | 0x20) <= 0x66);

List<_Span> _valueSpans(String value) {
  final separator = value.indexOf('://');
  final start = separator > 0 && _isScheme(value, separator)
      ? separator + 3
      : (value.startsWith('//') ? 2 : 0);
  return _urlSpans(value, start, _urlStarts(value));
}
