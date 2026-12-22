/// [url] with the password in its user info masked as `***`, for error
/// messages and logs: `pgsql://app:***@db/shop`.
///
/// It does not need a valid URL, so it also works on the URL a parser has
/// just rejected. The authority starts after `scheme://` (a letter, then
/// letters, digits, `+`, `-`, `.`), after a leading `//`, or else at the
/// start of the text, and runs to the first `/`, `?` or `#`. In a text of
/// several URLs ([redactUrl], [redactUrlInText]) each URL ends where the
/// next `scheme://` starts, and nothing is read or masked past that end;
/// the one exception is a `scheme://` that starts exactly where this URL's
/// authority starts (`redis://se://PASS@h`), which is this URL's user info.
///
/// **The `@` that ends the user info** is the last `@` before the first
/// `/`, `?` or `#` after the first `@` the row admits; the masked span runs
/// from the first `:` the row names to it.
///
/// | Row | The URL | What is masked | Example |
/// | --- | --- | --- | --- |
/// | 1 | the authority holds an `@` | from its first `:` to its last `@` | `pgsql://u:p@ss@h/db` → `pgsql://u:***@h/db` |
/// | 2 | no `@` in the authority; a `:` followed by something other than a port (a password holding `/`, `?` or `#`) | from that `:`, admitting the first `@` of the URL | `pgsql://u:pa/ss@h/db` → `pgsql://u:***@h/db` |
/// | 3 | no `@`; a port, then `/` and one segment with an `@` after its first character and no `&`, `=` or `;` (a password of digits and one `/`) | from the `:`, admitting that `@` | `redis://my:1234/a@s@h/0` → `redis://my:***@h/0`; `https://h:8443/a@2x.png/app:s@f` → `https://h:***@2x.png/app:***@f` (the port goes too) |
/// | 4 | no `@`; a port, otherwise; also a web URL that ends with an image for a dense screen (`@2x.png`), which no host is called | nothing in the authority | `https://h:8080/p?email=a@b`, `https://h:8080/files/a@2x.png`, `https://h:8080/a@2x.png`, `https://h:443/@user` stay |
/// | 5 | every URL, after rows 1 to 4: its path, read from the end of the user info a row admitted, else from the end of the authority | admitting the first `@` of the path (before any `?` or `#`) whose segment holds a `:` and no `&`, `=` or `;`, from that segment's first `:` | `x://h/app:s@h1/p?email=a@b` → `x://h/app:***@h1/p?email=a@b`; `https://u:p@h:8443/x/app:s@f` → `https://u:***@h:8443/x/app:***@f`; `postgres//app:s@host` → `postgres//app:***@host` |
///
/// Promised whole: a URL without user info, with a user and no `:`, or
/// with an `@` only in its query or fragment (`?email=a@b`), in a path
/// segment without a `:` (`/files/a@2x.png`), or in a parameter
/// (`;contact=ops@example.com`). Masking more than the password
/// (`mailto:***@b`) is accepted; less is not.
///
/// With [loneUserIsPassword], user info without a `:` is masked whole,
/// for schemes such as `redis://secret@host` where it is the password. When
/// another `@` follows the host's port (`redis://secret@h:6379|to=a@b`), the
/// `:` separates a port or a password, and both readings are masked
/// (`redis://***@h:***@b`).
///
/// Known limits:
/// - A password that starts with digits and holds a `?`, a `#` or a second
///   `/` before its `@` (`redis://my:1234/a/b@h`, `pgsql://u:1234?b@h`) is
///   not masked. RFC 3986 allows none of `/`, `?`, `#` and `@` raw in user
///   info (§3.2.1: `userinfo = *( unreserved / pct-encoded / sub-delims /
///   ":" )`) and ends the authority at the first `/`, `?` or `#` (§3.2), so
///   such a URL is a host and a port with an `@` in its path, query or
///   fragment, the same text as `https://h:8080/files/a@2x.png`, which
///   stays. Percent-encode such a password (`1234%2Fa%2Fb`), as the RFC
///   requires.
/// - A host and port with no path, then `;name=value@…`
///   (`https://h:8080;contact=ops@example.com`): the authority runs to the
///   first `/`, `?` or `#`, so this is user info `h` with the password
///   `8080;contact=ops`, and it is masked.
/// - A password holding `scheme://` anywhere but at its start
///   (`redis://u:a/https://b@h`): the URL ends where that `scheme://`
///   starts, so the password is cut there and not masked past it.
/// - In the path (row 5): a password holding `=`, `&` or `;` reads as a
///   parameter (`/app:c2VjcmV0PT0=@files`), and one holding `/` ends its
///   segment there (`/app:pa/ss@files`), so neither is masked; only the
///   first `name:password@` segment is masked (`/a:***@c/app:s@files`).
/// - A password holding `@` before a `/` or `?` (`pgsql://u:p@ss/s@h/db`):
///   the user info ends at the last `@` of the authority, so only `p` is
///   masked; the text is the same as `https://u:p@h/files/a@2x.png`.
/// - A password of digits whose segment starts with `@` or holds `&`, `=`
///   or `;` (`redis://my:1234/@s@h/0`, `redis://my:1234/a;s@h/0`): row 3
///   reads none of them, and row 5 needs a `:`, so it is not masked.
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

/// Whether [c] is `/`, `?` or `#`, which end an authority (RFC 3986 §3.2).
bool _endsAuthority(int c) => c == 0x2f || c == 0x3f || c == 0x23;

/// Whether [c] makes a path segment a parameter rather than user info:
/// `&`, `=` or `;` (`;contact=ops@example.com`, `?email=a@b`).
bool _isParameterCharacter(int c) => c == 0x26 || c == 0x3d || c == 0x3b;

/// Where the user info whose first `@` is at [at] ends: the last `@`
/// before the first `/`, `?` or `#` after [at], within `url[at, limit)`.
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

/// A part of a text to replace: where it starts, where it ends, and what is
/// shown instead.
typedef _Span = (int, int, String);

/// What becomes of user info without a `:`. Free-form text masks it in the
/// [authority] only, and [nested] in a query it may end where the next pair
/// begins ([_nestedUserEnd]). A known password-only DSN ([password]) also
/// admits an unescaped delimiter before the `@`.
enum _LoneUser { keep, authority, nested, password }

