// Requests put together at random from the parts two parsers disagree on.
import 'dart:convert';
import 'dart:math';

import 'differential_cases.dart';

/// The case with number [n] of [seed], and where it is cut: the same on
/// every run, whatever ran before it.
(Case, List<int>) generated(int seed, int n) {
  final random = Random(seed * 1000003 + n);
  final build = _Builder(random);
  final one = Case(
    'seed $seed, number $n',
    build.request(),
    before: [
      for (var i = random.nextInt(8) - 5; i > 0; i--)
        latin1.encode(random.nextBool() ? get('/before') : _plainPost),
    ],
  );
  final cuts = {
    if (random.nextInt(3) > 0)
      for (var i = random.nextInt(4); i > 0; i--)
        1 + random.nextInt(one.all.length + second.length - 1),
  }.toList()..sort();
  return (one, cuts);
}

final String _plainPost = post('Content-Length: 5\r\n', 'hello');

final class _Builder {
  _Builder(this._random) : _calm = const [1, 4, 4, 15][_random.nextInt(4)];

  final Random _random;

  /// How much rarer than in the worst requests something odd is in this
  /// one: with one oddity to a request its effect is not hidden by others.
  final int _calm;

  T _of<T>(List<T> list) => list[_random.nextInt(list.length)];
  bool _in(int n) => _random.nextInt(n * _calm) == 0;

  /// Mostly CR LF.
  String get _end => _in(25) ? _of(['\n', '\r', '\r\r\n', '\n\r', '']) : '\r\n';

  /// Mostly nothing.
  String get _space => _in(12) ? _of([' ', '\t', '  ', '\x0b', '\xa0']) : '';

  List<int> request() {
    final body = _body();
    final fields = [
      ...body.fields,
      if (!_in(20)) 'Host:$_space ${_of(['a', 'a', 'a', 'b:81', '', '[::1]'])}',
      if (_in(25)) 'Host: ${_of(['a', 'c'])}',
      if (_random.nextInt(6) == 0) 'Connection: ${_words()}',
      if (_in(25)) 'Connection: ${_words()}',
      if (_random.nextInt(12) == 0)
        'Expect: ${_of(['100-continue', '100-Continue', 'x'])}',
      if (_in(30)) 'Upgrade: ${_of(['websocket', 'h2c'])}',
      for (var i = _random.nextInt(4); i > 0; i--) _other(),
    ]..shuffle(_random);
    final text = StringBuffer()
      ..write(_in(40) ? _of(['\r\n', '\n', ' ', '\r']) : '')
      ..write(_of(_methods))
      ..write(_in(60) ? _of(['  ', '\t', '']) : ' ')
      ..write(_in(2) ? _of(_targets) : _of(['/first', '/ignore', '/now']))
      ..write(_in(60) ? _of(['  ', '\t', '']) : ' ')
      ..write(
        _in(12)
            ? _of(_versions)
            : _random.nextInt(12) == 0
            ? 'HTTP/1.0'
            : 'HTTP/1.1',
      )
      ..write(_end);
    for (final field in fields) {
      text
        ..write(field)
        ..write(_in(50) ? '$_end ' : '')
        ..write(_end);
    }
    text
      ..write(_end)
      ..write(body.bytes);
    final bytes = latin1.encode('$text').toList();
    if (_in(3)) _mutate(bytes);
    return bytes;
  }

  static const _methods = [
    'GET', 'GET', 'POST', 'POST', 'POST', 'HEAD', 'PUT', 'OPTIONS', //
    'CONNECT', 'head', 'HTTP', 'H', 'x!',
  ];
  static const _targets = [
    '/first', '/first', '/first', '/first?a=1&a=2', '/204', '/304', //
    '/500', '/stream', '/ignore', '/now', '/ws', '/a/../b', '//b/c',
    '//b/../c', '//', 'http://b/first', 'http://b', 'https://u@b/', '*',
    'a:443', '/%2e%2e/%00', '/#x', '/?', '/\xc3\xa9', '/\xe9', '?', 'x',
  ];
  static const _versions = [
    'HTTP/1.0', 'HTTP/1.0', 'HTTP/1.0', 'HTTP/1.2', 'HTTP/2.0', 'http/1.1', //
    'HTTP/1.1 ', 'HTTP/1.1x', '',
  ];

  String _words() => [
    for (var i = 1 + _random.nextInt(3); i > 0; i--)
      _of(['close', 'keep-alive', 'upgrade', 'Close', 'x', '', 'host']),
  ].join(_of([',', ', ', ' ,', ';']));

