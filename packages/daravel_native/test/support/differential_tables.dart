// The two tables of the differential tests: what the core does otherwise
// than dart:io on purpose, and what it should not do (findings).
import 'dart:convert';

import 'differential_cases.dart';
import 'differential_judge.dart';

/// The bytes of a case as far as a reason has to look at them. A reader of
/// its own, neither dart:io's nor the core's: it only names what is odd.
final class Sent {
  /// [bytes] with the second request behind them, which a broken one may
  /// swallow, and [before] requests in front of them on the connection.
  Sent(List<int> bytes, {int before = 0})
    : this._(latin1.decode([...bytes, ...second]), before);

  Sent._(this.text, this.before) {
    final end = RegExp(r'\r?\n\r?\n').firstMatch(text);
    head = end == null ? text : text.substring(0, end.start);
    body = end == null ? '' : text.substring(end.end);
    final lines = head.split('\n');
    requestLine = lines.first.replaceFirst(RegExp(r'\r$'), '');
    for (final line in lines.skip(1)) {
      final colon = line.indexOf(':');
      if (colon <= 0) continue;
      fields.add((
        line.substring(0, colon).toLowerCase(),
        line.substring(colon + 1).replaceFirst(RegExp(r'[ \t\r]*$'), ''),
      ));
    }
  }

  final String text;
  final int before;
  late final String head, body, requestLine;

  /// Name in lower case, value with what is before it.
  final List<(String, String)> fields = [];

  Iterable<String> values(String name) =>
      fields.where((field) => field.$1 == name).map((field) => field.$2);

  late final String target = requestLine.split(' ').elementAtOrNull(1) ?? '';
  late final bool isHttp10 = requestLine.contains(' HTTP/1.0');
  late final bool isChunked = values('transfer-encoding').isNotEmpty;

  /// The words of `Connection`, as sent.
  late final List<String> connection = [
    for (final value in values('connection'))
      for (final word in value.split(',')) word.trim().toLowerCase(),
  ];
  late final bool asksToUpgrade = connection.contains('upgrade');

  /// What is odd in the chunks, up to where nobody can read on.
  late final Set<Odd> chunks = isChunked ? _readChunks() : const {};

  /// Whether a body is announced.
  late final bool hasBody =
      isChunked || values('content-length').any((value) => value.trim() != '0');

  /// What stands behind the body, or empty when that cannot be said.
  late final String behind = () {
    if (isChunked) {
      chunks;
      return _end < 0 ? '' : body.substring(_end);
    }
    final value = values('content-length').firstOrNull?.trim() ?? '0';
    final length = RegExp(r'^\d{1,16}$').hasMatch(value)
        ? int.parse(value)
        : body.length;
    return length < body.length ? body.substring(length) : '';
  }();

  /// What stands behind the body, when that is not the second request as
  /// it was sent.
  late final Sent? next = behind.isEmpty || behind == latin1.decode(second)
      ? null
      : Sent._(behind, before + 1);

  int _end = -1;

  Set<Odd> _readChunks() {
    final odd = <Odd>{};
    var at = 0;
    final line = RegExp(r'([0-9A-Fa-f]*)([^\n]*)\n');
    while (true) {
      final match = line.matchAsPrefix(body, at);
      if (match == null) return odd;
      final digits = match[1]!;
      var rest = match[2]!;
      if (rest.endsWith('\r')) {
        rest = rest.substring(0, rest.length - 1);
      } else {
        odd.add(Odd.bareLf);
      }
      if (rest.contains('\r')) return odd..add(Odd.broken);
      if (digits.isEmpty) odd.add(Odd.noSize);
      if (rest.startsWith(RegExp('[ \t]'))) {
        odd.add(Odd.spaceAfterSize);
      } else if (rest.isNotEmpty && !rest.startsWith(';')) {
        return odd..add(Odd.broken);
      }
      if (digits.length + rest.length > 1000) odd.add(Odd.longLine);
      final size = BigInt.parse('0$digits', radix: 16);
      at = match.end;
      // dart:io looks at the size before a digit: 7ffffff and one more.
      if (size > BigInt.from(0x7fffffff)) return odd..add(Odd.largeSize);
      if (size == BigInt.zero) {
        final end = RegExp(r'\r*\n').matchAsPrefix(body, at);
        if (end == null) {
          // Also a last line that never comes, with a second request behind.
          return odd..add(Odd.trailer);
        }
        if (end[0] == '\n') odd.add(Odd.bareLf);
        if (end[0]!.length > 2) odd.add(Odd.manyCrs);
        _end = end.end;
        return odd;
      }
      at += size.toInt();
      if (at >= body.length) return odd;
      if (body.startsWith('\r\n', at)) {
        at += 2;
      } else if (body.startsWith('\n', at)) {
        odd.add(Odd.bareLf);
        at++;
      } else {
        return odd..add(Odd.broken);
      }
    }
  }
}