/// The spans of [url] that [redactUrlPassword] masks for the URL whose
/// authority starts at [start] and which ends at [limit] (where the next
/// URL of a text starts), added to [spans]: the user info a row of
/// [redactUrlPassword]'s table admits, then a `name:password@` segment of
/// the path after it (row 5), whatever the authority holds. No scan and no
/// span runs past [limit], so the URLs of one text are read in one pass,
/// and one URL's span never takes text of another.
void _passwordSpans(
  String url,
  int start,
  int limit,
  List<_Span> spans, {
  required _LoneUser loneUser,
  List<String> secretPaths = const [],
  bool inQuery = false,
}) {
  // The authority runs to the first `/`, `?` or `#` (RFC 3986 §3.2).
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
    // The host after the user info a row admits, then the path.
    path = user.$2;
    while (path < limit && !_endsAuthority(url.codeUnitAt(path))) {
      path++;
    }
  }
  final segment = _pathSegmentSpan(url, path, limit);
  if (segment != null) {
    spans.add((segment.$1, segment.$2, '***'));
  }
  if (secretPaths.isNotEmpty) {
    // The host stands after the user info, masked or not. User info that
    // runs past the authority may be a port and a path instead: both read.
    final at = _lastIn(url, 0x40, start, end);
    for (final (host, path) in [
      (at < 0 ? start : at + 1, end),
      if (user != null && user.$2 >= end) (user.$2 + 1, path),
    ]) {
      final secret = _secretPathSpan(
        url,
        host,
        path,
        limit,
        secretPaths,
        inQuery: inQuery,
      );
      if (secret != null) {
        spans.add((secret.$1, secret.$2, '***'));
      }
    }
  }
}

/// What follows the known part of a path of [secretPaths] in the URL whose
/// host starts at [host] and whose path starts at [path], up to its `?` or
/// `#`, or null. [inQuery] says that the URL is nested in a query, where an
/// `&` ends it too.
(int, int)? _secretPathSpan(
  String url,
  int host,
  int path,
  int limit,
  List<String> secretPaths, {
  required bool inQuery,
}) {
  if (path >= limit || url.codeUnitAt(path) != 0x2f) {
    return null;
  }
  final port = _firstIn(url, 0x3a, host, path);
  var name = _percentDecoded(url.substring(host, port < 0 ? path : port))
      .toLowerCase();
  if (name.endsWith('.')) {
    name = name.substring(0, name.length - 1);
  }
  for (final entry in secretPaths) {
    final slash = entry.indexOf('/');
    final known = (slash < 0 ? entry : entry.substring(0, slash)).toLowerCase();
    if (name != known && !name.endsWith('.$known')) {
      continue;
    }
    final from = _afterPrefix(
      url,
      path,
      limit,
      slash < 0 ? '/' : entry.substring(slash).toLowerCase(),
    );
    if (from < 0) {
      continue;
    }
    var end = from;
    while (end < limit) {
      final c = url.codeUnitAt(end);
      if (c == 0x3f || c == 0x23 || (inQuery && c == 0x26)) {
        break;
      }
      end++;
    }
    if (end > from) {
      return (from, end);
    }
  }
  return null;
}

/// Where the path of [url] at [from] goes on after [prefix], or -1 when it
/// does not start with it. A `*` of [prefix] is one segment, a `/` one or
/// more, and the letters compare percent-decoded, whatever their case.
int _afterPrefix(String url, int from, int limit, String prefix) {
  var i = from;
  for (var p = 0; p < prefix.length; p++) {
    final want = prefix.codeUnitAt(p);
    final start = i;
    if (want == 0x2f || want == 0x2a) {
      while (i < limit &&
          !(url.codeUnitAt(i) == 0x3f || url.codeUnitAt(i) == 0x23) &&
          (url.codeUnitAt(i) == 0x2f) == (want == 0x2f)) {
        i++;
      }
      if (i == start) {
        return -1;
      }
      continue;
    }
    if (i >= limit) {
      return -1;
    }
    var c = url.codeUnitAt(i++);
    if (c == 0x25 && i + 1 < limit && !_isBrokenEscape(url, i - 1)) {
      c = _hexValue(url.codeUnitAt(i)) << 4 | _hexValue(url.codeUnitAt(i + 1));
      i += 2;
    }
    if ((_isLetter(c) ? c | 0x20 : c) != want) {
      return -1;
    }
  }
  return i;
}

/// The user info span rows 1 to 4 of [redactUrlPassword]'s table admit in
/// the URL whose authority is `url[start, end)`, or null.
(int, int)? _userInfoSpan(String url, int start, int end, int limit) {
  // Row 1: user info in the authority, up to its last `@`.
  final at = _lastIn(url, 0x40, start, end);
  if (at >= 0) {
    final colon = _firstIn(url, 0x3a, start, at);
    return colon >= 0 ? (colon + 1, at) : null;
  }
  final colon = _authorityColon(url, start, end);
  if (colon >= 0) {
    if (!_isPort(url, colon + 1, end)) {
      // Row 2: a `:` that is not a port's, a password holding `/`, `?` or
      // `#`: up to the first `@` of this URL.
      final first = _firstIn(url, 0x40, end, limit);
      return first < 0 ? null : (colon + 1, _userInfoEnd(url, first, limit));
    }
    // Row 3: a port, then one path segment that holds an `@` after its
    // first character and no `&`, `=` or `;`.
    if (end < limit && url.codeUnitAt(end) == 0x2f) {
      for (var i = end + 1; i < limit; i++) {
        final c = url.codeUnitAt(i);
        if (_endsAuthority(c) || _isParameterCharacter(c)) {
          break;
        }
        if (c == 0x40) {
          if (i == end + 1 ||
              (end - colon <= 6 && _isScaledImage(url, start, i, limit))) {
            break;
          }
          return (colon + 1, _userInfoEnd(url, i, limit));
        }
      }
    }
    // Row 4: a port otherwise.
    return null;
  }
  return null;
}