  String _other() => !_in(2)
      ? _of(['X: y', 'Accept: */*', 'x-y: z', 'Cookie: a=1'])
      : _of([
          'X: y', 'X:', 'X: y ', 'X : y', 'X\t: y', ': y', 'X', 'X: a\x00b', //
          'X: \xff', 'X\xff: y', 'X: a\x01', 'x-y: z', 'Cookie: a=1', 'Date: x',
          'Content-Type: a/b', 'Content-Type: c/d', 'X: ${'v' * 150}',
          'X: ${'v' * 157}', 'X: ${'v' * 160}', 'Transfer_Encoding: chunked',
          'X-Content-Length: 3', 'Trailer: X', 'TE: trailers', ' X: y',
        ]);

  /// A body and the fields that announce it, rightly or not.
  ({List<String> fields, String bytes}) _body() {
    switch (_random.nextInt(8)) {
      case 0:
        return (fields: [], bytes: _in(10) ? 'hello' : '');
      case 1 || 2 || 3:
        final size = _of([0, 1, 5, 5, 5, 16, 47, 48, 49, 60]);
        final body = _in(4)
            ? get('/hidden').padRight(size).substring(0, size)
            : 'b' * size;
        return (
          fields: [
            _length(size),
            if (_in(12)) _length(_of([size, size + 1, 0])),
            if (_in(15)) _coding(),
          ],
          bytes: body,
        );
      default:
        return (
          fields: [
            _coding(),
            if (_in(12)) _coding(),
            if (_in(12)) _length(_of([0, 3, 5])),
          ],
          bytes: _chunks(),
        );
    }
  }

  String _length(int size) {
    final name = _in(10) ? 'content-LENGTH' : 'Content-Length';
    final value = _in(6)
        ? _of([
            '+$size', '-$size', '0x$size', '$size, $size', '$size,', //
            '0$size', '${'0' * 16}$size', '$size $size', '$size.0', '',
            '1000000000000000', '18446744073709551${616 + size}',
            '$size\x0b', '\xa0$size',
          ])
        : '$size';
    return '$name$_space:$_space $value$_space';
  }

  String _coding() {
    final value = _in(6)
        ? _of([
            'gzip, chunked', 'chunked, gzip', 'chunked, chunked', 'xchunked', //
            'identity', 'Chunked', 'chunked,', ',chunked', 'chunked;x',
            'gzip,,chunked', '', '\x0bchunked', '\xa0chunked', '"chunked"',
            'gzip chunked',
          ])
        : 'chunked';
    return 'Transfer-Encoding$_space:$_space $value$_space';
  }

  String _chunks() {
    final text = StringBuffer();
    for (var i = _random.nextInt(4); i > 0; i--) {
      final size = _of([1, 3, 3, 10, 16, 26]);
      final data = _in(5)
          ? '0\r\n\r\n${get('/hidden')}'.padRight(size).substring(0, size)
          : 'c' * size;
      text
        ..write(_size(size))
        ..write(_end)
        ..write(data)
        ..write(_end);
    }
    if (!_in(25)) {
      text
        ..write(_size(0))
        ..write(_end);
    }
    if (_in(12)) text.write('X: y$_end');
    if (!_in(25)) text.write(_end);
    return '$text';
  }

  String _size(int size) {
    final hex = size.toRadixString(16);
    if (!_in(6)) return hex;
    return _of([
      '0$hex', '+$hex', '-$hex', '0x$hex', '$hex ', '$hex x', '$hex;a=b', //
      '$hex;', '$hex ;a', ' $hex', '${hex}g', hex.toUpperCase(), '',
      '${'0' * 20}$hex', '10000000$hex', '1000000000000000$hex',
      '$hex;"\r"', '$hex;\n',
    ]);
  }

  /// One to three bytes changed, taken out, put in or sent twice.
  void _mutate(List<int> bytes) {
    for (var i = 1 + _random.nextInt(3); i > 0 && bytes.length > 4; i--) {
      final at = _random.nextInt(bytes.length);
      final byte = _in(4) ? _random.nextInt(256) : _of(_odd);
      switch (_random.nextInt(5)) {
        case 0:
          bytes[at] = byte;
        case 1:
          bytes.insert(at, byte);
        case 2:
          bytes.removeAt(at);
        case 3:
          final to = min(bytes.length, at + 1 + _random.nextInt(12));
          bytes.insertAll(at, bytes.sublist(at, to));
        case _:
          final to = min(bytes.length, at + 1 + _random.nextInt(12));
          bytes.removeRange(at, to);
      }
    }
  }

  static final List<int> _odd = latin1.encode(
    '\r\n\r\n \t:,;0123fF+-/\x00\x0b\x7f\x80\x85\xa0\xffAx',
  );
}