/// What can be odd in a chunked body.
enum Odd {
  bareLf,
  manyCrs,
  noSize,
  spaceAfterSize,
  longLine,
  largeSize,
  trailer,
  broken,
}

/// Why a difference is there.
final class Reason {
  const Reason(this.name, this.why, this.fits);

  final String name;
  final String why;
  final bool Function(Sent sent, Difference difference) fits;
}

/// A difference against the rule of these tests.
final class Finding extends Reason {
  const Finding(
    this.number,
    super.name,
    super.why,
    super.fits, {
    required this.cases,
    this.onlyCut = false,
  });

  final int number;

  /// Whether they show it only when they come in two pieces.
  final bool onlyCut;

  /// The fixed cases that show it, by name.
  final Set<String> cases;
}

final RegExp _methodOnly = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");
final RegExp _control = RegExp('[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]');

bool _refuses(Difference d) => d.kind == Kind.refusesMore;

/// Whether the core took chunks that dart:io failed on: it served the
/// request, waits for more of it, or answered it while dart:io, whose
/// application did not read the body, broke off before or in its answer.
bool _takesChunks(Difference d) =>
    const {Kind.acceptsMore, Kind.waits}.contains(d.kind) ||
    d.kind == Kind.answer &&
        (d.ioAnswer?.isCutOff ?? true) &&
        !(d.coreAnswer?.isCutOff ?? true);

/// Headers that dart:io keeps the last of, however many were sent.
const Set<String> _lastOnly = {
  'content-type',
  'date',
  'expires',
  'if-modified-since',
};

