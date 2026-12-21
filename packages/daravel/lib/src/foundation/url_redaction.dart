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
/// | 4 | no `@`; a port, otherwise | nothing in the authority | `https://h:8080/p?email=a@b`, `https://h:8080/files/a@2x.png`, `https://h:443/@user` stay |
/// | 5 | every URL, after rows 1 to 4: its path, read from the end of the user info a row admitted, else from the end of the authority | admitting the first `@` of the path (before any `?` or `#`) whose segment holds a `:` and no `&`, `=` or `;`, from that segment's first `:` | `x://h/app:s@h1/p?email=a@b` → `x://h/app:***@h1/p?email=a@b`; `https://u:p@h:8443/x/app:s@f` → `https://u:***@h:8443/x/app:***@f`; `postgres//app:s@host` → `postgres//app:***@host` |
///
/// Promised whole: a URL without user info, with a user and no `:`, or
/// with an `@` only in its query or fragment (`?email=a@b`), in a path
/// segment without a `:` (`/files/a@2x.png`), or in a parameter
/// (`;contact=ops@example.com`). Masking more than the password
/// (`mailto:***@b`) is accepted; less is not.
///
/// With [loneUserIsPassword], user info without a `:` is masked whole,
/// for schemes such as `redis://secret@host` where it is the password.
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
  return _maskPasswords(
    url,
    start,
    const [],
    loneUser: loneUserIsPassword ? .password : .keep,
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

// Free-form text masks lone users only in the authority. A known
// password-only DSN also admits an unescaped delimiter before the @.
enum _LoneUser { keep, authority, password }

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
  List<(int, int)> spans, {
  required _LoneUser loneUser,
}) {
  // The authority runs to the first `/`, `?` or `#` (RFC 3986 §3.2).
  var end = start;
  while (end < limit && !_endsAuthority(url.codeUnitAt(end))) {
    end++;
  }
  final user = _userInfoSpan(url, start, end, limit, loneUser: loneUser);
  var path = end;
  if (user != null) {
    spans.add(user);
    // The host after the user info a row admits, then the path.
    path = user.$2;
    while (path < limit && !_endsAuthority(url.codeUnitAt(path))) {
      path++;
    }
  }
  final segment = _pathSegmentSpan(url, path, limit);
  if (segment != null) {
    spans.add(segment);
  }
}

/// The user info span rows 1 to 4 of [redactUrlPassword]'s table admit in
/// the URL whose authority is `url[start, end)`, or null.
(int, int)? _userInfoSpan(
  String url,
  int start,
  int end,
  int limit, {
  required _LoneUser loneUser,
}) {
  // Row 1: user info in the authority, up to its last `@`.
  final at = _lastIn(url, 0x40, start, end);
  if (at >= 0) {
    final colon = _firstIn(url, 0x3a, start, at);
    if (colon >= 0) {
      return (colon + 1, at);
    }
    return loneUser != _LoneUser.keep && at > start ? (start, at) : null;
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
          if (i == end + 1) {
            break;
          }
          return (colon + 1, _userInfoEnd(url, i, limit));
        }
      }
    }
    // Row 4: a port otherwise.
    return null;
  }
  if (start < end && url.codeUnitAt(start) == 0x5b) {
    // An IPv6 literal, matched or not, is a host, never a lone user.
    return null;
  }
  if (loneUser == _LoneUser.password) {
    final first = _firstIn(url, 0x40, end, limit);
    return first < 0 ? null : (start, _userInfoEnd(url, first, limit));
  }
  return null;
}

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
/// - Known limits: a name encoded twice (`%2574oken`) is not recognised,
///   as a server does not read it as `token` either; a fragment without
///   `=` is left alone. Percent-encoded nested URLs and matrix parameters
///   before the first query or fragment marker are outside pair scanning.
///   A name with a broken `%XX` is read with every broken `%` dropped
///   alone, then each with one character after it, then each with two,
///   so a name needing different counts (`to%Zke%n`) is not recognised.
///   The limits of [redactUrlPassword] apply to the user info and path.
///
/// One pass over the text; like [redactUrlPassword], it needs no valid
/// URL and throws on none.
String redactUrl(
  String url, {
  bool loneUserIsPassword = false,
  List<String> names = sensitiveKeyNames,
}) {
  final separator = url.indexOf('://');
  final start = separator > 0 && _isScheme(url, separator)
      ? separator + 3
      : (url.startsWith('//') ? 2 : 0);
  final masked = _maskPasswords(
    url,
    start,
    _urlStarts(url),
    loneUser: loneUserIsPassword ? .password : .keep,
  );
  return _maskPairs(masked, names);
}