/// Whether the `@` at [at] is that of an image for a dense screen
/// (`https://cdn:8443/logo@2x.png`), with which the path of a web URL ends.
/// It cannot be the end of a password: the host would be `2x.png`, and no
/// top-level domain is called `png`. Another `@` later in the URL leaves
/// the doubt, and the mask.
bool _isScaledImage(String url, int start, int at, int limit) {
  if (start < 3 || !url.startsWith('://', start - 3)) {
    return false;
  }
  var end = at;
  while (end < limit && !_endsAuthority(url.codeUnitAt(end))) {
    end++;
  }
  return (end == limit || url.codeUnitAt(end) != 0x2f) &&
      end - at <= 9 &&
      _scaledImage.hasMatch(url.substring(at, end)) &&
      _firstIn(url, 0x40, end, limit) < 0 &&
      _isWebScheme(url, start);
}

final _scaledImage = RegExp(
  r'^@[1-9]x\.(?:png|jpe?g|gif|webp|avif|svg)$',
  caseSensitive: false,
);

/// The user info without a `:` of the URL whose authority is
/// `url[start, end)`, or null: it is masked whole unless [loneUser] keeps
/// it.
///
/// It ends at the last `@` before the first `:`. When another `@` follows
/// that `:`, both readings are masked: `redis://secret@cache:6379|to=a@b`
/// is a lone user and a port, or a user `secret@cache` and its password.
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
      // An IPv6 literal, matched or not, is a host, never a lone user.
      (start < end && url.codeUnitAt(start) == 0x5b)) {
    return null;
  }
  final first = _firstIn(url, 0x40, end, limit);
  return first < 0 ? null : (start, _userInfoEnd(url, first, limit));
}

/// The `@` that ends a lone user in the authority `url[start, end)` of a
/// URL nested in a query, or -1. [last] is the authority's last `@`, with no
/// `:` before it.
///
/// It is [last], unless an `&` or `;` before it begins the next pair of the
/// query (`https://b&email=a@b.com`): then only what stands before that
/// pair is user info. `name=value@host` reads both ways, and is a pair only
/// after a web URL, and only when neither a port nor a path follows the
/// host ([_portOrPathFollows]): a DSN (`redis://pa&x=secret@cache`) or `…@cache:6379` is user info.
int _nestedUserEnd(String url, int start, int last, int end) {
  if (!_isWebScheme(url, start) || _portOrPathFollows(url, last + 1, end)) {
    return last;
  }
  // The `&` or `;` read last, whether an `=` followed it, and whether more
  // than another `=` (the padding of Base64) followed that.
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

/// Whether the scheme before the authority at [start] is of the web, whose
/// URLs are what a redirect parameter holds. It is read whole, as
/// [_urlStarts] does: `git+https` is another scheme.
bool _isWebScheme(String url, int start) {
  final from = _schemeStart(url, start - 3);
  return const {
    'http',
    'https',
    'ws',
    'wss',
  }.contains(url.substring(from, start - 3).toLowerCase());
}

/// Whether the host at [from] is followed by `:` and a digit, or by the `/`
/// of a path, which ends the authority at [end]; or is an IPv6 literal,
/// which no e-mail address in a pair has.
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

/// Whether `%3D`, an encoded `=`, is at [i].
bool _isEncodedEquals(String url, int i) =>
    url.startsWith('%3D', i) || url.startsWith('%3d', i);

/// Row 5 of [redactUrlPassword]'s table: the first `@` of the path from [from]
/// (before any `?` or `#`) whose segment holds a `:` and no `&`, `=` or
/// `;`, from that segment's first `:`. One pass over the path.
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

/// The first [c] in `url[from, to)`, or -1.
int _firstIn(String url, int c, int from, int to) {
  for (var i = from; i < to; i++) {
    if (url.codeUnitAt(i) == c) {
      return i;
    }
  }
  return -1;
}

/// The last [c] in `url[from, to)`, or -1.
int _lastIn(String url, int c, int from, int to) {
  for (var i = to - 1; i >= from; i--) {
    if (url.codeUnitAt(i) == c) {
      return i;
    }
  }
  return -1;
}

/// The `:` separating user info or a port in `url[start, end)`, or -1.
/// Colons inside an IPv6 literal are skipped.
int _authorityColon(String url, int start, int end) {
  if (start < end && url.codeUnitAt(start) == 0x5b) {
    final close = _firstIn(url, 0x5d, start + 1, end);
    return close < 0 ? -1 : _firstIn(url, 0x3a, close + 1, end);
  }
  return _firstIn(url, 0x3a, start, end);
}

/// Whether `url[from, to)` is a port: one or more digits.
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

/// Whether `url[0, end)` is a URL scheme (RFC 3986 §3.1): a letter, then
/// letters, digits, `+`, `-` or `.`.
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

/// Names whose values logs, error messages and URLs never show: a name
/// matches when, in lower case without `-` and `_` ([normalizeKeyName]),
/// it contains one of these the same way (`X-API-KEY`, `api_key` and
/// `apiKey` are one name) — BLUEPRINT_V2 §7.6.5. The logger's default
/// `LOG_REDACT` list and [redactUrl] both use it.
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
  // Pusher's auth_signature, AWS's X-Amz-Signature: a signed request
  // replayed within its window.
  'signature',
];

/// [key] in lower case without `-` and `_`, as [sensitiveKeyNames] are
/// compared.
String normalizeKeyName(String key) =>
    key.toLowerCase().replaceAll('-', '').replaceAll('_', '');

/// Whether [key] names a value to hide: its [normalizeKeyName] contains
/// one of [names], compared the same way.
bool isSensitiveKeyName(String key, [List<String> names = sensitiveKeyNames]) {
  final normalized = normalizeKeyName(key);
  return names.any((name) => normalized.contains(normalizeKeyName(name)));
}

/// Names masked in a URL only when they match whole (after
/// [normalizeKeyName]), not as part of a longer name: a SAS `sig`, an API
/// `key`, an OAuth `code`, `auth`, `pass`. `design=` and `keyword=` stay.
const Set<String> _exactUrlKeyNames = {'sig', 'key', 'code', 'auth', 'pass'};

