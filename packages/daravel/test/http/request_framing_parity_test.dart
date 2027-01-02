import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/src/http/request_framing.dart';
import 'package:test/test.dart';

/// [RequestFraming] follows `dart:io`'s request parser (`_HttpParser`) over
/// the bytes of a connection. These tests hold it to that parser: the same
/// request streams go to a `dart:io` [HttpServer] with and without
/// [RequestFramingSocket], and what each served is compared.
void main() {
  // On another SDK minor this guard is skipped with its reason printed,
  // so a new stable SDK does not fail every run; the parity test below
  // still runs on every SDK. Set DARAVEL_STRICT_SDK_GUARD=1 to make it
  // fail instead.
  final sdk = RegExp(r'^(\d+)\.(\d+)\.').firstMatch(Platform.version)!;
  final otherSdk = '${sdk.group(1)}.${sdk.group(2)}' != '3.14';
  final strict = Platform.environment['DARAVEL_STRICT_SDK_GUARD'] == '1';
  test(
    'written against the request parser of Dart 3.14',
    skip: otherSdk && !strict
        ? 'RequestFraming was checked against dart:io 3.14 only: re-check it '
              'against this SDK (${Platform.version}) and update this test.'
        : false,
    () {
      // RequestFraming copies how dart:io 3.14 frames a request (header
      // folding, Transfer-Encoding tokens, Content-Length digits, chunk
      // sizes, the end of a chunked body). On another SDK minor, re-check
      // RequestFraming against sdk/lib/_http/http_parser.dart and
      // http_headers.dart of that SDK (what changed in _HttpParser, and in
      // _HttpHeaders._addContentLength and _addTransferEncoding), run the
      // parity test below for longer, and then bump this version.
      final version = RegExp(r'^(\d+)\.(\d+)\.').firstMatch(Platform.version)!;
      expect(
        '${version.group(1)}.${version.group(2)}',
        '3.14',
        reason:
            'RequestFraming was checked against the request parser of '
            'dart:io 3.14 only: re-check it against this SDK '
            '(${Platform.version}) and update this test.',
      );
    },
  );

  test('a dart:io server reads every stream alike with and without it, '
      'but for what it refuses', () async {
    // Fixed seed and count: the same streams on every run.
    final cases = _Cases(Random(20261215));
    final failures = <String>[];
    var refusals = 0;
    var ignoredUpgrades = 0;
    var escapedTargets = 0;
    var oddLines = 0;
    Future<void> check(_Case streamCase, List<Uint8List> chunks) async {
      final handed = _handOn(chunks);
      var out = _asSent(handed.bytes, streamCase.bytes);
      if (out.length < handed.bytes.length) {
        escapedTargets++;
      }
      final sent = Uint8List.fromList(streamCase.bytes);
      // An upgrade nobody serves is taken out. dart:io alone is given the
      // stream with another word in its place, of the same length, and both
      // line by line: see _serve.
      final namesUpgrade = _namesUpgrade(sent);
      final other = namesUpgrade ? await _withoutUpgrades(sent) : sent;
      // A line of chunks that dart:io takes and the framing does not: what
      // dart:io fails on stands in place of the byte that makes it so.
      final hasOddLine = _endsInOddLine(namesUpgrade ? [other] : chunks);
      if (hasOddLine) {
        oddLines++;
        out = out.sublist(0, out.length - 2);
      }
      final takenOut = !_startsWith(streamCase.bytes, out) && namesUpgrade;
      if (takenOut) {
        ignoredUpgrades++;
      }
      if (!_startsWith(streamCase.bytes, out) &&
          !takenOut &&
          !handed.marked &&
          // A NUL behind the first byte of what is no header name.
          !(out.last == 0 &&
              _startsWith(streamCase.bytes, out.sublist(0, out.length - 1)))) {
        failures.add('handed on what was not sent: ${streamCase.text}');
      }
      // The framing hands on the same, however the stream is cut.
      if (namesUpgrade && !_isSame(_handOn(_lines(sent)).bytes, handed.bytes)) {
        failures.add('cut otherwise, handed on otherwise: ${streamCase.text}');
      }
      final [unescaped, framed] = await Future.wait([
        _serve(
          namesUpgrade ? _lines(other) : chunks,
          framed: false,
          isPatient: namesUpgrade,
        ),
        _serve(
          namesUpgrade ? _lines(sent) : chunks,
          framed: true,
          isPatient: namesUpgrade,
        ),
      ]);
      final plain = _Served(
        [for (final it in unescaped.records) _escapedOnce(it)],
        unescaped.output,
        timedOut: unescaped.timedOut,
      );
      if (framed.records.any((r) => r.startsWith('REFUSED'))) {
        refusals++;
      }
      failures.addAll(
        _differences(streamCase, plain, framed, hasOddLine: hasOddLine).map(
          (failure) =>
              '$failure\n  stream: ${streamCase.text}\n'
              '  dart:io: ${plain.records}\n  framed: ${framed.records}',
        ),
      );
    }

    // Some at once: behind a text that is no request `dart:io` stops reading
    // before it ends the connection, and the client has its second to take the
    // answer before, whether it is there or not.
    var n = 0;
    Future<void> lane() async {
      while (n++ < 10000 && failures.length <= 5) {
        final streamCase = cases.next();
        await check(streamCase, cases.split(streamCase.bytes));
      }
    }

    await Future.wait([for (var i = 0; i < 32; i++) lane()]);
    expect(failures, isEmpty, reason: failures.take(5).join('\n\n'));
    // The streams do hold what it refuses.
    expect(refusals, greaterThan(100));
    expect(ignoredUpgrades, greaterThan(100));
    expect(escapedTargets, greaterThan(10));
    expect(oddLines, greaterThan(100));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('an upgrade that is not taken out, and names like those that this file '
      'puts in, are read alike as well', () async {
    for (final sent in [
      // More than the framing takes out of a head.
      'GET /a HTTP/1.1\r\nHost: x\r\nConnection: ${'upgrade,' * 40}\r\n\r\n',
      'GET /upgrade HTTP/1.1\r\nHost: x\r\nConnection: x000000, upgrade\r\n\r\n',
      'POST /a HTTP/1.1\r\nHost: x\r\nContent-Length: 7\r\n\r\nupgrade'
          'GET /b HTTP/1.1\r\nHost: x\r\nConnection: x000000, x000001, upgrade\r\n'
          '\r\n',
    ]) {
      final bytes = latin1.encode(sent);
      final plain = await _serve(
        _lines(await _withoutUpgrades(bytes)),
        framed: false,
        isPatient: true,
      );
      final framed = await _serve(_lines(bytes), framed: true, isPatient: true);
      expect(framed.records, isNotEmpty);
      expect(framed.records, plain.records, reason: sent);
    }
  });

  test('a request that may be answered without dart:io is one that dart:io '
      'serves, and it reads the next one of the connection', () async {
    const next = 'GET /next HTTP/1.1\r\nHost: x\r\n\r\n';
    final failures = <String>[];
    var alike = 0;
    var ended = 0;
    final cases = _heads(Random(20261224)).toList();
    for (final head in cases) {
      final bytes = Uint8List.fromList(latin1.encode(head));
      final mayAnswer =
          RequestFraming().takeWhole(bytes).isWhole && _isPath(head);
      final served = await _serve([
        Uint8List.fromList([...bytes, ...latin1.encode(next)]),
      ], framed: false);
      final isKept =
          served.records.length == 2 &&
          served.records.last.startsWith('GET /next ') &&
          !served.records.first.contains('BODYERROR');
      if (mayAnswer && !isKept) {
        failures.add('${jsonEncode(head)}\n  dart:io: ${served.records}');
      }
      alike += mayAnswer && isKept ? 1 : 0;
      ended += !mayAnswer && !isKept ? 1 : 0;
    }
    expect(
      failures,
      isEmpty,
      reason:
          '${failures.length} of ${cases.length}\n'
          '${failures.take(40).join('\n')}',
    );
    // The heads are of both kinds.
    expect(alike, greaterThan(1000));
    expect(ended, greaterThan(1000));
  }, timeout: const Timeout(Duration(minutes: 5)));

  // dart:io says so in an assert alone, which a compiled server has not.
  test('a header name that begins with no token character ends the '
      'connection, whether asserts run or not', () async {
    for (final head in [
      'GET /a HTTP/1.1\r\n Transfer-Encoding: chunked\r\nHost: x\r\n\r\n',
      'GET /a HTTP/1.1\r\n\tX: 1\r\nHost: x\r\n\r\n',
      'GET /a HTTP/1.1\r\n:X: 1\r\nHost: x\r\n\r\n',
      'GET /a HTTP/1.1\r\nHost: x\r\n(X: 1\r\n\r\n',
      'GET /a HTTP/1.1\r\nHost: x\r\n\xe9X: 1\r\n\r\n',
      'GET /a HTTP/1.1\r\nHost: x\r\n\x01X: 1\r\n\r\n',
    ]) {
      for (final cut in [head.length, 1]) {
        final bytes = latin1.encode('${head}GET /b HTTP/1.1\r\n\r\n');
        final served = await _serve([
          for (var i = 0; i < bytes.length; i += cut)
            Uint8List.fromList(bytes.sublist(i, min(bytes.length, i + cut))),
        ], framed: true);
        expect(served.records, isEmpty, reason: jsonEncode(head));
        expect(served.timedOut, isFalse);
      }
      final bytes = Uint8List.fromList(latin1.encode(head));
      final (:handed, :isWhole) = RequestFraming().takeWhole(bytes);
      expect(isWhole, isFalse);
      // The byte that begins the name, and one that dart:io fails on.
      expect(handed!.last, 0);
      expect(_startsWith(bytes, handed.sublist(0, handed.length - 1)), isTrue);
      expect(handed.length, lessThan(bytes.length));
    }
  });

  test('a head larger than dart:io takes is left to it', () {
    Uint8List head(int length) {
      const start = 'GET /a HTTP/1.1\r\nX: ';
      return latin1.encode(
        '$start${'a' * (length - start.length - 4)}\r\n\r\n',
      );
    }

    const limit = 1024 * 1024;
    expect(RequestFraming().takeWhole(head(limit - 1)).isWhole, isTrue);
    expect(RequestFraming().takeWhole(head(limit)).isWhole, isFalse);
  });
}

/// [bytes], handed on of [sent], with each byte past ASCII that is
/// percent-encoded in them, as in a target, as it was sent.
Uint8List _asSent(Uint8List bytes, List<int> sent) {
  final out = BytesBuilder();
  var at = 0;
  for (final byte in sent) {
    if (at >= bytes.length) {
      break;
    }
    final escape = '%${byte.toRadixString(16).toUpperCase()}';
    if (bytes[at] != byte &&
        byte >= 0x80 &&
        at + 3 <= bytes.length &&
        latin1.decode(bytes.sublist(at, at + 3)) == escape) {
      out.addByte(byte);
      at += 3;
    } else {
      out.addByte(bytes[at++]);
    }
  }
  return (out..add(bytes.sublist(at))).takeBytes();
}

/// [record] of dart:io alone, which reads such a byte as a character and
/// encodes that in UTF-8 (`%C3%A9` for 0xE9), with the byte encoded.
String _escapedOnce(String record) => record.replaceAllMapped(
  RegExp('%C([23])%([89AB][0-9A-F])'),
  (it) =>
      '%${(int.parse(it[2]!, radix: 16) + (it[1] == '3' ? 0x40 : 0)).toRadixString(16).toUpperCase()}',
);

/// Whether the target of [head] is a path: the engine leaves any other to
/// `dart:io` ([ServerEngine]).
bool _isPath(String head) {
  final at = head.indexOf(' ') + 1;
  return head.startsWith('/', at) && !head.startsWith('//', at);
}

/// Whole requests, most of them malformed in some way.
Iterable<String> _heads(Random random) sync* {
  String every(int byte) => String.fromCharCode(byte);
  for (var byte = 0; byte < 256; byte++) {
    final b = every(byte);
    yield 'GET /a HTTP/1.1\r\n${b}X: 1\r\nHost: x\r\n\r\n';
    yield 'GET /a HTTP/1.1\r\nHost: x\r\n${b}X: 1\r\n\r\n';
    yield 'GET /a HTTP/1.1\r\nHost: x\r\nX${b}Y: 1\r\n\r\n';
    yield 'GET /a HTTP/1.1\r\nHost: x\r\nX$b: 1\r\n\r\n';
    yield 'GET /a HTTP/1.1\r\nHost: x\r\nX: ${b}1\r\n\r\n';
    yield 'GET /a HTTP/1.1\r\nHost: x\r\nX: 1${b}1\r\n\r\n';
    yield 'GET /a HTTP/1.1\r\nHost: x\r\nX: 1$b\r\n\r\n';
    yield 'GET /a HTTP/1.1\r\nHost: x$b\r\n\r\n';
    yield 'GET /a HTTP/1.1\r\nConnection: keep-alive$b\r\n\r\n';
    yield 'GET /a HTTP/1.1\r\nConnection: ${b}keep-alive\r\n\r\n';
    yield 'POST /a HTTP/1.1\r\nTransfer-Encoding$b: chunked\r\n\r\n'
        '0\r\n\r\n';
    yield 'POST /a HTTP/1.1\r\n${b}Transfer-Encoding: chunked\r\n\r\n';
    yield 'POST /a HTTP/1.1\r\nTransfer-Encoding: chunked$b\r\n\r\n'
        '0\r\n\r\n';
    yield 'POST /a HTTP/1.1\r\nTransfer-Encoding: ${b}chunked\r\n\r\n'
        '0\r\n\r\n';
    yield 'POST /a HTTP/1.1\r\nContent-Length$b: 2\r\n\r\nhi';
    yield 'POST /a HTTP/1.1\r\nContent-Length: 2$b\r\n\r\nhi';
    yield 'POST /a HTTP/1.1\r\nContent-Length: ${b}2\r\n\r\nhi';
    yield '${b}GET /a HTTP/1.1\r\nHost: x\r\n\r\n';
    yield 'G${b}ET /a HTTP/1.1\r\nHost: x\r\n\r\n';
    yield 'H${b}ET /a HTTP/1.1\r\nHost: x\r\n\r\n';
    yield 'GET$b /a HTTP/1.1\r\nHost: x\r\n\r\n';
    yield 'GET /a${b}b HTTP/1.1\r\nHost: x\r\n\r\n';
    yield 'GET /a?$b HTTP/1.1\r\nHost: x\r\n\r\n';
    yield 'GET /a?%$b HTTP/1.1\r\nHost: x\r\n\r\n';
    yield 'GET /a HTTP/1.1$b\r\nHost: x\r\n\r\n';
    yield 'GET /a HTTP/1.$b\r\nHost: x\r\n\r\n';
    yield 'GET /a HTTP/1.1\r$b\nHost: x\r\n\r\n';
    yield 'GET /a HTTP/1.1\r\nHost: x\r$b\r\n\r\n';
    yield 'GET /a HTTP/1.1\r\nHost: x\r\n\r$b\n';
    yield 'GET /a HTTP/1.1\r\nHost: x\r\n${b}folded\r\n\r\n';
    yield 'POST /a HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n'
        '1$b\r\nx\r\n0\r\n\r\n';
    yield 'POST /a HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n'
        '1\r\nx\r\n0\r\n$b\r\n';
  }
  const starts = [
    'GET /a HTTP/1.1', 'POST /a HTTP/1.1', 'GET /a HTTP/1.0', //
    'GET /a HTTP/1.2', 'GET /a HTTP/2.0', 'GET /a http/1.1', 'GET /a',
    'GET  /a HTTP/1.1', 'GET /a  HTTP/1.1', 'GET /a HTTP/1.1 ', 'GET',
    'GET http://x/a HTTP/1.1', 'GET http://x:y/a HTTP/1.1',
    'GET http://[x/a HTTP/1.1', 'GET //x:y/a HTTP/1.1', 'GET * HTTP/1.1',
    'OPTIONS * HTTP/1.1', 'CONNECT x:80 HTTP/1.1', 'GET a:b HTTP/1.1',
    'GET :b HTTP/1.1', 'GET /a:b@c HTTP/1.1', 'GET /a?[%zz HTTP/1.1',
    'GET /a#b HTTP/1.1', 'HTTP/1.1 200 OK', 'HTT /a HTTP/1.1',
    'get /a HTTP/1.1', 'HEAD /a HTTP/1.1', '',
  ];
  const fields = [
    'Host: x', 'Host: x:y', 'Host:', 'Host: [::1', 'Host : x', ' Host: x', //
    'Content-Length: 2', 'Content-Length:2', 'Content-Length: 02',
    'Content-Length: +2', 'Content-Length: 2, 2', 'Content-Length:',
    'Content-Length: 1234567890123456', 'Content-Length: 0',
    'Content-Length : 2', ' Content-Length: 2', 'Content-Length: \x0b2',
    'Transfer-Encoding: chunked', 'Transfer-Encoding : chunked',
    ' Transfer-Encoding: chunked', '\tTransfer-Encoding: chunked',
    'Transfer-Encoding\x00: chunked', 'Transfer-Encoding: chunked\x00',
    'Transfer-Encoding: \x0bchunked', 'Transfer-Encoding: identity',
    'Transfer-Encoding: gzip, chunked', 'Transfer-Encoding: chunked, gzip',
    'Transfer-Encoding:', 'Transfer-Encoding: chunked;q=1',
    'Transfer_Encoding: chunked', 'Transfer-Encoding', 'Transfer-Encoding;: x',
    'Connection: keep-alive', 'Connection: close', 'Connection: Close, x',
    'Connection: upgrade', 'Connection:', 'Connection: x', 'Connection : close',
    'Upgrade: websocket', 'X: a\x00b', 'X: a\x01b', 'X: a\x7fb', 'X: \xff',
    'X\xff: a', 'X\x7f: a', 'X(: a', 'X Y: a', ': a', '::', 'X', '',
    'X: a\r\n b', 'X:\r\n\tb', 'X: a\r\n Transfer-Encoding: chunked',
    'X: a\rb', 'X: a\r', 'Expect: 100-continue', 'Date: x', 'Cookie: ;=,',
    'Content-Type: ;;', 'If-Modified-Since: x', 'Expires: x',
  ];
  const bodies = ['', '', 'hi', '2\r\nhi\r\n0\r\n\r\n', '0\r\n\r\n'];
  T pick<T>(List<T> all) => all[random.nextInt(all.length)];
  String end() => random.nextInt(8) == 0 ? '\n' : '\r\n';
  for (final start in starts) {
    for (final field in fields) {
      for (final body in bodies.skip(1)) {
        yield '$start\r\n$field\r\n\r\n$body';
      }
    }
  }
  for (final one in fields) {
    for (final other in fields) {
      yield 'POST /a HTTP/1.1\r\n$one\r\n$other\r\n\r\n${pick(bodies)}';
    }
  }
  for (var i = 0; i < 10000; i++) {
    final start = random.nextInt(4) == 0 ? pick(starts) : 'POST /a HTTP/1.1';
    final lines = [for (var n = random.nextInt(4); n > 0; n--) pick(fields)];
    var head = '$start${end()}${lines.map((l) => '$l${end()}').join()}${end()}';
    for (var n = random.nextInt(3); n > 0 && head.isNotEmpty; n--) {
      final at = random.nextInt(head.length);
      head =
          head.substring(0, at) +
          every(random.nextInt(256)) +
          head.substring(at + random.nextInt(2));
    }
    yield '$head${pick(bodies)}';
  }
}

/// What [RequestFraming] hands on of [chunks], and whether it marked a
/// refused head in it.
({Uint8List bytes, bool marked}) _handOn(List<Uint8List> chunks) {
  final framing = RequestFraming();
  final out = BytesBuilder();
  for (final chunk in chunks) {
    if (framing.take(chunk) case final handed?) {
      out.add(handed);
    }
  }
  if (framing.flush() case final held?) {
    out.add(held);
  }
  final bytes = out.takeBytes();
  return (
    bytes: bytes,
    marked: latin1.decode(bytes).contains(RequestFraming.marker),
  );
}

/// Whether [bytes] name `upgrade` in any place, a header or not.
bool _namesUpgrade(List<int> bytes) =>
    _upgradeWord.hasMatch(latin1.decode(bytes));

final RegExp _upgradeWord = RegExp('upgrade', caseSensitive: false);

/// Stands for an `upgrade` that nobody serves in what `dart:io` alone gets.
const _otherWord = 'xpgrade';

/// [bytes] with [_otherWord] for each `upgrade` that makes `dart:io` take a
/// request for an upgrade which is to no WebSocket, or [bytes] themselves.
///
/// `dart:io` says itself which request that is, the last it reads, and which
/// words: those it names as an option of `Connection` when each has a name of
/// its own. So nothing here has to read a head as it does.
///
/// The framing leaves an upgrade in where more than 256 bytes would go with it
/// and no body gets lost: there it stays here as well.
Future<Uint8List> _withoutUpgrades(Uint8List bytes) async {
  final probe = _unusedLetter(bytes);
  var now = bytes;
  while (true) {
    final heads = (await _serve(
      _lines(now),
      framed: false,
      isPatient: true,
    )).heads;
    if (heads.isEmpty || !heads.last.isUpgrade || heads.last.isToWebSocket) {
      return now;
    }
    final end = heads.last.end;
    final start = heads.length > 1 ? heads[heads.length - 2].end : 0;
    if (end - start > 256 && !heads.last.hasBody) {
      final framed = await _serve(_lines(bytes), framed: true, isPatient: true);
      if (framed.heads.length == heads.length && framed.heads.last.isUpgrade) {
        return now;
      }
    }
    final text = latin1.decode(now);
    final places = [
      for (final it in _upgradeWord.allMatches(text.substring(start, end)))
        start + it.start,
    ];
    String name(int i) => '$probe${'$i'.padLeft(_otherWord.length - 1, '0')}';
    Uint8List renamed(Map<int, String> names) {
      final out = Uint8List.fromList(now);
      names.forEach((at, name) => out.setAll(at, latin1.encode(name)));
      return out;
    }

    final named = (await _serve(
      _lines(renamed({for (final (i, at) in places.indexed) at: name(i)})),
      framed: false,
      isPatient: true,
    )).heads.singleWhere((head) => head.end == end);
    now = renamed({
      for (final (i, at) in places.indexed)
        if (named.options.contains(name(i))) at: _otherWord,
    });
  }
}

/// A letter that stands before no six digits in [bytes].
String _unusedLetter(Uint8List bytes) {
  final text = latin1.decode(bytes).toLowerCase();
  return 'abcdefghijklmnopqrstuvwxyz'
      .split('')
      .firstWhere((letter) => !text.contains(RegExp('$letter[0-9]{6}')));
}

/// [bytes], cut behind each LF: where a head ends, a piece does.
List<Uint8List> _lines(Uint8List bytes) {
  final lines = <Uint8List>[];
  var start = 0;
  for (var i = 0; i < bytes.length; i++) {
    if (bytes[i] == 10 || i == bytes.length - 1) {
      lines.add(Uint8List.sublistView(bytes, start, start = i + 1));
    }
  }
  return lines;
}

bool _isSame(List<int> one, List<int> other) =>
    one.length == other.length && _startsWith(one, other);

bool _startsWith(List<int> whole, List<int> prefix) {
  if (prefix.length > whole.length) {
    return false;
  }
  for (var i = 0; i < prefix.length; i++) {
    if (whole[i] != prefix[i]) {
      return false;
    }
  }
  return true;
}

/// Whether what is handed on of [chunks], of which no upgrade is taken out,
/// ends with a CR and a NUL that were not sent there.
bool _endsInOddLine(List<Uint8List> chunks) {
  final sent = [for (final chunk in chunks) ...chunk];
  final out = _asSent(_handOn(chunks).bytes, sent);
  final at = out.length - 2;
  return at >= 0 &&
      out[at] == 13 &&
      out[at + 1] == 0 &&
      !_startsWith(sent, out);
}

/// How [framed] (through [RequestFramingSocket]) differs from [plain]
/// (`dart:io` alone) where it must not. With [hasOddLine] the body of a
/// request ends in the middle, and the connection with it.
List<String> _differences(
  _Case streamCase,
  _Served plain,
  _Served framed, {
  required bool hasOddLine,
}) {
  final failures = <String>[];
  final records = framed.records;
  final refused = records.indexWhere((r) => r.startsWith('REFUSED'));
  if (refused >= 0 && refused != records.length - 1) {
    failures.add('served after a refusal');
  }
  for (final record in records) {
    final uri = record.split(' ').elementAtOrNull(1) ?? '';
    if (!record.startsWith('REFUSED') && streamCase.isAmbiguous(uri)) {
      failures.add('an ambiguous request served: $record');
    }
  }
  if (hasOddLine && refused < 0) {
    String head(String record) => record.split(' body=').first;
    final hasFailed = records.lastOrNull?.endsWith(' BODYERROR') ?? false;
    for (final (i, record) in records.indexed) {
      final other = plain.records.elementAtOrNull(i) ?? '';
      if (record != other &&
          !(hasFailed &&
              i == records.length - 1 &&
              head(record) == head(other))) {
        failures.add('served otherwise before an odd line of its chunks');
      }
    }
    if (!hasFailed && plain.records.length > records.length) {
      failures.add('lost a request before an odd line of its chunks');
    }
    if (framed.timedOut) {
      failures.add('an odd line of its chunks did not end the connection');
    }
    return failures;
  }
  if (refused < 0) {
    if (plain.records.join('\n') != records.join('\n')) {
      failures.add('served otherwise without a refusal');
    } else if (plain.output != framed.output) {
      failures.add('answered otherwise without a refusal');
    }
    if (plain.timedOut != framed.timedOut) {
      failures.add('the connection ended otherwise');
    }
    return failures;
  }
  for (var i = 0; i < refused; i++) {
    if (i >= plain.records.length || plain.records[i] != records[i]) {
      failures.add('served otherwise before the refusal');
      break;
    }
  }
  if (refused >= plain.records.length) {
    failures.add('refused a request dart:io never read');
  } else {
    final refusal = records[refused].split(' ');
    final read = plain.records[refused].split(' ');
    final uri = refusal.elementAtOrNull(2) ?? '';
    if (refusal.elementAtOrNull(1) != read.first ||
        uri != read.elementAtOrNull(1)) {
      failures.add('refused another request than dart:io read there');
    }
    if (streamCase.isPlain(uri)) {
      failures.add('refused a request with plain framing: $uri');
    }
  }
  return failures;
}

// ------------------------------------------------------------ the server

final class _Served {
  _Served(
    this.records,
    this.output, {
    required this.timedOut,
    this.heads = const [],
  });

  final List<String> records;

  /// The requests `dart:io` read, served or not.
  final List<_Head> heads;
  final String output;
  final bool timedOut;
}

/// A request as `dart:io` read it.
final class _Head {
  _Head(HttpRequest request, this.end)
    : options = request.headers['connection'] ?? const [],
      isToWebSocket =
          request.headers['upgrade']?.any(
            (it) => it.toLowerCase() == 'websocket',
          ) ??
          false,
      hasBody =
          request.headers.contentLength > 0 ||
          request.headers['transfer-encoding'] != null;

  /// How much of the stream had come.
  final int end;

  /// What its `Connection` names.
  final List<String> options;
  final bool isToWebSocket;

  /// Whether it announces one, which `dart:io` gives no upgrade.
  final bool hasBody;

  /// Whether `dart:io` takes it for the last, without a body.
  bool get isUpgrade => options.any((it) => it.toLowerCase() == 'upgrade');
}

/// [chunks] sent on one connection to a `dart:io` server, [framed] through
/// [RequestFramingSocket]: what it served, and what it answered.
///
/// With [isPatient] each of the [chunks], and the end, comes only once the
/// server has done with the one before. `dart:io` reads on while a request is
/// served, and when it has read an upgrade by the time an answer is written,
/// it closes the connection behind that: which requests are lost then depends
/// on how they came, and a head that was held back comes in fewer pieces. So
/// does what it has not read when the end is there, which it drops. The
/// options of `Connection` are compared as a list then (RFC 9110 §5.6.1): the
/// framing writes such a line anew.
Future<_Served> _serve(
  List<Uint8List> chunks, {
  required bool framed,
  bool isPatient = false,
}) async {
  final records = <String>[];
  final heads = <_Head>[];
  // Destroyed by the server, which is closed below.
  // ignore: close_sinks
  late final _FakeSocket socket;
  socket = _FakeSocket(
    chunks,
    progress: isPatient
        ? () => heads.length + records.length + socket.written.length
        : null,
  );
  final server = HttpServer.listenOn(
    _FakeServerSocket(framed ? RequestFramingSocket(socket) : socket),
  )..defaultResponseHeaders.clear();
  server.listen((request) {
    heads.add(_Head(request, socket.sent));
    unawaited(_handle(request, records, framed: framed, asList: isPatient));
  });
  // Three seconds, counted in looks that this isolate had: a machine that stood
  // still for as long is no connection that stays open.
  final givenUp = Completer<void>();
  var looks = 0;
  final looking = Timer.periodic(const Duration(milliseconds: 100), (_) {
    if (++looks == 30) {
      givenUp.complete();
    }
  });
  await Future.any([socket.destroyed.future, givenUp.future]);
  looking.cancel();
  final timedOut = !socket.destroyed.isCompleted;
  await Future<void>.delayed(Duration.zero);
  unawaited(server.close(force: true).catchError((Object _) {}));
  final output = latin1
      .decode(socket.written.takeBytes())
      .split('\r\n')
      .where((line) => !line.toLowerCase().startsWith('date:'))
      .join('\r\n');
  return _Served(records, output, timedOut: timedOut, heads: heads);
}

Future<void> _handle(
  HttpRequest request,
  List<String> records, {
  required bool framed,
  required bool asList,
}) async {
  if (framed && RequestFraming.isRefused(request)) {
    records.add('REFUSED ${request.method} ${request.uri}');
    try {
      await request.drain<void>();
      request.response
        ..statusCode = 400
        ..headers.set('connection', 'close')
        ..write('refused');
      await request.response.close();
    } on Object {
      // The connection is gone.
    }
    return;
  }
  final headers = <String>[];
  request.headers.forEach((name, values) {
    if (asList && name == 'connection') {
      final options = values
          .map((it) => it.trimLeft())
          .where((it) => it.isNotEmpty && it != _otherWord);
      if (options.isNotEmpty) {
        headers.add('$name=${options.join('|')}');
      }
      return;
    }
    headers.add('$name=${values.join('|')}');
  });
  headers.sort();
  final head =
      '${request.method} ${request.uri} ${request.protocolVersion} '
      'cl=${request.headers.contentLength} '
      'ch=${request.headers.chunkedTransferEncoding} '
      'pc=${request.persistentConnection} ${headers.join(';')}';
  final body = BytesBuilder();
  var error = '';
  try {
    await request.forEach(body.add);
  } on Object {
    error = ' BODYERROR';
  }
  final bytes = body.takeBytes();
  records.add('$head body=${bytes.length}:${_hash(bytes)}$error');
  try {
    request.response.write('ok ${bytes.length}');
    await request.response.close();
  } on Object {
    // The connection is gone.
  }
}

int _hash(List<int> bytes) {
  var hash = 0x811c9dc5;
  for (final byte in bytes) {
    hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
  }
  return hash;
}

final class _FakeSocket extends Stream<Uint8List> implements Socket {
  _FakeSocket(this.chunks, {this.progress});

  final List<Uint8List> chunks;

  /// Grows with what the server does: the next chunk waits until it stays as
  /// it is. `null` for all of them at once.
  final int Function()? progress;

  /// How many bytes have been given to the server.
  int sent = 0;
  final BytesBuilder written = BytesBuilder();
  final Completer<void> destroyed = Completer<void>();
  final Completer<void> _done = Completer<void>();
  bool _destroyed = false;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final controller = StreamController<Uint8List>();
    if (progress case final progress?) {
      unawaited(() async {
        for (final chunk in chunks) {
          if (_destroyed) {
            break;
          }
          sent += chunk.length;
          controller.add(chunk);
          for (var (quiet, before) = (0, -1); quiet < 3;) {
            await Future<void>.delayed(Duration.zero);
            final now = progress();
            quiet = now == before ? quiet + 1 : 0;
            before = now;
          }
        }
        await controller.close();
      }());
    } else {
      chunks.forEach(controller.add);
      unawaited(controller.close());
    }
    return controller.stream
        .where((_) => !_destroyed)
        .listen(
          onData,
          onError: onError,
          onDone: onDone,
          cancelOnError: cancelOnError,
        );
  }

  @override
  Encoding encoding = latin1;

  @override
  void add(List<int> data) => written.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.forEach(add);

  @override
  Future<void> close() {
    if (!_done.isCompleted) {
      _done.complete();
    }
    return _done.future;
  }

  @override
  void destroy() {
    _destroyed = true;
    if (!_done.isCompleted) {
      _done.complete();
    }
    if (!destroyed.isCompleted) {
      destroyed.complete();
    }
  }

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> flush() => Future<void>.value();

  @override
  void write(Object? object) => add(utf8.encode('$object'));

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      write(objects.join(separator));

  @override
  void writeCharCode(int charCode) => add([charCode]);

  @override
  void writeln([Object? object = '']) => write('$object\n');

  @override
  int get port => 80;

  @override
  int get remotePort => 1234;

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  InternetAddress get remoteAddress => InternetAddress.loopbackIPv4;

  @override
  bool setOption(SocketOption option, bool enabled) => true;

  @override
  Uint8List getRawOption(RawSocketOption option) => option.value;

  @override
  void setRawOption(RawSocketOption option) {}
}

final class _FakeServerSocket extends Stream<Socket> implements ServerSocket {
  _FakeServerSocket(this.socket);

  final Socket socket;
  final StreamController<Socket> _connections = StreamController<Socket>();

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    _connections.add(socket);
    return _connections.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  int get port => 80;

  @override
  Future<ServerSocket> close() async {
    await _connections.close();
    return this;
  }
}

// ------------------------------------------------------------ the streams

/// One request of a stream: its bytes, its kind (in its path), and the
/// part of its head no mutation may touch.
final class _Piece {
  _Piece(this.bytes, this.kind, this.path, {this.protectedTo = -1});

  final List<int> bytes;
  final String kind;
  final String path;
  final int protectedTo;
}

/// A stream of requests, some of them mutated.
final class _Case {
  _Case(this.bytes, this.pieces, this.touched);

  final List<int> bytes;
  final List<_Piece> pieces;

  /// The paths of the requests a mutation changed.
  final Set<String> touched;

  String get text => jsonEncode(latin1.decode(bytes));

  bool _has(String path) => pieces.any((piece) => piece.path == path);

  /// A request whose framing must be refused: `Transfer-Encoding` with a
  /// `Content-Length` (in any order), or `chunked` twice, untouched.
  bool isAmbiguous(String path) =>
      _has(path) &&
      (path.startsWith('/both-') ||
          (path.startsWith('/variant-') && !touched.contains(path)));

  /// A request with plain framing, untouched.
  bool isPlain(String path) =>
      _has(path) &&
      (path.startsWith('/ok-') ||
          path.startsWith('/okcl-') ||
          path.startsWith('/okch-')) &&
      !touched.contains(path);
}

/// Request streams: plain requests, ambiguous ones, near misses, odd
/// headers and bodies, mutated a byte at a time, cut into chunks.
final class _Cases {
  _Cases(this._random);

  final Random _random;
  int _id = 0;

  T _pick<T>(List<T> items) => items[_random.nextInt(items.length)];
  bool _maybe(double chance) => _random.nextDouble() < chance;
  String _eol() => _maybe(0.1) ? '\n' : '\r\n';

  static const _headers = [
    'Accept: */*',
    'User-Agent: parity/1.0',
    'Cookie: a=b; c=d',
    'X-Long: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    'Cache-Control: no-cache',
    'Content-Type: application/octet-stream',
    'Connection: keep-alive',
    'TE: trailers',
    'Content-Language: en',
    'Cc: x',
    'Transfer-Encodin: chunked',
    'Transfer-Encodingg: chunked',
    'Content-Lengthh: 5',
    'Content-Lengt: 5',
    'Connectionx: upgrade',
    'Trailer: X-Foo',
    'Expect: 100-continue',
  ];

  static const _codings = [
    'chunked', 'Chunked', 'CHUNKED', ' chunked ', 'gzip, chunked', //
    'chunked,', ',chunked', 'chunked, ', 'identity', 'gzip',
    'chunked, chunked', 'chunked , chunked', 'chunked,chunked',
    'chunked\x0b', '\x0bchunked', 'chunked\t', 'x-chunked', 'chunked;q=1',
    '', ' ', 'chunked,,', ',,chunked', 'gzip,\r\n chunked', 'chunked\r\n ',
    '\r\n chunked', 'deflate, chunked',
  ];

  static const _lengths = [
    '0', '5', '05', '+5', '-1', ' 5', '5 ', '5,5', '', //
    '00000000000000000005', '1234567890123456', '999999999999999',
    '\x0b5', '5\r\n 5', '3', '10',
  ];

  static const _connections = [
    'keep-alive', 'close', 'upgrade', 'Upgrade', 'keep-alive, Upgrade', //
    'upgrade ,close', 'upgradex', ' upgrade', 'UPGRADE\t', 'up grade',
    // Folded values: obs-fold reads as one space, so the first is not an
    // upgrade and the second is one.
    'up\r\n grade', 'keep-alive,\r\n upgrade',
  ];

  List<int> _chunked(List<int> data) {
    final body = <int>[];
    var i = 0;
    while (i < data.length) {
      final size = min(data.length - i, 1 + _random.nextInt(40));
      var hex = size.toRadixString(16);
      if (_maybe(0.2)) {
        hex = hex.toUpperCase();
      }
      if (_maybe(0.1)) {
        hex = '000$hex';
      }
      body.addAll(latin1.encode(hex));
      if (_maybe(0.15)) {
        body.addAll(latin1.encode(_pick([';a=b', ';', ';x="q;r"', ';\t'])));
      }
      body
        ..addAll(latin1.encode(_eol()))
        ..addAll(data.sublist(i, i + size))
        ..addAll(latin1.encode(_eol()));
      i += size;
    }
    body
      ..addAll(latin1.encode(_pick(['0', '0', '000', '0;e=1'])))
      ..addAll(latin1.encode(_eol()));
    if (_maybe(0.05)) {
      body.addAll(latin1.encode('X-Trailer: 1\r\n'));
    }
    if (_maybe(0.05)) {
      body.addAll(latin1.encode('\r\r'));
    }
    body.addAll(latin1.encode(_eol()));
    return body;
  }

  List<int> _data() {
    final length = _random.nextInt(_maybe(0.1) ? 3000 : 60);
    if (_maybe(0.3)) {
      // Bodies that read like heads and chunks.
      final text = StringBuffer();
      while (text.length < length) {
        text.write(
          _pick([
            '\r\n\r\nGET /inbody HTTP/1.1\r\nTransfer-Encoding: chunked\r\n'
                'Content-Length: 3\r\n\r\n',
            '0\r\n\r\n',
            'POST /x HTTP/1.1\r\nContent-Length: 2\r\n\r\nhi',
            '\r\n',
            'abc',
          ]),
        );
      }
      return latin1.encode(text.toString());
    }
    return List<int>.generate(length, (_) => _random.nextInt(256));
  }

  _Piece _request() {
    final id = _id++;
    final kind = _pick([
      'ok', 'okcl', 'okch', 'both', 'variant', 'odd', 'odd', 'upgrade', //
      'misc', 'variant',
    ]);
    final path = '/$kind-$id';
    final method = _pick(['GET', 'POST', 'PUT', 'HEAD', 'DELETE', 'OPTIONS']);
    final version = _maybe(0.08) ? 'HTTP/1.0' : 'HTTP/1.1';
    final headers = <String>[if (_maybe(0.9)) 'Host: x'];
    for (var i = _random.nextInt(3); i > 0; i--) {
      headers.add(_pick(_headers));
    }
    var body = <int>[];
    var protect = false;
    switch (kind) {
      case 'okcl':
        body = _data();
        headers.add('Content-Length: ${body.length}');
      case 'okch':
        headers.add(
          'Transfer-Encoding: ${_pick(['chunked', 'Chunked', 'gzip, chunked'])}',
        );
        body = _chunked(_data());
      case 'both':
        protect = true;
        final data = _data();
        const coding = 'Transfer-Encoding: chunked';
        final length = 'Content-Length: ${_pick([0, 3, data.length, 50])}';
        headers.addAll(_maybe(0.5) ? [coding, length] : [length, coding]);
        body = _chunked(data);
      case 'variant':
        // Other spellings of chunked, with a length or chunked twice.
        final name = _pick([
          'Transfer-Encoding', 'transfer-encoding', 'TRANSFER-ENCODING', //
          'Transfer-encoding', 'tRANSFER-eNCODING',
        ]);
        final colon = _pick([': ', ':', ':\t', ': \t ', ':\r\n ', ': \r\n\t']);
        if (_maybe(0.5)) {
          switch (_random.nextInt(5)) {
            case 0:
              headers.add('$name${colon}chunked, chunked');
            case 1:
              headers
                // Also `chunked` after an empty list element: a list
                // still names it.
                ..add(
                  '$name$colon'
                  '${_pick(['chunked', 'Chunked', ',chunked', 'gzip,,chunked'])}',
                )
                ..add(
                  '$name$colon${_pick(['chunked', 'CHUNKED', ' chunked'])}',
                );
            case 2:
              headers.add('$name${colon}chunked\t,\tchunked');
            case 3:
              headers.add('$name${colon}chunked,\r\n chunked');
            default:
              headers.add('$name${colon}chunked, gzip, chunked');
          }
        } else {
          headers.add(
            '$name$colon'
            '${_pick(['chunked', 'gzip, chunked', 'Chunked ', 'chunked\x0b'])}',
          );
          final lengthName = _pick([
            'Content-Length',
            'content-length',
            'CONTENT-LENGTH',
          ]);
          final length =
              '$lengthName${_pick([': ', ':', ':\r\n '])}'
              '${_pick(['0', '3', '00', ' 7 ', '+3', 'abc', '', '5,5'])}';
          if (_maybe(0.5)) {
            headers.add(length);
          } else {
            headers.insert(_random.nextInt(headers.length + 1), length);
          }
        }
        body = _chunked(_data());
      case 'odd':
        for (var i = 1 + _random.nextInt(3); i > 0; i--) {
          switch (_random.nextInt(3)) {
            case 0:
              headers.add(
                '${_pick(['Transfer-Encoding', 'transfer-encoding'])}:'
                '${_pick([' ', '', '\t'])}${_pick(_codings)}',
              );
            case 1:
              headers.add(
                'Content-Length:${_pick([' ', ''])}${_pick(_lengths)}',
              );
            default:
              headers.add('Connection: ${_pick(_connections)}');
          }
        }
        headers.shuffle(_random);
        body = _maybe(0.5) ? _chunked(_data()) : _data();
      case 'upgrade':
        headers.addAll([
          'Connection: ${_pick(_connections)}',
          'Upgrade: websocket',
        ]);
        body = _maybe(0.5) ? _chunked(_data()) : [];
      case 'misc':
        switch (_random.nextInt(8)) {
          case 0:
            headers.add(
              '${_pick(['t', 'c', 'T', 'C', 'tr', 'co'])}'
              '${_pick([':', ': x', ''])}',
            );
          case 1:
            headers.add('X-Nul: a\x00b');
          case 2:
            headers.add('Transfer-Encoding : chunked');
          case 3:
            headers.add('X-Fold: a\r\n Transfer-Encoding: chunked');
          case 4:
            headers.add('Content-Length: 4\r\n\tContent-Length: 6');
          case 5:
            headers.add(' Transfer-Encoding: chunked');
          case 6:
            headers.add('X: ${'v' * (_maybe(0.5) ? 2000 : 20)}');
          default:
            headers.addAll(['Expect: 100-continue', 'Content-Length: 3']);
            body = latin1.encode('abc');
        }
    }
    final line = _pick([
      '$method $path $version',
      if (_maybe(0.05)) '$method $path ${version}xyz',
      if (_maybe(0.05)) 'CONNECT $path $version',
    ]);
    final head = StringBuffer()
      ..write(line)
      ..write(_eol());
    for (final header in headers) {
      head
        ..write(header)
        ..write(_eol());
    }
    head.write(_eol());
    final headBytes = latin1.encode(head.toString());
    return _Piece(
      [...headBytes, ...body],
      kind,
      path,
      protectedTo: protect ? headBytes.length : -1,
    );
  }

  _Case next() {
    final pieces = [
      for (var i = 1 + _random.nextInt(5); i > 0; i--) _request(),
    ];
    if (_maybe(0.4)) {
      pieces.insert(
        0,
        _Piece(latin1.encode(_pick(['\r\n', '\n', ''])), 'pre', ''),
      );
    }
    final touched = <String>{};
    final bytes = [for (final piece in pieces) List<int>.of(piece.bytes)];
    if (_maybe(0.5)) {
      for (var m = 1 + _random.nextInt(4); m > 0; m--) {
        final k = _random.nextInt(pieces.length);
        final target = bytes[k];
        if (target.isEmpty) {
          continue;
        }
        final at = _random.nextInt(target.length);
        if (at <= pieces[k].protectedTo) {
          continue;
        }
        touched.add(pieces[k].path);
        final byte = _pick([
          13, 10, 32, 9, 58, 44, 48, 97, 0, 11, 59, _random.nextInt(256), //
        ]);
        switch (_random.nextInt(4)) {
          case 0:
            target.insert(at, byte);
          case 1:
            target.removeAt(at);
          case 2:
            target[at] = byte;
          default:
            final end = min(target.length, at + 1 + _random.nextInt(20));
            target.insertAll(at, target.sublist(at, end));
        }
      }
    }
    return _Case([for (final b in bytes) ...b], pieces, touched);
  }

  /// [bytes] cut whole, a byte at a time, or in pieces of up to 5, 64 or
  /// 4096 bytes.
  List<Uint8List> split(List<int> bytes) {
    final mode = _random.nextInt(5);
    final chunks = <Uint8List>[];
    var i = 0;
    while (i < bytes.length) {
      final size = switch (mode) {
        0 => bytes.length,
        1 => 1,
        2 => 1 + _random.nextInt(5),
        3 => 1 + _random.nextInt(64),
        _ => 1 + _random.nextInt(4096),
      };
      final end = min(bytes.length, i + size);
      chunks.add(Uint8List.fromList(bytes.sublist(i, end)));
      i = end;
    }
    return chunks;
  }
}