/// Every intended difference. The first ones are how the core refuses, the
/// next what it refuses and dart:io does not, the last what the
/// application or the client reads otherwise, with the same request.
final List<Reason> intended = [
  Reason(
    'a refusal is answered',
    'dart:io closes the connection without a word where its parser fails, or '
        'after it gave the application a request whose body then breaks. The '
        'core answers 400, 413 or 431 and closes; a chunk that is broken '
        'when it arrives with its head is refused before the application '
        'hears of the request (native-design.md, 4).',
    (sent, d) =>
        d.kind == Kind.refusal &&
        const {400, 413, 431}.contains(d.coreAnswer?.status) &&
        d.coreAnswer!.closes,
  ),
  Reason(
    'a broken body nobody reads',
    'As above, for a route that answers without its body: dart:io answers '
        'first, or breaks off in its answer when it comes to the broken '
        'chunk. The core refuses, or answers and closes.',
    (sent, d) => switch (d.kind) {
      Kind.refusesMore =>
        d.coreAnswer?.status == 400 &&
            d.io?.body == '(not read)' &&
            sent.chunks.isNotEmpty,
      Kind.answer =>
        (d.ioAnswer?.isCutOff ?? true) &&
            (d.coreAnswer?.closes ?? false) &&
            sent.chunks.contains(Odd.broken),
      _ => false,
    },
  ),
  Reason(
    'no host',
    'RFC 9112, 3.2: a request of HTTP/1.1 without Host gets 400. dart:io '
        'takes the address it listens on.',
    (sent, d) => _refuses(d) && !sent.isHttp10 && sent.values('host').isEmpty,
  ),
  Reason(
    'folded header',
    'RFC 9112, 5.2: a server may refuse obs-fold; a proxy in front may read '
        'the second line as a header of its own.',
    (sent, d) => _refuses(d) && sent.head.contains(RegExp('\n[ \t]')),
  ),
  Reason(
    'odd byte in a head',
    'RFC 9110, 5.5 and 5.6.2: no control byte but the tab belongs in a '
        'value, none at all in a name or a target, and a method has only '
        'letters, digits and a few marks. dart:io takes bytes from 0x80 on '
        'in some places of a method, and most control bytes.',
    (sent, d) =>
        _refuses(d) &&
        (sent.head.contains(_control) ||
            sent.requestLine.contains('\t') ||
            !_methodOnly.hasMatch(sent.requestLine.split(' ').first)),
  ),
  Reason(
    'target that is no UTF-8',
    'RFC 9112, 3.2: a target is ASCII. The core lets UTF-8 through, as '
        'browsers of old sent it, and nothing else.',
    (sent, d) => _refuses(d) && !_isUtf8(sent.target),
  ),
  Reason(
    'something behind the version',
    'dart:io skips whatever stands between HTTP/1.1 and the line end.',
    (sent, d) =>
        _refuses(d) && sent.requestLine.contains(RegExp(r' HTTP/1\.[01][^\r]')),
  ),
  Reason(
    'length of more than 16 digits',
    'Zeros in front that dart:io counts as nothing.',
    (sent, d) =>
        _refuses(d) &&
        sent.values('content-length').any((v) => v.trim().length > 16),
  ),
  Reason(
    'a coding that is not the word chunked',
    'dart:io passes over an empty element of the list at its end, and over '
        'spaces that only Unicode knows (NEL, NBSP).',
    (sent, d) =>
        _refuses(d) &&
        sent
            .values('transfer-encoding')
            .expand((value) => value.split(','))
            .map((word) => word.replaceAll(RegExp(r'^[ \t]+|[ \t]+$'), ''))
            .any((word) => word.isEmpty || word.contains(RegExp('[\x85\xa0]'))),
  ),
  Reason(
    'chunks on HTTP/1.0',
    'RFC 9112, 6.1: such a request is to be treated as faulty framing.',
    (sent, d) => _refuses(d) && sent.isHttp10 && sent.isChunked,
  ),
  Reason(
    'chunk lines of another form',
    'A bare LF, CRs before the last LF, no digit for a size of zero, a line '
        'of more than 1 KiB: RFC 9112, 7.1 has none of them, and dart:io '
        'takes them all.',
    (sent, d) =>
        _refuses(d) &&
        const {
          Odd.bareLf,
          Odd.manyCrs,
          Odd.noSize,
          Odd.longLine,
        }.any(sent.chunks.contains),
  ),
  Reason(
    'close wins',
    'RFC 9112, 9.3: with close among the words of Connection the connection '
        'ends. For dart:io the last of close and keep-alive counts, and in '
        'a list with an empty element (",close") it sees no close.',
    (sent, d) =>
        _refuses(d) &&
        d.core == null &&
        d.coreAnswer == null &&
        sent.connection.contains('close'),
  ),
  Reason(
    'the rest of a body nobody read',
    'A body that was not there with its head, or is over the limit, and '
        'that the application did not read: the core answers and closes; '
        'dart:io reads it off for a moment and goes on.',
    (sent, d) =>
        _refuses(d) &&
        d.core == null &&
        d.coreAnswer == null &&
        (sent.isChunked || sent.values('content-length').isNotEmpty) &&
        sent.target.contains('ignore'),
  ),
  Reason(
    'headers counted as sent',
    'dart:io keeps the last of these headers only, so the limits see one.',
    (sent, d) =>
        _refuses(d) &&
        d.coreAnswer?.status == 431 &&
        _lastOnly.any((name) => sent.values(name).length > 1),
  ),
  Reason(
    'values as received',
    'ServerTransportExchange.headers: each value as received. dart:io '
        'splits Connection into its words and writes a length without its '
        'zeros.',
    (sent, d) {
      if (d.kind != Kind.headers) return false;
      final io = d.io!.headers[d.header] ?? const [];
      final core = d.core!.headers[d.header] ?? const [];
      return switch (d.header) {
        'connection' => _words(io).join(',') == _words(core).join(','),
        'content-length' =>
          io.length == 1 &&
              core.length == 1 &&
              int.parse(io.single) == int.parse(core.single),
        _ => false,
      };
    },
  ),
  Reason(
    'the version of an answer',
    'RFC 9110, 6.2: a server answers with the version it speaks. dart:io '
        'answers HTTP/1.0 with HTTP/1.0.',
    (sent, d) =>
        d.kind == Kind.version &&
        sent.isHttp10 &&
        d.ioAnswer?.version == '1.0' &&
        d.coreAnswer?.version == '1.1',
  ),
  Reason(
    '100 Continue',
    'RFC 9110, 10.1.1: the core says it when the application begins to read '
        'a body that has not come. dart:io never does.',
    (sent, d) =>
        d.kind == Kind.goAhead &&
        !sent.isHttp10 &&
        sent
            .values('expect')
            .any((value) => value.trim().toLowerCase() == '100-continue'),
  ),
];