/// Web addresses whose path is the secret, for [redactUrl] and
/// [redactUrlInText]: incoming webhooks of Slack and Discord, and the API of
/// a Telegram bot. What follows the entry in the path is shown as `***`.
///
/// An entry is a host, which stands for its subdomains and every port too,
/// and the start of a path, in which a `*` is one segment
/// (`chat.example.com/hooks/*/`); a host alone masks its whole path. An
/// application passes `[...secretUrlPaths, 'chat.example.com/hooks/']`.
///
/// An entry in another form, which would never match, is refused with an
/// [ArgumentError]: one with a scheme, user info, a port, a `?`, a `#`, a
/// percent-encoded or non-ASCII character, an empty segment, or a `*` that no
/// `/` follows.
const List<String> secretUrlPaths = <String>[
  'hooks.slack.com/',
  'hooks.slack-gov.com/',
  'discord.com/api/webhooks/',
  'discord.com/api/*/webhooks/',
  'discordapp.com/api/webhooks/',
  'discordapp.com/api/*/webhooks/',
  'api.telegram.org/bot',
  'api.telegram.org/file/bot',
];

/// [url] for messages and logs: the password in its user info masked
/// ([redactUrlPassword]), and the value of every `name=value` pair whose
/// name is sensitive replaced by `***`; other pairs stay
/// (`?token=***&page=2`).
///
/// - Every later `scheme://` in [url] starts a URL nested in it, in its
///   path or query (`https://proxy/r/https://u:***@h/x`), whose password
///   is masked as well ([loneUserIsPassword] applies to [url]'s own user
///   info only).
/// - Pairs are everything after the first `?` or `#`, split at every `?`,
///   `&`, `;` and `#`, so the query of a URL nested in a value
///   (`?next=https://other/cb?token=…`) and a fragment of pairs (an OAuth
///   implicit-flow redirect, `#access_token=…`) are read too; a value
///   holding `://` has its own user info masked. A sensitive value runs on
///   to the next `&` or `#`, as `Uri.queryParameters` reads it, so
///   `?token=abc;s` and `?token=abc?s` are masked whole.
/// - An `&` or `;` in the user info of a nested URL may be part of a password
///   or begin the next pair (`?next=https://b:443&password=u@secret`). What
///   either reading takes for a secret is masked: here `https://b:***`, the
///   name `password` with it. So `?next=https://b:443&email=a@b.com`, a port
///   without a path and then an `@`, is masked up to that `@`.
/// - A name is sensitive when it contains one of [names]
///   ([isSensitiveKeyName]) or is one of `sig`, `key`, `code`, `auth`,
///   `pass` whole; so does a bracketed name's base or the name in any of
///   its brackets (`key[]`, `sig[0]`, `key[name]`, `user[key][name]`),
///   but not text after a `]` (`product[id]code`). It is compared percent-decoded (a broken `%XX` dropped
///   first) and without control characters, punctuation or characters
///   outside ASCII, so `t%00oken` and `tok%ZZen` read as `token` and
///   `café_token` as `caf_token`; a pair without a raw `=` is decoded
///   first (`token%3Dvalue`).
///   No name makes it throw.
///   An encoded `=` inside a name is dropped too (`passwo%3Drd=…`).
/// - A nested URL is masked percent-encoded as well, in a value or in a
///   path segment: one that decodes to a URL, or to a path
///   (`%2Freset%3Ftoken%3D…`), in which something is masked is shown as
///   `***` whole (`?next=https%3A%2F%2Fu%3Ap%40h` → `?next=***`), and stays
///   as it is otherwise. It is decoded once, and once more for a value
///   encoded twice.
/// - The part of the path that is the secret of a webhook is masked for the
///   addresses of [secretPaths] ([secretUrlPaths]:
///   `https://hooks.slack.com/***`), nested ones too. An entry of another
///   form is refused with an [ArgumentError].
/// - Masking the result again changes nothing: a mask can change how the
///   rest reads, so the text is read again until nothing changes, at most
///   four times, which keeps the time linear. Only a contrived text, whose
///   URLs hide each other in a chain (`?pa://ss:@et=@et=://@et=://@…`), needs
///   more: there a value can stay readable that a second call masks.
/// - Known limits: a name encoded twice (`%2574oken`) is not recognised,
///   as a server does not read it as `token` either; a fragment without
///   `=` is left alone. A nested URL encoded three times is not read, nor
///   is an encoded value that is no URL or path (`%7B%22token%22…`), a path
///   without a `/` first included (`?next=reset%3Ftoken%3D…`), nor a
///   password cut by a raw `&` in an encoded URL. Matrix parameters
///   before the first query or fragment marker are outside pair scanning.
///   A name with a broken `%XX` is read with every broken `%` dropped
///   alone, then each with one character after it, then each with two,
///   so a name needing different counts (`to%Zke%n`) is not recognised.
///   The limits of [redactUrlPassword] apply to the user info and path.
///
/// Time linear in the text; like [redactUrlPassword], it needs no valid
/// URL and throws on none.
String redactUrl(
  String url, {
  bool loneUserIsPassword = false,
  List<String> names = sensitiveKeyNames,
  List<String> secretPaths = secretUrlPaths,
}) {
  final rules = (
    names: _normalizedNames(names),
    secretPaths: _checkedPaths(secretPaths),
    inText: false,
  );
  return _settled(
    url,
    (url) => _redactWhole(
      url,
      rules,
      loneUser: loneUserIsPassword ? .password : .keep,
    ),
  );
}

/// [names] as [isSensitiveKeyName] compares them: once for a text, not once
/// for each pair in it.
List<String> _normalizedNames(List<String> names) =>
    identical(names, sensitiveKeyNames)
    ? _normalizedDefaults
    : [for (final name in names) normalizeKeyName(name)];

final List<String> _normalizedDefaults = [
  for (final name in sensitiveKeyNames) normalizeKeyName(name),
];

/// [paths], each in the form [secretUrlPaths] documents: an entry that never
/// matches would leave its secret readable without a sign.
List<String> _checkedPaths(List<String> paths) {
  if (!identical(paths, secretUrlPaths)) {
    for (var i = 0; i < paths.length; i++) {
      if (!_secretPathForm.hasMatch(paths[i])) {
        // Without the entry itself: it may be a URL with its secret.
        throw ArgumentError(
          'entry $i must be a host and the start of a path, as in '
              "'chat.example.com/hooks/' or 'chat.example.com/hooks/*/': no "
              'scheme, port, query or percent-encoding',
          'secretPaths',
        );
      }
    }
  }
  return paths;
}