/// Each `scheme://` in [text]: where its scheme starts (the scheme
/// characters before `://`, from the first letter among them, so
/// `x=1pgsql://` starts at `pgsql`) and where its authority starts.
List<(int, int)> _urlStarts(String text) {
  final starts = <(int, int)>[];
  var separator = text.indexOf('://');
  while (separator >= 0) {
    var schemeStart = separator;
    while (schemeStart > 0 &&
        _isSchemeCharacter(text.codeUnitAt(schemeStart - 1))) {
      schemeStart--;
    }
    while (schemeStart < separator &&
        !_isLetter(text.codeUnitAt(schemeStart))) {
      schemeStart++;
    }
    if (schemeStart < separator) {
      starts.add((schemeStart, separator + 3));
    }
    separator = text.indexOf('://', separator + 3);
  }
  return starts;
}

/// [text] with the password masked of the URL whose authority starts at
/// [start] and of every URL in [starts] after it, each read up to the
/// next one. A `scheme://` that starts exactly where a URL's authority
/// starts (`redis://se://PASS@h`) is that URL's user info, not a URL of
/// its own: the URL is read on past it. [_LoneUser.password] applies to
/// the URL at [start] only. [_LoneUser.authority] applies to every URL in
/// free-form text. One pass over [text].
String _maskPasswords(
  String text,
  int start,
  List<(int, int)> starts, {
  _LoneUser loneUser = .keep,
}) => _applySpans(text, _allPasswordSpans(text, start, starts, loneUser));

/// The spans [_maskPasswords] masks, in text order: each URL contributes
/// its user info then its path.
///
/// With [cutAtPairs], a URL that starts after the first `?` or `#` (one
/// nested in a query) is read only up to the first `&` or `;` after its
/// authority starts, as if that began the next pair.
List<(int, int)> _allPasswordSpans(
  String text,
  int start,
  List<(int, int)> starts,
  _LoneUser loneUser, {
  bool cutAtPairs = false,
}) {
  final spans = <(int, int)>[];
  final query = cutAtPairs ? _queryOrFragment(text, start) : -1;
  var authority = start;
  void maskUntil(int limit) {
    var end = limit;
    if (query >= 0 && authority > query) {
      for (var i = authority; i < limit; i++) {
        final c = text.codeUnitAt(i);
        if (c == 0x26 || c == 0x3b) {
          end = i;
          break;
        }
      }
    }
    _passwordSpans(
      text,
      authority,
      end,
      spans,
      loneUser: authority != start && loneUser == .password ? .keep : loneUser,
    );
  }

  for (final (schemeStart, next) in starts) {
    if (next <= start || schemeStart == authority) {
      continue;
    }
    maskUntil(schemeStart);
    authority = next;
  }
  maskUntil(text.length);
  return spans;
}

/// [text] with every span of [spans] (sorted by start; overlapping and
/// adjacent ones merged) replaced by `***`.
String _applySpans(String text, List<(int, int)> spans) =>
    _replaceSpans(text, [for (final (from, to) in spans) (from, to, '***')]);

/// [text] with each span of [spans] (sorted by start) replaced by its
/// text; spans that overlap or touch are merged and take the text of the
/// first of them.
String _replaceSpans(String text, List<(int, int, String)> spans) {
  if (spans.isEmpty) {
    return text;
  }
  final out = StringBuffer();
  var copied = 0;
  var i = 0;
  while (i < spans.length) {
    final (from, _, replacement) = spans[i];
    var to = spans[i].$2;
    for (i++; i < spans.length && spans[i].$1 <= to; i++) {
      if (spans[i].$2 > to) {
        to = spans[i].$2;
      }
    }
    out
      ..write(text.substring(copied, from))
      ..write(replacement);
    copied = to;
  }
  out.write(text.substring(copied));
  return out.toString();
}

/// The spans of [text] whose sensitive pair values [_maskPairs] masks,
/// for the pairs after the first `?` or `#` from [from], with what
/// replaces each: `***` for the value, or the decoded `name=***` for a
/// pair whose `=` shows only decoded (`token%3Dvalue`).
List<(int, int, String)> _pairSpans(String text, int from, List<String> names) {
  final spans = <(int, int, String)>[];
  final first = _queryOrFragment(text, from);
  if (first < 0) {
    return spans;
  }
  var pairStart = first + 1;
  for (var i = first + 1; i <= text.length; i++) {
    final c = i < text.length ? text.codeUnitAt(i) : -1;
    if (c == -1 || c == 0x3f || c == 0x26 || c == 0x3b || c == 0x23) {
      final pair = text.substring(pairStart, i);
      final (masked, sensitive) = _maskPair(pair, names);
      if (sensitive) {
        // A sensitive value runs on to the next `&` or `#` ([_maskPairs]).
        while (i < text.length &&
            text.codeUnitAt(i) != 0x26 &&
            text.codeUnitAt(i) != 0x23) {
          i++;
        }
        final equals = pair.indexOf('=');
        spans.add(
          equals < 0
              ? (pairStart, i, masked)
              : (pairStart + equals + 1, i, '***'),
        );
      }
      pairStart = i + 1;
    }
  }
  return spans;
}

/// The first `?` or `#` from [start], or -1.
int _queryOrFragment(String text, int start) {
  for (var i = start; i < text.length; i++) {
    final c = text.codeUnitAt(i);
    if (c == 0x3f || c == 0x23) {
      return i;
    }
  }
  return -1;
}

