// The table of the differential tests: what the core does otherwise than
// dart:io on purpose. What it does not know is a failure.
import 'dart:convert';

import 'differential.dart';
import 'differential_cases.dart';
import 'differential_judge.dart';

/// The bytes of a case as far as a reason has to look at them. A reader of
/// its own, neither dart:io's nor the core's: it only names what is odd.
final class Sent {
  /// [bytes] with the second request behind them, which a broken one may
  /// swallow, and [before] requests in front of them on the connection, the
  /// first of them with a body when it [beginsWithBody].
  Sent(List<int> bytes, {int before = 0, bool beginsWithBody = false})
    : this._(latin1.decode([...bytes, ...second]), before, beginsWithBody);

  Sent._(this.text, this.before, this.beginsWithBody) {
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
  final bool beginsWithBody;
  late final String head, body, requestLine;

  /// Whether a line of the head, or the empty one behind it, ends with LF
  /// alone.
  late final bool hasBareLf = text
      .substring(0, text.length - body.length)
      .contains(RegExp(r'(?<!\r)\n'));

  /// Whether the target is a URL, and not one of the host in `Host`.
  late final bool namesAnotherHost = () {
    final url = RegExp(r'^([^/?#:]*):(?://([^/?#]*))?').firstMatch(target);
    if (url == null) return false;
    if (url[2] == null) return !requestLine.startsWith('CONNECT ');
    final host = values('host').firstOrNull?.trim().toLowerCase();
    return !const {'http', 'https'}.contains(url[1]!.toLowerCase()) ||
        url[2]!.isEmpty ||
        url[2]!.contains('@') ||
        url[2]!.toLowerCase() != host;
  }();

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

  /// Whether a protocol asked for is a WebSocket.
  late final bool asksForWebSocket = values('upgrade')
      .any((value) => value.toLowerCase().contains('websocket'));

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
      : Sent._(behind, before + 1, before == 0 ? hasBody : beginsWithBody);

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
      if (rest.isNotEmpty && !rest.startsWith(';')) {
        return odd..add(Odd.broken);
      }
      if (rest.contains(_control)) odd.add(Odd.control);
      if (digits.length + rest.length > 1000) odd.add(Odd.longLine);
      final size = BigInt.parse('0$digits', radix: 16);
      at = match.end;
      // dart:io looks at the size before a digit: 7ffffff and one more.
      if (size > BigInt.from(0x7fffffff)) return odd..add(Odd.largeSize);
      if (size == BigInt.zero) {
        final end = RegExp(r'\r*\n').matchAsPrefix(body, at);
        if (end == null) {
          // A trailer, or a last line that never comes, with a second
          // request behind.
          return odd..add(Odd.broken);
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
enum Odd { bareLf, manyCrs, noSize, control, longLine, largeSize, broken }

/// Why a difference is there.
final class Reason {
  const Reason(this.name, this.why, this.fits);

  final String name;
  final String why;
  final bool Function(Sent sent, Difference difference) fits;
}

final RegExp _methodOnly = RegExp(r"^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$");
final RegExp _control = RegExp('[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]');

bool _refuses(Difference d) => d.kind == Kind.refusesMore;

/// Whether the core took a body that dart:io failed on: it served the
/// request, waits for more of it, or answered it while dart:io, whose
/// application did not read the body, broke off before or in its answer.
bool _takesBody(Difference d) =>
    const {Kind.acceptsMore, Kind.waits}.contains(d.kind) ||
    d.kind == Kind.answer &&
        (d.ioAnswer?.isCutOff ?? true) &&
        !(d.coreAnswer?.isCutOff ?? true);

/// The one that may concern the plain requests in front too.
final Reason _readAhead = Reason(
  'read ahead of a WebSocket',
  'RFC 9112, 9.3.2: the requests of a connection are answered in order. '
      'dart:io has read those behind the first when it answers that and it '
      'had a body, and those behind a later one always. Is one of them for a '
      'WebSocket, dart:io closes the connection behind that answer. No client '
      'sends one before it has its other answers. The core answers all.',
  (sent, d) =>
      sent.asksToUpgrade &&
      sent.asksForWebSocket &&
      d.kind == Kind.acceptsMore &&
      d.io == null &&
      d.at > (sent.beginsWithBody ? 0 : 1),
);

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
    'a URL of another host',
    'RFC 9112, 3.2.2: a target that is a whole URL overrules Host. A proxy '
        'may go by the one and the application by the other, so they have to '
        'be the same, with http or https and no user.',
    (sent, d) => _refuses(d) && sent.namesAnotherHost,
  ),
  Reason(
    'folded header',
    'RFC 9112, 5.2: a server may refuse obs-fold; a proxy in front may read '
        'the second line as a header of its own.',
    (sent, d) => _refuses(d) && sent.head.contains(RegExp('\n[ \t]')),
  ),
  Reason(
    'a line of a head that ends with LF alone',
    'RFC 9112, 2.2 lets a server take it. A proxy in front that does not '
        'reads one line where the server reads two, so the core refuses.',
    (sent, d) => _refuses(d) && sent.hasBareLf,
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
    'A bare LF, CRs before the last LF, no digit for a size of zero, a '
        'control byte in an extension, a line of more than 1 KiB: RFC 9112, '
        '7.1 has none of them, and dart:io takes them all.',
    (sent, d) =>
        _refuses(d) &&
        const {
          Odd.bareLf,
          Odd.manyCrs,
          Odd.noSize,
          Odd.control,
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
    'a length as received',
    'ServerTransportExchange.headers: each value as received. dart:io '
        'writes a length without its zeros.',
    (sent, d) {
      if (d.kind != Kind.headers || d.header != 'content-length') return false;
      final io = d.io!.headers[d.header] ?? const [];
      final core = d.core!.headers[d.header] ?? const [];
      return io.length == 1 &&
          core.length == 1 &&
          int.parse(io.single) == int.parse(core.single);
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
    'the word upgrade in Connection',
    'RFC 9110, 7.8: a server may ignore the Upgrade. dart:io would stop '
        'reading HTTP at that word, so for any protocol but websocket it is '
        'taken out before dart:io reads the head. The core gives the field '
        'as received.',
    (sent, d) {
      if (d.kind != Kind.headers || d.header != 'connection') return false;
      if (!sent.asksToUpgrade || sent.asksForWebSocket) return false;
      List<String> others(List<String>? values) => [
        for (final word in (values ?? const <String>[]).join(',').split(','))
          if (word.trim().toLowerCase() case final it
              when it.isNotEmpty && it != 'upgrade')
            it,
      ];
      return others(d.io!.headers[d.header]).join(',') ==
          others(d.core!.headers[d.header]).join(',');
    },
  ),
  Reason(
    'the word upgrade counts in the head',
    'The limits on a head count what the application gets: for dart:io '
        'without the word upgrade, and what goes with it, 256 bytes at most. '
        'Said in the guide.',
    (sent, d) =>
        _refuses(d) &&
        sent.asksToUpgrade &&
        !sent.asksForWebSocket &&
        d.coreAnswer?.status == 431 &&
        sent.fields.fold(
              sent.requestLine.length,
              (size, field) => size + field.$1.length + field.$2.length,
            ) <=
            maxHeadBytes + 256,
  ),
  Reason(
    'the body of a request that asks for a WebSocket',
    'RFC 9110, 7.8 and RFC 9112, 6.3: a request has the body its head '
        'names, whatever it asks for, and a server may ignore the Upgrade. '
        'So the core reads the body, and the next request where it begins. '
        'For dart:io the connection is no longer HTTP once Connection says '
        'upgrade: no body, no next request. That is left as it is for a '
        'WebSocket alone.',
    (sent, d) =>
        sent.asksToUpgrade &&
        sent.asksForWebSocket &&
        switch (d.kind) {
          Kind.body => d.io!.body == '',
          Kind.acceptsMore => d.at > sent.before,
          // It waits for the body that dart:io does not look for.
          Kind.waits => d.at > sent.before || d.io?.body == '' && sent.hasBody,
          Kind.goesOn => d.at > sent.before,
          Kind.refusesMore => d.io?.body == '' && sent.hasBody,
          _ => false,
        },
  ),
  _readAhead,
  Reason(
    'a length from 10^15 on of a body nobody reads',
    'dart:io does not read a length of 16 digits. The core gives the '
        'application the request; when it answers without the body, the '
        'connection closes and nothing is read on ("a length that nobody '
        'reads" in differential_test.dart). HTTP_MAX_BODY refuses it before.',
    (sent, d) =>
        _takesBody(d) &&
        sent
            .values('content-length')
            .any(
              (v) =>
                  (BigInt.tryParse(v.trim()) ?? BigInt.zero) >=
                  BigInt.from(10).pow(15),
            ),
  ),
  Reason(
    'a URL counts without its scheme and host',
    'HTTP_MAX_HEADER_BYTES counts a target that is a whole URL without '
        'them; the host counts in Host. Said in the guide.',
    (sent, d) =>
        d.kind == Kind.acceptsMore &&
        d.at == sent.before &&
        d.ioAnswer?.status == 431 &&
        sent.target.contains('://'),
  ),
  Reason(
    'the connection goes on',
    'RFC 9112, 9.3: keep-alive on HTTP/1.0 may be granted, and after chunks '
        'that the core read to their end the next request begins where they '
        'end, whether the application read them or not. dart:io closes '
        'after both.',
    (sent, d) =>
        const {Kind.acceptsMore, Kind.waits, Kind.goesOn}.contains(d.kind) &&
        d.at > sent.before &&
        (sent.isHttp10 && sent.connection.contains('keep-alive') ||
            sent.isChunked && sent.target.contains('ignore')),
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

bool _isUtf8(String text) {
  try {
    utf8.decode(latin1.encode(text));
    return true;
  } on FormatException {
    return false;
  }
}

/// Why [difference] is there, or `null` when the table does not know it.
Reason? reasonFor(Sent sent, Difference difference) {
  // The plain requests in front are read alike, whatever follows them, but
  // for a WebSocket.
  if (difference.kind != Kind.goAhead && difference.at < sent.before) {
    return _readAhead.fits(sent, difference) ? _readAhead : null;
  }
  for (final reason in intended) {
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