/// A host, then segments of ASCII characters without `?`, `#` and `%`, in
/// which a `*` stands only before a `/`.
final _secretPathForm = RegExp(
  r'^[a-z0-9_-]+(?:\.[a-z0-9_-]+)*'
  r'(?:/(?:[ -"$&-)+-.0->@-~]|\*(?=/))+)*/?$',
  caseSensitive: false,
);

/// What the caller of [redactUrl] or [redactUrlInText] asked to mask, its
/// names normalized, and which of the two it called.
typedef _Rules = ({List<String> names, List<String> secretPaths, bool inText});

/// How many times a value is percent-decoded to find a nested URL.
const _decodings = 2;

/// [url], one URL from its start, masked as [redactUrl] says.
String _redactWhole(
  String url,
  _Rules rules, {
  required _LoneUser loneUser,
  int decodings = _decodings,
}) {
  final separator = url.indexOf('://');
  final start = separator > 0 && _isScheme(url, separator)
      ? separator + 3
      : (url.startsWith('//') ? 2 : 0);
  return _redactUrls(
    url,
    0,
    start,
    _urlStarts(url),
    rules,
    loneUser: loneUser,
    decodings: decodings,
  );
}

/// [text] with the URL whose authority starts at [start], those of [starts]
/// after it, and the pairs after the first `?` or `#` from [from] masked;
/// then what is still percent-encoded in it ([_redactEncoded]).
String _redactUrls(
  String text,
  int from,
  int start,
  List<(int, int)> starts,
  _Rules rules, {
  required _LoneUser loneUser,
  required int decodings,
}) {
  final passwords = _urlSpans(
    text,
    start,
    starts,
    loneUser: loneUser,
    secretPaths: rules.secretPaths,
  );
  final masked = _replaceSpans(text, [
    ...passwords,
    ..._pairSpans(text, from, rules.names),
    if (_holdSeparator(text, passwords))
      ..._pairSpans(text, from, rules.names, passwords: passwords),
  ]);
  // Every span lies after [start], so it is the same place in [masked].
  return _redactEncoded(masked, start, rules, decodings);
}

/// [text], masked already, with each path segment and each value of a pair
/// after [start] that hides a secret once decoded ([_hidesSecret]) shown as
/// `***`. Such a value runs to the next `&` or `#`, as a sensitive one does.
///
/// It reads the masked text: `?next=pgsql://u:***@h/db` keeps its host when
/// only the password in it was encoded.
String _redactEncoded(String text, int start, _Rules rules, int decodings) {
  if (decodings == 0 || !text.contains('%', start)) {
    return text;
  }
  bool hides(int from, int to) =>
      _hidesSecret(text.substring(from, to), rules, decodings);
  final spans = <_Span>[];
  // The path, segment by segment.
  var i = start;
  while (i < text.length && !_endsAuthority(text.codeUnitAt(i))) {
    i++;
  }
  while (i < text.length && text.codeUnitAt(i) == 0x2f) {
    final segment = ++i;
    while (i < text.length && !_endsAuthority(text.codeUnitAt(i))) {
      i++;
    }
    if (hides(segment, i)) {
      spans.add((segment, i, '***'));
    }
  }
  // The query and the fragment. A `;` or `?` may begin a pair or be part of
  // a value, so what they separate is read alone, then together.
  while (i < text.length) {
    final first = ++i;
    var piece = first;
    var hidden = -1;
    while (true) {
      final c = i < text.length ? text.codeUnitAt(i) : 0x26;
      final ends = c == 0x26 || c == 0x23;
      if (ends || c == 0x3b || c == 0x3f) {
        if (hidden < 0) {
          hidden = _hiddenFrom(text, piece, i, hides);
        }
        if (ends) {
          break;
        }
        piece = i + 1;
      }
      i++;
    }
    if (hidden < 0 && piece > first) {
      hidden = _hiddenFrom(text, first, i, hides);
    }
    if (hidden >= 0) {
      spans.add((hidden, i, '***'));
    }
  }
  return _replaceSpans(text, spans);
}

/// Where the part of the pair `text[from, to)` that [hides] a secret starts:
/// its value, or the whole pair when an `=` of the nested URL was left raw
/// and what is before it looks like a name; or -1.
int _hiddenFrom(
  String text,
  int from,
  int to,
  bool Function(int from, int to) hides,
) {
  final equals = _firstIn(text, 0x3d, from, to);
  if (equals < 0) {
    return hides(from, to) ? from : -1;
  }
  if (hides(equals + 1, to)) {
    return equals + 1;
  }
  final encoded = _firstIn(text, 0x25, from, equals) >= 0;
  return encoded && hides(from, to) ? from : -1;
}

/// Whether [value], percent-decoded up to [decodings] times, is a URL or
/// holds one (or is a path: `/reset?token=…`) in which something is masked.
/// Each decoding reads the value a fixed number of times.
bool _hidesSecret(String value, _Rules rules, int decodings) {
  var decoded = value;
  for (var left = decodings - 1; left >= 0; left--) {
    final next = _percentDecoded(decoded);
    if (next == decoded) {
      return false;
    }
    decoded = next;
    final path = decoded.startsWith('/');
    if (!path && !decoded.contains('://')) {
      continue;
    }
    final masked = rules.inText && !path
        ? _redactTextToken(decoded, rules, decodings: left)
        : _redactWhole(
            decoded,
            rules,
            loneUser: rules.inText ? .authority : .keep,
            decodings: left,
          );
    if (masked != decoded) {
      return true;
    }
  }
  return false;
}

/// [text] with each `%XX` as the character of that one byte, which keeps
/// everything the redactor reads (ASCII); a broken one stays, so it never
/// throws.
String _percentDecoded(String text) {
  var percent = text.indexOf('%');
  if (percent < 0) {
    return text;
  }
  final out = StringBuffer();
  var copied = 0;
  while (percent >= 0) {
    if (_isBrokenEscape(text, percent)) {
      percent = text.indexOf('%', percent + 1);
      continue;
    }
    out
      ..write(text.substring(copied, percent))
      ..writeCharCode(
        _hexValue(text.codeUnitAt(percent + 1)) << 4 |
            _hexValue(text.codeUnitAt(percent + 2)),
      );
    copied = percent + 3;
    percent = text.indexOf('%', copied);
  }
  out.write(text.substring(copied));
  return out.toString();
}