/// What is against the rule, worst first. A fixed case that shows one is
/// skipped with its number ([findingOf]); the generated run counts them.
final List<Finding> findings = [
  Finding(
    1,
    'anything after a space in the line of a chunk size',
    'native/src/http1.rs, Chunked::feed, Part::Size: a space or a tab begins '
        'an extension, so "3 3" is a chunk of 3 and the rest of the line is '
        'thrown away. dart:io fails.',
    (sent, d) => _takesChunks(d) && sent.chunks.contains(Odd.spaceAfterSize),
    cases: const {
      'chunk size "3 "', r'chunk size "3\t"', 'chunk size "3 ;a"', //
      'chunk size "3 x"', 'chunk size "3 3"', 'chunk size "3  4;"',
      'last chunk "0 "', 'last chunk "0 x"', r'last chunk "0\t;"',
    },
  ),
  Finding(
    2,
    'trailers',
    'native/src/http1.rs, Chunked::feed, Part::Trailer: up to 8 KiB of lines '
        'of any bytes behind the last chunk are thrown away, also when they '
        'are a request. dart:io fails.',
    (sent, d) => _takesChunks(d) && sent.chunks.contains(Odd.trailer),
    cases: const {
      'no last CRLF', 'a trailer', 'two trailers', 'a length as trailer', //
      'a coding as trailer', 'a request as trailer',
      'a trailer that is none', 'a folded trailer',
    },
  ),
  Finding(
    3,
    'the body of a request that asks for an upgrade',
    'native/src/http1.rs, head: Connection: upgrade means nothing to the '
        'core, so it reads the body and the next request. For dart:io the '
        'connection is no longer HTTP: no body, no next request.',
    (sent, d) =>
        sent.asksToUpgrade &&
        switch (d.kind) {
          Kind.body => d.io!.body == '',
          // Read ahead of its turn behind two requests, dart:io drops it.
          Kind.acceptsMore =>
            d.at > sent.before || sent.before > 1 && d.io == null,
          Kind.waits || Kind.goesOn => d.at > sent.before,
          Kind.refusesMore => d.io?.body == '' && sent.hasBody,
          _ => false,
        },
    cases: const {
      'h2c', 'upgrade without a handler, "Upgrade"', //
      'upgrade without a handler, "upgrade"',
      'upgrade without a handler, "x, upgrade"',
      'upgrade without a handler, "keep-alive, Upgrade"',
      'upgrade without a protocol', 'upgrade with a length',
      'upgrade with chunks', 'WebSocket with a body',
      'upgrade behind two requests',
      'WebSocket without a key',
    },
  ),
  Finding(
    4,
    'targets that begin with //',
    'lib/src/core/transport.dart, _Exchange._uri: the target is parsed as '
        '/.//x, a path; dart:io parses //x as an authority. So they differ '
        'on .. and on capitals, and the core serves what dart:io refuses.',
    (sent, d) =>
        const {Kind.line, Kind.answer, Kind.acceptsMore}.contains(d.kind) &&
        d.at == sent.before &&
        sent.target.startsWith('//'),
    cases: const {
      'target //b/../first', 'target //b:x/y', 'target //[/x', //
      'target //B/first', 'target //b:/first',
    },
  ),
  Finding(
    5,
    'a header sent twice of which dart:io knows one',
    'lib/src/core/transport.dart, _Exchange.read: headers.add for every '
        'line. dart:io keeps the last Content-Type, Date, Expires and '
        'If-Modified-Since; with the core Headers.first gives the first.',
    (sent, d) {
      if (d.kind != Kind.headers || !_lastOnly.contains(d.header)) {
        return false;
      }
      final io = d.io!.headers[d.header], core = d.core!.headers[d.header];
      return io?.length == 1 &&
          core != null &&
          core.length > 1 &&
          core.last == io!.single;
    },
    cases: const {
      'two content types', 'two dates', 'expires twice', //
      'if-modified-since twice',
    },
  ),
  Finding(
    6,
    'sizes that dart:io does not read',
    'native/src/http1.rs, head (a length of 16 digits; transport_serving.dart '
        'refuses from 2^53 on) and Chunked::feed, Part::Size (up to 2^60). '
        'dart:io refuses a length from 10^15 and a chunk from 2^31 on.',
    (sent, d) =>
        _takesChunks(d) &&
        (sent.chunks.contains(Odd.largeSize) ||
            sent
                .values('content-length')
                .any(
                  (v) =>
                      (BigInt.tryParse(v.trim()) ?? BigInt.zero) >=
                      BigInt.from(10).pow(15),
                )),
    cases: const {
      'length 1000000000000000, not read', //
      'length 9007199254740991, not read',
    },
  ),
  Finding(
    7,
    'empty lines before a request',
    'native/src/http.rs, Https::data, Rx::Head: any number of CR and LF '
        'before a request are skipped, also a CR alone. dart:io fails.',
    (sent, d) =>
        const {Kind.acceptsMore, Kind.waits}.contains(d.kind) &&
        (d.at == sent.before
            ? sent.text.startsWith(RegExp('[\r\n]'))
            : sent.behind.startsWith(RegExp('[\r\n]'))),
    cases: const {
      'an empty line first', 'two empty lines first', 'a bare LF first', //
      'a bare CR first', 'a CRLF too much after a body',
      'a CRLF too much after the chunks',
    },
  ),
  Finding(
    8,
    'what the limits of a head count',
    'daravel/lib/src/http/transport_serving.dart, _handleExchange: an '
        'absolute target counts without its scheme and authority, and '
        'Connection as one header; on dart:io the whole target and each '
        'word count.',
    (sent, d) =>
        d.kind == Kind.acceptsMore &&
        d.at == sent.before &&
        d.ioAnswer?.status == 431 &&
        (sent.target.contains('://') || sent.connection.length > 1),
    cases: const {
      'absolute target of 393', 'absolute target of 407', //
      '12 words of connection',
    },
  ),
  Finding(
    9,
    'the connection goes on',
    'native/src/http1.rs, head, and http.rs, answer: keep-alive is granted '
        'on HTTP/1.0, and after chunks that the application did not read '
        'but that came with their head. dart:io closes after both.',
    (sent, d) =>
        const {Kind.acceptsMore, Kind.waits, Kind.goesOn}.contains(d.kind) &&
        d.at > sent.before &&
        (sent.isHttp10 && sent.connection.contains('keep-alive') ||
            sent.isChunked && sent.target.contains('ignore')),
    cases: const {
      'HTTP/1.0 keep-alive', 'HTTP/1.0 with a length', 'HEAD on HTTP/1.0', //
      'chunks, not read', 'chunk of 47, not read', 'chunk of 48, not read',
      'chunk of 49, not read',
    },
  ),
  Finding(
    10,
    'closed after a body that was read',
    'lib/src/core/transport.dart, _Incoming.add: a body that streams counts '
        'as read to its end only in a later turn, so an application that '
        'answers in the turn it ends has its connection closed. Not against '
        'the rule, and not intended.',
    (sent, d) =>
        _refuses(d) &&
        d.at == sent.before + 1 &&
        d.core == null &&
        d.coreAnswer == null &&
        sent.hasBody &&
        sent.target.contains('now'),
    cases: const {
      'a body answered at once', 'chunks answered at once', //
    },
    onlyCut: true,
  ),
];