/// [masked] with the value of every sensitive pair after its first `?` or
/// `#` replaced by `***` ([redactUrl]).
String _maskPairs(String masked, List<String> names) {
  final first = _queryOrFragment(masked, 0);
  if (first < 0) {
    return masked;
  }
  final out = StringBuffer(masked.substring(0, first + 1));
  var pairStart = first + 1;
  for (var i = first + 1; i <= masked.length; i++) {
    final c = i < masked.length ? masked.codeUnitAt(i) : -1;
    if (c == -1 || c == 0x3f || c == 0x26 || c == 0x3b || c == 0x23) {
      final (pair, sensitive) = _maskPair(
        masked.substring(pairStart, i),
        names,
      );
      out.write(pair);
      if (sensitive) {
        // A sensitive value runs on to the next `&` or `#`, as
        // `Uri.queryParameters` reads it: a `;` or `?` is part of it.
        while (i < masked.length &&
            masked.codeUnitAt(i) != 0x26 &&
            masked.codeUnitAt(i) != 0x23) {
          i++;
        }
      }
      if (i < masked.length) {
        out.writeCharCode(masked.codeUnitAt(i));
      }
      pairStart = i + 1;
    }
  }
  return out.toString();
}

/// Masks every URL in free-form [text] as [redactUrl] does, also masking
/// user info without a colon. It may be a password (`redis://secret@host`).
///
/// The text is cut into tokens at whitespace, `"`, braces and angle
/// brackets. `'`, `(` and `)` are valid raw in user info and query values
/// (RFC 3986 sub-delims), so they do not cut a token: in prose, a closing
/// `)` or `'` right after a sensitive value is masked with it
/// (`(…?token=***`). In a token, every `scheme://` starts a URL whatever
/// comes before it (`a=pgsql://…;b=redis://…`, `…|…`, a URL nested in a
/// query): its password is masked as [redactUrlPassword] does, within that
/// URL, which ends at the next `scheme://`. The pairs of the token after
/// its first `?` or `#` are masked as in [redactUrl], read in the token as
/// written, so a user info that runs across a pair
/// (`?next=https://b&password=u@s`) masks it without hiding its name. Text
/// before the first URL stays, and so does every URL without credentials.
/// One pass per token.
/// Percent-encoded nested URLs, matrix parameters before a query, and text
/// without a scheme remain outside the redactor's contract.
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
  // Text before the first URL stays; every span lies after it. A `&` or
  // `;` in a URL nested in a query is either in its user info
  // (`u:pa;ss@b`) or starts the next pair (`b&token=u@s`): the token is
  // read both ways, and what either masks is masked, along with the
  // sensitive pairs, all found in the token as written.
  final first = starts.first.$1;
  final spans = [
    for (final cut in [false, true])
      for (final (from, to) in _allPasswordSpans(
        token,
        starts.first.$2,
        starts,
        .authority,
        cutAtPairs: cut,
      ))
        (from, to, '***'),
    ..._pairSpans(token, first, names),
  ]..sort((a, b) => a.$1.compareTo(b.$1));
  return _replaceSpans(token, spans);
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

/// [pair] with its value masked when its name is sensitive, and whether
/// it was.
(String, bool) _maskPair(String pair, List<String> names) {
  final equals = pair.indexOf('=');
  if (equals < 0) {
    // `token%3Dvalue`: the `=` only shows once decoded.
    for (final skip in _brokenSkips(pair)) {
      final decoded = _decodedName(pair, skip);
      final inner = decoded.indexOf('=');
      if (inner > 0 &&
          _isSensitiveUrlName(decoded.substring(0, inner), names)) {
        return ('${decoded.substring(0, inner)}=***', true);
      }
    }
    return (pair, false);
  }
  final raw = pair.substring(0, equals);
  for (final skip in _brokenSkips(raw)) {
    if (_isSensitiveUrlName(_decodedName(raw, skip), names)) {
      return ('$raw=***', true);
    }
  }
  final value = pair.substring(equals + 1);
  return (
    value.contains('://') ? '$raw=${_maskAllPasswords(value)}' : pair,
    false,
  );
}

/// Whether [name] is sensitive: whole, by its base (the text before its
/// first `[`), or by the name inside any of its brackets (`key[]`,
/// `user[key][name]`, `account[pass][new]`), each `]` closing the
/// nearest `[` before it (`user[foo[key]`). Text after a `]` is not a
/// name of its own (`product[id]code`), and an array index (`[0]`) names
/// nothing.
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

/// [value] with the password of every URL in it masked, each read up to
/// the next ([_maskPasswords]): a pair value may hold several URLs.
String _maskAllPasswords(String value) {
  final separator = value.indexOf('://');
  final start = separator > 0 && _isScheme(value, separator)
      ? separator + 3
      : (value.startsWith('//') ? 2 : 0);
  return _maskPasswords(value, start, _urlStarts(value));
}