/// Where the scheme that ends at [separator] starts: the first letter among
/// the scheme characters before it, or [separator] when there is none.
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

/// Each `scheme://` in [text]: where its scheme starts (the scheme
/// characters before `://`, from the first letter among them, so
/// `x=1pgsql://` starts at `pgsql`) and where its authority starts.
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

/// The spans of [text] that hold the password of the URL whose authority
/// starts at [start] and of every URL in [starts] after it, each read up to
/// the next one. A `scheme://` that starts exactly where a URL's authority
/// starts (`redis://se://PASS@h`) is that URL's user info, not a URL of
/// its own: the URL is read on past it. [_LoneUser.password] applies to
/// the URL at [start] only. [_LoneUser.authority] applies to every URL of
/// free-form text, as [_LoneUser.nested] after its first `?` or `#` that is
/// in no password (`pgsql://u:p?q@h`). Time linear in [text].
List<_Span> _urlSpans(
  String text,
  int start,
  List<(int, int)> starts, {
  _LoneUser loneUser = .keep,
  List<String> secretPaths = const [],
}) {
  final (authorities, limits) = _urls(text, start, starts);
  final query = secretPaths.isEmpty ? -1 : _queryStart(text, 0, text.length);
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
      secretPaths: secretPaths,
      inQuery: query >= 0 && query < authorities[i],
    );
    if (loneUser == .authority && !inQuery) {
      // What this URL has outside its passwords, whose spans are in order.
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

/// The URLs of [text], the first with its authority at [start], the others
/// of [starts] after it: where each authority starts, and where each URL
/// ends, at the scheme of the next one that does not start at its own
/// authority.
(List<int>, List<int>) _urls(String text, int start, List<(int, int)> starts) {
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
  return (authorities, limits);
}

/// [text] with each of [spans] replaced. Spans that overlap or touch are
/// one, shown as `***` unless they agree on another text: the name of
/// `token=***` may be part of a password in the other reading.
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

/// Where the first `?` or `#` of `text[from, to)` is, or -1.
int _queryStart(String text, int from, int to) {
  for (var i = from; i < to; i++) {
    final c = text.codeUnitAt(i);
    if (c == 0x3f || c == 0x23) {
      return i;
    }
  }
  return -1;
}

/// Whether one of [passwords] holds a separator of pairs. Without one, both
/// readings of [_pairSpans] are the same.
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

/// The value of every sensitive pair after the first `?` or `#` of [text]
/// from [from], and the passwords of the URLs in the other values
/// ([redactUrl]).
///
/// The pairs are read twice, and what either reading takes for a secret is
/// masked. In `?next=https://b:443&password=user@secret` the `&` may be part
/// of a password (`443&password=user`) or begin the next pair, whose value
/// is `user@secret`: that is found in the text as it was written. In
/// `?dsn=redis://u:pa&ss@h/0` the value goes on after the password: that is
/// found with [passwords], the spans of [_urlSpans], in which nothing
/// separates pairs.
List<_Span> _pairSpans(
  String text,
  int from,
  List<String> names, {
  List<_Span> passwords = const [],
}) {
  final spans = <_Span>[];
  final password = passwords.iterator;
  var more = password.moveNext();
  // Whether [i], which only grows, is a separator outside the passwords.
  bool separates(int i, {required bool inValue}) {
    final c = text.codeUnitAt(i);
    // A sensitive value runs on to the next `&` or `#`, as
    // `Uri.queryParameters` reads it: a `;` or `?` is part of it.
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

/// Masks every URL in free-form [text] as [redactUrl] does, also masking
/// user info without a colon. It may be a password (`redis://secret@host`).
/// That holds for a URL nested in a query or fragment too, where an `&` or
/// `;` may be part of it or begin the next pair: `redis://pa&x=secret@host`
/// is masked, and so is `https://…@host` with a port or a path after the
/// host. Without either, `https://b&x=a@host` is a web URL and a pair
/// (`&email=a@b.com`), and stays.
///
/// The text is cut into tokens at whitespace, `"`, braces and angle
/// brackets. `'`, `(` and `)` are valid raw in user info and query values
/// (RFC 3986 sub-delims), so they do not cut a token: in prose, a closing
/// `)` or `'` right after a sensitive value is masked with it
/// (`(…?token=***`). In a token, every `scheme://` starts a URL whatever
/// comes before it (`a=pgsql://…;b=redis://…`, `…|…`, a URL nested in a
/// query): its password is masked as [redactUrlPassword] does, within that
/// URL, which ends where the next `scheme://` starts. Then the pairs of the
/// token after its first `?` or `#` are masked as in [redactUrl]. Text
/// before the first URL stays, and so does every URL without credentials.
///
/// A password with a space, which no URL holds but a connection string
/// typed by hand can, is masked for every scheme that is not of the web: up
/// to the first `@` in the rest of the line, before the next `scheme://`
/// (`postgres://app:correct horse@db/shop` → `postgres://app:***@db/shop`).
/// A log line can also name a server and then somebody's address
/// (`redis://cache:6379 refused, ask ops@example.com`), so it stays whole
/// unless all of these hold:
/// - a port, a path or a query follows the host after the `@`; or the
///   password holds a single space, and that host is a name without a dot
///   (`…horse@db`) or an IP address;
/// - no punctuation (`.,;:!?`, a bracket, a quote, `*`, `_`, a dash) stands
///   beside a space of the password, as in a sentence;
/// - the password does not start with `/`, `?`, `#`, `\`, `$`, a space, or
///   digits with anything but a letter after them, which are a port;
/// - none of `"`, `{`, `}`, `<` and `>`, which cut a text too, stands in it,
///   and no space before the `@`.
///
/// So a line with a word after the `:` instead of a port, and then
/// `user@machine:port`, loses what is between them (`redis://host:port failed
/// for app@db:22`), and so does `docker://nginx:latest root@node1`.
///
/// Known limits, besides those of [redactUrl]: a password with a space that
/// one of these rules leaves out (`pgsql://u:1234 x@h/db`,
/// `pgsql://u:1,a b@h/db`, `pgsql://u:one, two@h/db`,
/// `pgsql://u:one two@db.example.com`), that a list of hosts without ports
/// follows (`mongodb://u:a b c@h1,h2/db`) or that has an `@` before the space
/// (`pgsql://u:p@x y@h`), a user without a password that holds a space, and
/// a password with a space in a web URL are not masked past the space.
/// Matrix parameters before a query and text without a scheme remain
/// outside the redactor's contract.
///
/// Time linear in the text.
String redactUrlInText(
  String text, {
  List<String> names = sensitiveKeyNames,
  List<String> secretPaths = secretUrlPaths,
}) {
  final rules = (
    names: _normalizedNames(names),
    secretPaths: _checkedPaths(secretPaths),
    inText: true,
  );
  return _settled(text, (text) => _redactText(text, rules));
}

/// [text] masked by [redact] until that changes nothing, so that a line
/// masked twice (in a message, then in the log) stays the same: a mask can
/// change how the rest reads, as when it takes the `://` or the `?` that
/// ended a URL. Two rounds are enough for all but contrived texts. In those
/// each mask can uncover one more, so without the bound the time would be
/// quadratic: the limit [redactUrl] documents.
String _settled(String text, String Function(String text) redact) {
  var masked = text;
  for (var round = 0; round < 4; round++) {
    final next = redact(masked);
    if (next == masked) {
      break;
    }
    masked = next;
  }
  return masked;
}

/// One round of [redactUrlInText].
String _redactText(String text, _Rules rules) {
  final passwords = _spacedPasswords(text);
  if (passwords.isEmpty) {
    return _redactTokens(text, rules);
  }
  // What follows such a password is read as a token of its own, as without
  // it, then together with what comes before: the rest of the URL may hold
  // more (`…horse@db/shop?password=…`).
  final out = StringBuffer();
  var from = 0;
  for (final (start, at) in passwords) {
    out.write(_redactTokens('${text.substring(from, start)}***@', rules));
    from = at + 1;
  }
  out.write(_redactTokens(text.substring(from), rules));
  return _redactTokens(out.toString(), rules);
}

String _redactTokens(String text, _Rules rules) {
  final out = StringBuffer();
  var start = 0;
  for (var i = 0; i <= text.length; i++) {
    if (i != text.length && !_isTextBoundary(text.codeUnitAt(i))) {
      continue;
    }
    final token = text.substring(start, i);
    out.write(_redactTextToken(token, rules));
    if (i < text.length) {
      out.writeCharCode(text.codeUnitAt(i));
    }
    start = i + 1;
  }
  return out.toString();
}

String _redactTextToken(
  String token,
  _Rules rules, {
  int decodings = _decodings,
}) {
  final starts = _urlStarts(token);
  if (starts.isEmpty) {
    return token;
  }
  // Text before the first URL stays; every span lies after it.
  final (scheme, authority) = starts.first;
  return _redactUrls(
    token,
    scheme,
    authority,
    starts,
    rules,
    loneUser: .authority,
    decodings: decodings,
  );
}

/// The password of every URL of [text] that a space cuts before its `@`
/// (`postgres://app:correct horse@db/shop`): where it starts, and its `@`,
/// the first one in the rest of the line, before the next `scheme://`.
///
/// Such a text can also be a sentence that names a server and then somebody's
/// address, so only what reads as a password is one: the URL is not of the
/// web, its `:` is not a port's ([_isPortInProse]), no sentence stands in it
/// ([_isPhraseEnd]), and a server follows it ([_serverFollows]). Each URL is
/// read up to the next one, so the time is linear.
List<(int, int)> _spacedPasswords(String text) {
  final starts = _urlStarts(text);
  if (starts.isEmpty) {
    return const [];
  }
  final (authorities, limits) = _urls(text, starts.first.$2, starts);
  final spans = <(int, int)>[];
  for (var i = 0; i < authorities.length; i++) {
    final start = authorities[i];
    final limit = limits[i];
    var token = start;
    while (token < limit && !_isTextBoundary(text.codeUnitAt(token))) {
      token++;
    }
    if (token == limit ||
        !_isSpaceInLine(text.codeUnitAt(token)) ||
        _firstIn(text, 0x40, start, token) >= 0 ||
        _isWebScheme(text, start)) {
      continue;
    }
    var end = start;
    while (end < token && !_endsAuthority(text.codeUnitAt(end))) {
      end++;
    }
    final colon = _authorityColon(text, start, end);
    if (colon < 0 || _isPortInProse(text, colon + 1, end)) {
      continue;
    }
    var spaces = 0;
    for (var at = token; at < limit; at++) {
      final c = text.codeUnitAt(at);
      if (c == 0x40) {
        if (_isTextBoundary(text.codeUnitAt(at - 1))) {
          break; // a name that starts with it (`@acme/web`)
        }
        var last = at;
        for (var j = at + 1; j < limit; j++) {
          final c = text.codeUnitAt(j);
          if (_isTextBoundary(c) || _endsAuthority(c)) {
            break;
          }
          if (c == 0x40) {
            last = j;
          }
        }
        if (_serverFollows(text, last + 1, limit, twoWords: spaces == 1)) {
          spans.add((colon + 1, last));
        }
        break;
      }
      if (!_isTextBoundary(c)) {
        continue;
      }
      if (!_isSpaceInLine(c) ||
          _isPhraseEnd(text.codeUnitAt(at - 1)) ||
          (at + 1 < limit && _isPhraseEnd(text.codeUnitAt(at + 1)))) {
        break; // the end of the line, or a sentence
      }
      spaces++;
    }
  }
  return spans;
}

/// Whether [c] is white space, or another control character, that does not
/// end a line.
bool _isSpaceInLine(int c) => c <= 0x20 && c != 0x0a && c != 0x0d;

/// Whether what follows a `:` at `text[from, end)`, in an authority that
/// ends at [end], is no password: nothing (`redis://cache: refused`,
/// `file://C:/a.txt`), a `\` or a `$` (`file://C:\a.txt`, `redis://h:$PORT`),
/// or the digits of a port with no letter after them (`a:27017,b:27017`,
/// `(redis://cache:6379),`).
bool _isPortInProse(String text, int from, int end) {
  if (from < end &&
      (text.codeUnitAt(from) == 0x5c || text.codeUnitAt(from) == 0x24)) {
    return true;
  }
  var i = from;
  while (i < end && _isPort(text, i, i + 1)) {
    i++;
  }
  return i == end || (i > from && !_isLetter(text.codeUnitAt(i)));
}

/// Whether [c], beside a space, is punctuation that ends, opens or parts a
/// phrase: `.,;:!?`, a bracket or quote, `*`, `_`, a dash or `…`.
bool _isPhraseEnd(int c) =>
    ".,;:!?()[]'`*_-\u2013\u2014\u2018\u2019\u201c\u201d\u2026".codeUnits
        .contains(c);

/// Whether the server of a URL stands at `text[from, limit)`, not the rest
/// of an e-mail address or of `user@machine`: a host with a port, a path or
/// a query after it. A bare host is one only when no e-mail address ends so
/// (no dot, or an IP address) and the password before it is of [twoWords].
bool _serverFollows(
  String text,
  int from,
  int limit, {
  required bool twoWords,
}) {
  var end = from;
  var letters = false;
  var dots = 0;
  var bareHost = false;
  if (from < limit && text.codeUnitAt(from) == 0x5b) {
    end = _firstIn(text, 0x5d, from, limit) + 1;
    if (end == 0) {
      return false;
    }
    bareHost = true;
  } else {
    for (; end < limit; end++) {
      final c = text.codeUnitAt(end);
      // A `_` is in the names of containers.
      if (c != 0x5f && !_isSchemeCharacter(c)) {
        break;
      }
      dots += c == 0x2e ? 1 : 0;
      letters = letters || _isLetter(c);
    }
    // The full stop of a sentence is no part of the host (`@10.0.0.5.`).
    for (var i = end; i > from && text.codeUnitAt(i - 1) == 0x2e; i--) {
      dots--;
    }
    bareHost = letters ? dots == 0 : dots == 3;
  }
  int at(int i) => i < limit ? text.codeUnitAt(i) : 0x20;
  final next = at(end);
  if (next == 0x2f) {
    return true; // also without a host: a socket (`@/shop?host=/run`)
  }
  final after = at(end + 1);
  final digit = after >= 0x30 && after <= 0x39;
  if ((next == 0x3a && digit) ||
      (next == 0x3f && (digit || _isLetter(after)))) {
    return true;
  }
  return twoWords && bareHost;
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

/// Whether [c] ends a token of [redactUrlInText]: white space, `"`, `{`,
/// `}`, `<` or `>`, none of which a URL holds raw. `'`, `(` and `)` are
/// RFC 3986 sub-delims, valid raw in user info and query values, so they
/// do not end one.
bool _isTextBoundary(int c) =>
    c <= 0x20 || c == 0x22 || c == 0x7b || c == 0x7d || c == 0x3c || c == 0x3e;

/// Where the value of [pair] starts and what is shown instead when its name
/// is sensitive, or null. An `=` that shows only once decoded
/// (`token%3Dvalue`) gives the whole pair, shown as `token=***`, also when
/// the value holds a raw one (`token%3Dvalue==`).
(int, String)? _sensitivePair(String pair, List<String> names) {
  final equals = pair.indexOf('=');
  final raw = equals < 0 ? pair : pair.substring(0, equals);
  for (final skip in _brokenSkips(raw)) {
    final decoded = _decodedName(raw, skip);
    final inner = decoded.indexOf('=');
    if (inner > 0 && _isSensitiveUrlName(decoded.substring(0, inner), names)) {
      return (0, '${decoded.substring(0, inner)}=***');
    }
    if (equals >= 0 &&
        (_isSensitiveUrlName(decoded, names) ||
            // An encoded `=` inside the name (`passwo%3Drd=…`).
            (inner >= 0 &&
                _isSensitiveUrlName(decoded.replaceAll('=', ''), names)))) {
      return (equals + 1, '***');
    }
  }
  return null;
}

/// Whether [name] is sensitive: whole, by its base (the text before its
/// first `[`), or by the name inside any of its brackets (`key[]`,
/// `user[key][name]`, `account[pass][new]`), each `]` closing the
/// nearest `[` before it (`user[foo[key]`). Text after a `]` is not a
/// name of its own (`product[id]code`), and an array index (`[0]`) names
/// nothing.
bool _isSensitiveUrlName(String name, List<String> names) {
  bool matches(String value) {
    final normalized = normalizeKeyName(value);
    return names.any(normalized.contains) ||
        _exactUrlKeyNames.contains(normalized);
  }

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
  // Each `]` closes the nearest `[` before it, so `user[foo[key]` names
  // `key`; a `]` with no `[` open closes nothing.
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

/// How many characters after a broken `%XX` each reading of [raw] drops
/// with it ([_decodedName]): one reading when no `%` is broken. A name is
/// sensitive when any reading is, so `toke%4n` and `to%Zken` (one
/// dropped), `tok%ZZen` (two) and `tok%en` (none) all read `token`. Every
/// broken `%` of one reading drops the same count, which keeps the work
/// linear: a name that needs mixed counts is not caught.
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

/// [raw] percent-decoded byte by byte, each broken `%XX` dropped first
/// with up to [skip] characters after it, and reduced to ASCII name
/// characters. A byte or a character outside ASCII (Unicode, encoded or
/// not), `+` and punctuation are dropped, which makes the comparison mask
/// more, never less, and never throws.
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

/// The value of the hex digit [c] ([_isHex]).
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

/// The spans of the password of every URL in [value], each read up to the
/// next ([_urlSpans]): a pair value may hold several URLs.
List<_Span> _valueSpans(String value) {
  final separator = value.indexOf('://');
  final start = separator > 0 && _isScheme(value, separator)
      ? separator + 3
      : (value.startsWith('//') ? 2 : 0);
  return _urlSpans(value, start, _urlStarts(value));
}