/// The finding that the fixed case [name] shows, [cut] in two or whole, or
/// `null`.
int? findingOf(String name, {bool cut = false}) => findings
    .where((finding) => finding.cases.contains(name))
    .where((finding) => cut || !finding.onlyCut)
    .firstOrNull
    ?.number;

String _wordsOf(String value) => value.trim();
List<String> _words(List<String> values) => [
  for (final value in values)
    for (final word in value.split(','))
      if (_wordsOf(word).isNotEmpty) _wordsOf(word),
];

bool _isUtf8(String text) {
  try {
    utf8.decode(latin1.encode(text));
    return true;
  } on FormatException {
    return false;
  }
}

/// Why [difference] is there, or `null` when no table knows it. An intended
/// one comes first: a finding never hides behind it, as each names the kind
/// of difference it explains.
Reason? reasonFor(Sent sent, Difference difference) {
  // The plain requests in front are read alike, whatever follows them.
  if (difference.kind != Kind.goAhead && difference.at < sent.before) {
    return null;
  }
  for (final reason in [...intended, ...findings]) {
    if (reason.fits(sent, difference)) return reason;
  }
  return switch (sent.next) {
    final next? when difference.at >= next.before => reasonFor(
      next,
      difference,
    ),
    _ => null,
  };
}
