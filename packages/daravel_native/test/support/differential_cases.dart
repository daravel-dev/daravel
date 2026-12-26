// The fixed list of requests that two parsers may read differently.
import 'dart:convert';

import 'differential.dart';

/// Bytes to send, before the second request.
final class Case {
  Case(this.name, this.bytes, {this.before = const []});

  /// [text] with each character one byte.
  Case.text(this.name, String text, {List<String> before = const []})
    : bytes = latin1.encode(text),
      before = [for (final one in before) latin1.encode(one)];

  final String name;
  final List<int> bytes;

  /// The plain requests in front of [bytes] on the connection.
  final List<List<int>> before;

  /// Everything but [second].
  late final List<int> all = [for (final one in before) ...one, ...bytes];
}

/// The second request on the connection, with an end the client can see.
final List<int> second = latin1.encode(
  'GET /second HTTP/1.1\r\nHost: b\r\nConnection: close\r\n\r\n',
);

String get(String target, [String fields = 'Host: a\r\n']) =>
    'GET $target HTTP/1.1\r\n$fields\r\n';

String post(String fields, String body, {String version = '1.1'}) =>
    'POST /first HTTP/$version\r\nHost: a\r\n$fields\r\n$body';

String _getWith(String target, String fields, String body) =>
    '${get(target, fields)}$body';

const String _chunked = 'Transfer-Encoding: chunked\r\n';
const String _abc = '3\r\nabc\r\n0\r\n\r\n';

String _chunks(String body) => post(_chunked, body);

/// A request whose size, as the engine counts it, is [size].
String _headOf(int size) {
  // GET, /limit, host, a, and the names of the fields that fill it up.
  var left = size - 'GET/limithosta'.length;
  final fields = StringBuffer('Host: a\r\n');
  for (var i = 0; left > 0; i++) {
    final value = left > 100 ? 90 : left - 2;
    fields.write('X$i: ${'v' * value}\r\n');
    left -= value + 2;
  }
  return 'GET /limit HTTP/1.1\r\n$fields\r\n';
}

final List<Case> cases = [
  // ---- the length of a body ----
  Case.text('plain GET', get('/first?a=1&b=2')),
  Case.text('length 5', post('Content-Length: 5\r\n', 'hello')),
  Case.text('length 0', post('Content-Length: 0\r\n', '')),
  Case.text(
    'GET with a length',
    '${get('/first', 'Host: a\r\nContent-Length: 3\r\n')}abc',
  ),
  Case.text(
    'length, then chunked',
    post('Content-Length: 3\r\n$_chunked', _abc),
  ),
  Case.text(
    'chunked, then length',
    post('${_chunked}Content-Length: 3\r\n', _abc),
  ),
  Case.text(
    'chunked, then length 0',
    post('${_chunked}Content-Length: 0\r\n', _abc),
  ),
  Case.text(
    'two equal lengths',
    post('Content-Length: 5\r\nContent-Length: 5\r\n', 'hello'),
  ),
  Case.text(
    'two lengths, the first shorter',
    post('Content-Length: 3\r\nContent-Length: 5\r\n', 'hello'),
  ),
  Case.text(
    'two lengths, the first longer',
    post('Content-Length: 5\r\nContent-Length: 3\r\n', 'hello'),
  ),
  for (final value in [
    '5, 5', '5,5', '3, 5', '+5', '-5', '0x5', '', ' ', '5 5', '5.0', '5e0', //
    '5;', ',5', '5,', '"5"', '0', '05', '0000000000000005',
    '00000000000000005', '000000000000000000000005', '9007199254740991',
    '9007199254740992', '999999999999999', '1000000000000000',
    '9999999999999999', '10000000000000000', '9223372036854775807',
    '9223372036854775808', '18446744073709551616', '18446744073709551621',
    '4294967301', '5\t', '\t5', ' 5', '  5  ', '5\x0b', '\x0c5', '\x005',
    '5\xa0', '\xb2', 'five',
  ])
    Case.text(
      'length "${shown(latin1.encode(value))}"',
      post('Content-Length:$value\r\n', 'hello'),
    ),
  Case.text('length in capitals', post('CONTENT-LENGTH: 5\r\n', 'hello')),
  Case.text('length_with_underscore', post('Content_Length: 5\r\n', '')),
  Case.text('folded length', post('Content-Length:\r\n 5\r\n', 'hello')),
  Case.text('length folded on', post('Content-Length: 1\r\n 0\r\n', 'hello')),

  // ---- the coding of a body ----
  for (final value in [
    ' chunked', 'chunked', ' Chunked', ' CHUNKED', '\tchunked', //
    ' chunked\t', ' chunked ', '\t \tchunked \t', ' chunked, chunked',
    ' chunked,chunked', ' xchunked', ' chunkedx', ' chunke', ' identity',
    ' identity, chunked', ' chunked, identity', ' gzip, chunked',
    ' chunked, gzip', ' gzip,\tchunked', ' chunked,', ' ,chunked',
    ' , chunked', ' gzip,,chunked', ' chunked;q=1', ' "chunked"',
    ' chunked chunked', ' gzip chunked', '', ' ', ' ,', ' \x0bchunked',
    ' \x0cchunked', ' chunked\x0b', ' \xa0chunked', ' chunked\xa0',
    ' chunked\x85', ' chunked\x00', ' \xa0chunked, chunked',
    ' \xc2\xa0chunked', ' chun\x00ked', ' trailers', ' chunked, \xa0',
  ])
    Case.text(
      'coding "${shown(latin1.encode(value))}"',
      post('Transfer-Encoding:$value\r\n', _abc),
    ),
  Case.text('chunked twice', post(_chunked + _chunked, _abc)),
  Case.text(
    'gzip and chunked on two lines',
    post('Transfer-Encoding: gzip\r\n$_chunked', _abc),
  ),
  Case.text(
    'chunked and gzip on two lines',
    post('${_chunked}Transfer-Encoding: gzip\r\n', _abc),
  ),
  Case.text(
    'chunked and an empty coding on two lines',
    post('${_chunked}Transfer-Encoding:\r\n', _abc),
  ),
  Case.text('folded coding', post('Transfer-Encoding:\r\n chunked\r\n', _abc)),
  Case.text(
    'coding folded in its list',
    post('Transfer-Encoding: gzip,\r\n chunked\r\n', _abc),
  ),
  Case.text('chunked on HTTP/1.0', post(_chunked, _abc, version: '1.0')),
  Case.text(
    'Chunked on HTTP/1.0',
    post('Transfer-Encoding: Chunked\r\n', _abc, version: '1.0'),
  ),
  Case.text(
    'chunked on HTTP/1.0 with keep-alive',
    post('${_chunked}Connection: keep-alive\r\n', _abc, version: '1.0'),
  ),
  Case.text(
    'chunked on HTTP/1.0 with a length',
    post('${_chunked}Content-Length: 3\r\n', _abc, version: '1.0'),
  ),
  Case.text(
    'coding with an underscore',
    post('Transfer_Encoding: chunked\r\n', ''),
  ),
  Case.text(
    'coding, space before the colon',
    post('Transfer-Encoding : chunked\r\n', _abc),
  ),
  Case.text('GET with chunks', '${get('/first', 'Host: a\r\n$_chunked')}$_abc'),

  // ---- the chunks ----
  Case.text('chunks', _chunks('3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n')),
  Case.text('an empty line for the last chunk', _chunks('\r\n\r\n')),
  Case.text(
    'chunks, an empty line for the last',
    _chunks('3\r\nabc\r\n\r\n\r\n'),
  ),
  Case.text('only an extension for the last chunk', _chunks(';a\r\n\r\n')),
  Case.text(
    'an extension of 2000 bytes',
    _chunks('3;${'a' * 2000}\r\nabc\r\n0\r\n\r\n'),
  ),
  Case.text('no chunk but the last', _chunks('0\r\n\r\n')),
  for (final size in [
    '3;', '3;a', '3;a=b', '3;a="b"', '3;a="\r', '3; a = b', '3;\x00', //
    '3;\x80', '3 ', '3\t', '3 ;a', '3 x', '3 3', '3  4;', '3\x0b', ' 3',
    '\t3', '+3', '-3', '0x3', '3h', '3,', '3.', '03', '0000000000000003',
    '0000000000000000000000000000000003', 'A', 'a', 'g', '', ';a',
    '7fffffff', '80000000', 'ffffffff', '100000003', '7fffffffffffffff',
    '8000000000000000', 'ffffffffffffffff', '10000000000000003',
    '1000000000000000000000000000000000003', '\xb3',
  ])
    Case.text(
      'chunk size "${shown(latin1.encode(size))}"',
      _chunks('$size\r\nabc\r\n0\r\n\r\n'),
    ),
  for (final last in [
    '00',
    '000000000000000000000',
    '0;a',
    '0 ',
    '0 x',
    '-0',
    '0x0',
    '0\t;',
  ])
    Case.text(
      'last chunk "${shown(latin1.encode(last))}"',
      _chunks('3\r\nabc\r\n$last\r\n\r\n'),
    ),
  Case.text('chunk size, bare LF', _chunks('3\nabc\r\n0\r\n\r\n')),
  Case.text('chunk size, bare CR', _chunks('3\rabc\r\n0\r\n\r\n')),
  Case.text('chunk size, two CRs', _chunks('3\r\r\nabc\r\n0\r\n\r\n')),
  Case.text('extension, bare LF', _chunks('3;a\nabc\r\n0\r\n\r\n')),
  Case.text('extension, bare CR', _chunks('3;a\rb\r\nabc\r\n0\r\n\r\n')),
  Case.text('chunk data, bare LF', _chunks('3\r\nabc\n0\r\n\r\n')),
  Case.text('chunk data, bare CR', _chunks('3\r\nabc\r0\r\n\r\n')),
  Case.text('chunk data, no line end', _chunks('3\r\nabc0\r\n\r\n')),
  Case.text('chunk data, longer', _chunks('3\r\nabcd\r\n0\r\n\r\n')),
  Case.text('chunk data, shorter', _chunks('3\r\nab\r\n0\r\n\r\n')),
  Case.text('last chunk, bare LF', _chunks('3\r\nabc\r\n0\n\r\n')),
  Case.text('last line, bare LF', _chunks('3\r\nabc\r\n0\r\n\n')),
  Case.text('last line, bare CR', _chunks('3\r\nabc\r\n0\r\n\r')),
  Case.text('last line, two CRs', _chunks('3\r\nabc\r\n0\r\n\r\r\n')),
  Case.text('all of it, bare LF', _chunks('3\nabc\n0\n\n')),
  Case.text('no last CRLF', _chunks('3\r\nabc\r\n0\r\n')),
  Case.text('no last chunk', _chunks('3\r\nabc\r\n')),
  Case.text('a trailer', _chunks('3\r\nabc\r\n0\r\nX: y\r\n\r\n')),
  Case.text('two trailers', _chunks('3\r\nabc\r\n0\r\nX: y\r\nZ: 1\r\n\r\n')),
  Case.text(
    'a length as trailer',
    _chunks('3\r\nabc\r\n0\r\nContent-Length: 5\r\n\r\n'),
  ),
  Case.text(
    'a coding as trailer',
    _chunks('3\r\nabc\r\n0\r\nTransfer-Encoding: chunked\r\n\r\n'),
  ),
  Case.text(
    'a request as trailer',
    _chunks('3\r\nabc\r\n0\r\nGET /hidden HTTP/1.1\r\nHost: a\r\n\r\n'),
  ),
  Case.text(
    'a trailer that is none',
    _chunks('3\r\nabc\r\n0\r\n\x00\x01 :\r\n\r\n'),
  ),
  Case.text('a trailer with bare LF', _chunks('3\r\nabc\r\n0\r\nX: y\n\r\n')),
  Case.text(
    'a trailer with bare CR',
    _chunks('3\r\nabc\r\n0\r\nX: y\rZ: 1\r\n\r\n'),
  ),
  Case.text('a folded trailer', _chunks('3\r\nabc\r\n0\r\nX: y\r\n z\r\n\r\n')),

  // ---- line ends ----
  Case.text('request line, bare LF', 'GET /first HTTP/1.1\nHost: a\r\n\r\n'),
  Case.text('request line, bare CR', 'GET /first HTTP/1.1\rHost: a\r\n\r\n'),
  Case.text(
    'request line, two CRs',
    'GET /first HTTP/1.1\r\r\nHost: a\r\n\r\n',
  ),
  Case.text('CR in the method', 'GE\rT /first HTTP/1.1\r\nHost: a\r\n\r\n'),
  Case.text('CR in the target', 'GET /fi\rrst HTTP/1.1\r\nHost: a\r\n\r\n'),
  Case.text('LF in the target', 'GET /fi\nrst HTTP/1.1\r\nHost: a\r\n\r\n'),
  Case.text('header, bare LF', get('/first', 'Host: a\nX: y\r\n')),
  Case.text('header, bare CR', get('/first', 'Host: a\rX: y\r\n')),
  Case.text('header, two CRs', get('/first', 'Host: a\r\r\nX: y\r\n')),
  Case.text('empty line, bare LF', 'GET /first HTTP/1.1\r\nHost: a\r\n\n'),
  Case.text('empty line, two CRs', 'GET /first HTTP/1.1\r\nHost: a\r\n\r\r\n'),
  Case.text(
    'empty line, a space',
    'GET /first HTTP/1.1\r\nHost: a\r\n \r\n\r\n',
  ),
  Case.text('all of it, bare LF, no body', 'GET /first HTTP/1.1\nHost: a\n\n'),
  Case.text(
    'a length hidden behind a bare CR',
    post('X: y\rContent-Length: 5\r\n', 'hello'),
  ),
  Case.text(
    'a length hidden behind a bare LF',
    post('X: y\nContent-Length: 5\r\n', 'hello'),
  ),
  Case.text('an empty line first', '\r\n${get('/first')}'),
  Case.text('two empty lines first', '\r\n\r\n${get('/first')}'),
  Case.text('a bare LF first', '\n${get('/first')}'),
  Case.text('a bare CR first', '\r${get('/first')}'),
  Case.text('a space first', ' ${get('/first')}'),
  Case.text(
    'a CRLF too much after a body',
    '${post('Content-Length: 5\r\n', 'hello')}\r\n',
  ),
  Case.text('a CRLF too much after the chunks', '${_chunks(_abc)}\r\n'),

  // ---- header names and values ----
  Case.text('space before the colon', get('/first', 'Host: a\r\nX : y\r\n')),
  Case.text('tab before the colon', get('/first', 'Host: a\r\nX\t: y\r\n')),
  Case.text(
    'length, space before the colon',
    post('Content-Length : 5\r\n', 'hello'),
  ),
  Case.text('host, space before the colon', get('/first', 'Host : a\r\n')),
  Case.text('empty name', get('/first', 'Host: a\r\n: y\r\n')),
  Case.text('two colons', get('/first', 'Host: a\r\n:x: y\r\n')),
  Case.text('no colon', get('/first', 'Host: a\r\nX\r\n')),
  Case.text('name with a space', get('/first', 'Host: a\r\nX y: z\r\n')),
  Case.text('NUL in a value', get('/first', 'Host: a\r\nX: a\x00b\r\n')),
  Case.text('NUL in a name', get('/first', 'Host: a\r\nX\x00: y\r\n')),
  Case.text('NUL in the target', get('/fi\x00rst')),
  Case.text('NUL in the method', 'G\x00ET /first HTTP/1.1\r\nHost: a\r\n\r\n'),
  Case.text(
    'control byte in a value',
    get('/first', 'Host: a\r\nX: a\x01b\r\n'),
  ),
  Case.text('DEL in a value', get('/first', 'Host: a\r\nX: a\x7fb\r\n')),
  Case.text('DEL in a name', get('/first', 'Host: a\r\nX\x7f: b\r\n')),
  Case.text('tab in a value', get('/first', 'Host: a\r\nX: a\tb\r\n')),
  Case.text(
    '8-bit byte in a value',
    get('/first', 'Host: a\r\nX: \xe9\xff\x80\r\n'),
  ),
  Case.text('UTF-8 in a value', get('/first', 'Host: a\r\nX: \xc3\xa9\r\n')),
  Case.text(
    'NEL and NBSP around a value',
    get('/first', 'Host: a\r\nX: \x85y\xa0\r\n'),
  ),
  Case.text('8-bit byte in a name', get('/first', 'Host: a\r\nX\xe9: y\r\n')),
  Case.text(
    '8-bit byte first in a name',
    get('/first', 'Host: a\r\n\xe9: y\r\n'),
  ),
  Case.text('every separator in a name', get('/first', 'Host: a\r\nX(: y\r\n')),
  Case.text(
    'every mark in a name',
    get('/first', "Host: a\r\nX!#\$%&'*+-.^_`|~: y\r\n"),
  ),
  Case.text('folded header', get('/first', 'Host: a\r\nX: y\r\n z\r\n')),
  Case.text('folded header, tab', get('/first', 'Host: a\r\nX: y\r\n\tz\r\n')),
  Case.text('folded, bare LF', get('/first', 'Host: a\r\nX: y\n z\r\n')),
  Case.text('fold before any header', get('/first', ' X: y\r\nHost: a\r\n')),
  Case.text('empty value', get('/first', 'Host: a\r\nX:\r\n')),
  Case.text('spaces for a value', get('/first', 'Host: a\r\nX:  \t \r\n')),
  Case.text(
    'the same header three times',
    get('/first', 'Host: a\r\nX: 1\r\nY: 2\r\nx: 3\r\nX: 1\r\n'),
  ),
  Case.text(
    'two content types',
    post(
      'Content-Type: text/plain\r\nContent-Type: application/json\r\nContent-Length: 2\r\n',
      '{}',
    ),
  ),
  Case.text('two dates', get('/first', 'Host: a\r\nDate: x\r\nDate: y\r\n')),
  Case.text(
    'expires twice',
    get('/first', 'Host: a\r\nExpires: x\r\nExpires: y\r\n'),
  ),
  Case.text(
    'if-modified-since twice',
    get(
      '/first',
      'Host: a\r\nIf-Modified-Since: x\r\nIf-Modified-Since: y\r\n',
    ),
  ),
  Case.text(
    'two cookies',
    get('/first', 'Host: a\r\nCookie: a=1\r\nCookie: b=2\r\n'),
  ),
  Case.text(
    'two authorizations',
    get('/first', 'Host: a\r\nAuthorization: x\r\nAuthorization: y\r\n'),
  ),

  // ---- the host and the target ----
  Case.text('no host', get('/first', '')),
  Case.text('no host on HTTP/1.0', 'GET /first HTTP/1.0\r\n\r\n'),
  Case.text('two hosts', get('/first', 'Host: a\r\nHost: b\r\n')),
  Case.text('two equal hosts', get('/first', 'Host: a\r\nHost: a\r\n')),
  Case.text(
    'two hosts on HTTP/1.0',
    'GET /first HTTP/1.0\r\nHost: a\r\nHost: b\r\n\r\n',
  ),
  for (final host in [
    '',
    ' ',
    'a:80',
    'a:',
    ':80',
    'a:x',
    'a:99999',
    'a/b',
    'a?b',
    'a#b',
    'a@b',
    'a b',
    'a,b',
    '[::1]',
    '[::1]:81',
    '[::1',
    '1.2.3.4',
    '1.2.3.256',
    'A.B',
    'a..b',
    'a.',
    '\xe9',
    'a\\b',
    'a_b',
  ])
    Case.text(
      'host "${shown(latin1.encode(host))}"',
      get('/first', 'Host: $host\r\n'),
    ),
  for (final target in [
    'http://a/first',
    'HTTP://A/first',
    'https://a/first',
    'http://a',
    'http://a?x',
    'http://a:80/first',
    'http://u@a/first',
    'ftp://a/first',
    'http://b/first',
    'http://b:81/first?x=1',
    'HTTP://b/first', //
    'https://b/first',
    'http://u@b/first',
    'http://u:p@b/first',
    'http://b',
    'http://b?x',
    'http:///first',
    'http:/first',
    'http:first',
    'ftp://b/first',
    'http://[::1]/first',
    'http://[::1]:81/first',
    'http://b:x/first', 'http://b\\c/first', 'javascript:alert(1)',
    '//first',
    '//B/first',
    '//b:80/first',
    '//b:/first',
    '//b?x',
    '//b',
    '//b/./first',
    '//b/first/',
    '//b/first',
    '//b/../first',
    '///first',
    '//',
    '//b:x/y',
    '//[/x',
    '//u@b/x',
    '/./first',
    '/a/../first',
    '/../first',
    '/%2e%2e/first',
    '/a/./b/../c',
    '/.//first',
    '/first?',
    '/first?a?b',
    '/first#x',
    '/first?a#x?y',
    '/#',
    '/first?a=%zz',
    '/%',
    '/%zz',
    '/%00',
    '/%0d%0a',
    '/first?a=\xe9',
    '/\xc3\xa9',
    '/\xe9',
    '/a\tb',
    '/a"b',
    '/a<b>',
    '/a{b}',
    '/a|b',
    '/a\\b',
    '/a^`',
    '/a\x7fb',
    '/a\x01b',
    '*',
    '**',
    '?a',
    'first',
    'a:80',
    'a:80/x',
    '.',
    '..',
    '/:x',
    ':x',
    '/a:b',
    '1:x',
    '[::1]:80',
    '/first;a=b',
    '/A%41',
    '/%c3%a9',
    '/%C3%A9',
    '/a+b?c+d',
    '/a//b', '/a//', '/ignore', '/204', '/304', '/500', '/stream',
  ])
    Case.text('target ${shown(latin1.encode(target))}', get(target)),
  Case.text('absolute URL without a host', get('http://b/first', '')),
  Case.text(
    'absolute URL and an empty host',
    get('http://b/first', 'Host:\r\n'),
  ),
  Case.text('OPTIONS *', 'OPTIONS * HTTP/1.1\r\nHost: a\r\n\r\n'),
  Case.text('CONNECT a:443', 'CONNECT a:443 HTTP/1.1\r\nHost: a:443\r\n\r\n'),
  Case.text(
    'CONNECT with a length',
    'CONNECT a:443 HTTP/1.1\r\nHost: a:443\r\nContent-Length: 3\r\n\r\nabc',
  ),
  Case.text('CONNECT /', 'CONNECT / HTTP/1.1\r\nHost: a\r\n\r\n'),
  Case.text('no target', 'GET HTTP/1.1\r\nHost: a\r\n\r\n'),
  Case.text(
    'two spaces before the target',
    'GET  /first HTTP/1.1\r\nHost: a\r\n\r\n',
  ),
  Case.text(
    'two spaces after the target',
    'GET /first  HTTP/1.1\r\nHost: a\r\n\r\n',
  ),
  Case.text('a space in the target', 'GET /fi rst HTTP/1.1\r\nHost: a\r\n\r\n'),
  Case.text(
    'a tab after the method',
    'GET\t/first HTTP/1.1\r\nHost: a\r\n\r\n',
  ),
  Case.text(
    'a tab after the target',
    'GET /first\tHTTP/1.1\r\nHost: a\r\n\r\n',
  ),

  // ---- the method and the version ----
  for (final method in [
    'get',
    'Post',
    'HEAD',
    'head',
    'Head',
    'H',
    'HT',
    'HTTP',
    'HTTPS',
    'HTTP/1.1',
    'HTTPx',
    'PATCH',
    'DELETE',
    'TRACE',
    'M-SEARCH',
    "!#\$%&'*+-.^_`|~",
    'G(T',
    'G,T',
    'G"T',
    '\xe9',
    'GET\x7f',
    '1',
    'GETGETGETGETGETGETGETGETGETGETGET',
  ])
    Case.text(
      'method ${shown(latin1.encode(method))}',
      '$method /first HTTP/1.1\r\nHost: a\r\n\r\n',
    ),
  for (final version in [
    'HTTP/1.0',
    'HTTP/1.2',
    'HTTP/1.9',
    'HTTP/2.0',
    'HTTP/2',
    'HTTP/0.9',
    'HTTP/1',
    'HTTP/1.',
    'HTTP/01.1',
    'HTTP/1.10',
    'HTTP/1.1 ',
    'HTTP/1.1 x',
    'HTTP/1.1x',
    'HTTP/1.1\t',
    'http/1.1',
    'HTTP/11',
    'HTTP 1.1',
    'HTTPS/1.1',
    '',
    'HTTP/1.1\x00',
  ])
    Case.text(
      'version "${shown(latin1.encode(version))}"',
      'GET /first $version\r\nHost: a\r\n\r\n',
    ),
  Case.text('HTTP/0.9', 'GET /first\r\n'),
  Case.text(
    'the preface of HTTP/2',
    'PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n\x00\x00\x00\x04\x00\x00\x00\x00\x00',
  ),
  Case.text(
    'h2c',
    get(
      '/first',
      'Host: a\r\nUpgrade: h2c\r\nHTTP2-Settings: AAMAAABkAAQAAP__\r\nConnection: Upgrade, HTTP2-Settings\r\n',
    ),
  ),
  Case.text('a TLS hello', '\x16\x03\x01\x00\x05\x01\x00\x00\x01\x03\r\n\r\n'),

  // ---- keeping the connection ----
  for (final value in [
    'close',
    'Close',
    'keep-alive',
    'close, keep-alive',
    'keep-alive, close',
    'x, close',
    'closed',
    'close;x',
    '',
    ',',
    'a, b, c',
    'a,b , c',
    ',a',
    'content-length',
    'transfer-encoding',
    'host',
    '\xa0close',
  ])
    Case.text(
      'connection "${shown(latin1.encode(value))}"',
      get('/first', 'Host: a\r\nConnection: $value\r\n'),
    ),
  Case.text(
    'two connection lines',
    get('/first', 'Host: a\r\nConnection: x\r\nConnection: close\r\n'),
  ),
  Case.text(
    'close, then keep-alive',
    get('/first', 'Host: a\r\nConnection: close\r\nConnection: keep-alive\r\n'),
  ),
  Case.text(
    'HTTP/1.0 keep-alive',
    'GET /first HTTP/1.0\r\nHost: a\r\nConnection: keep-alive\r\n\r\n',
  ),
  Case.text(
    'HTTP/1.0 keep-alive and close',
    'GET /first HTTP/1.0\r\nHost: a\r\nConnection: keep-alive, close\r\n\r\n',
  ),
  Case.text(
    'HTTP/1.0 close and keep-alive',
    'GET /first HTTP/1.0\r\nHost: a\r\nConnection: close, keep-alive\r\n\r\n',
  ),
  Case.text(
    'HTTP/1.0 with a length',
    post(
      'Content-Length: 5\r\nConnection: keep-alive\r\n',
      'hello',
      version: '1.0',
    ),
  ),

  // ---- expecting to go on ----
  Case.text(
    'expect',
    post('Expect: 100-continue\r\nContent-Length: 5\r\n', 'hello'),
  ),
  Case.text('expect, chunked', post('Expect: 100-continue\r\n$_chunked', _abc)),
  Case.text(
    'expect in capitals',
    post('EXPECT: 100-CONTINUE\r\nContent-Length: 5\r\n', 'hello'),
  ),
  Case.text('expect without a body', post('Expect: 100-continue\r\n', '')),
  Case.text(
    'expect something else',
    post('Expect: 200-ok\r\nContent-Length: 5\r\n', 'hello'),
  ),
  Case.text(
    'expect twice',
    post('Expect: x\r\nExpect: 100-continue\r\nContent-Length: 5\r\n', 'hello'),
  ),
  Case.text(
    'expect on HTTP/1.0',
    post(
      'Expect: 100-continue\r\nContent-Length: 5\r\n',
      'hello',
      version: '1.0',
    ),
  ),
  Case.text(
    'expect, the body comes later',
    post('Expect: 100-continue\r\nContent-Length: 5\r\n', ''),
  ),
  Case.text(
    'expect, the body never comes',
    post('Expect: 100-continue\r\nContent-Length: 500\r\n', ''),
  ),
  Case.text(
    'expect, not read',
    'POST /ignore HTTP/1.1\r\nHost: a\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\n',
  ),

  // ---- the limits ----
  for (final size in [maxHeadBytes - 1, maxHeadBytes, maxHeadBytes + 1])
    Case.text('head of $size', _headOf(size)),
  for (final size in [maxLineBytes - 1, maxLineBytes, maxLineBytes + 1])
    Case.text(
      'header line of $size',
      get('/limit', 'Host: a\r\nX: ${'v' * (size - 1)}\r\n'),
    ),
  for (final size in [maxHeadBytes - 9, maxHeadBytes - 8, maxHeadBytes - 7])
    Case.text('target of $size', get('/${'v' * (size - 1)}')),
  for (final size in [
    maxHeadBytes - 9,
    maxHeadBytes - 8,
    maxHeadBytes - 7,
    // Without the scheme and the authority at the limit, and beside it.
    maxHeadBytes - 1,
    maxHeadBytes,
    maxHeadBytes + 1,
  ])
    Case.text('absolute target of $size', get('http://a/${'v' * (size - 9)}')),
  for (final count in [maxFields - 1, maxFields, maxFields + 1])
    Case.text(
      '$count headers',
      get(
        '/limit',
        'Host: a\r\n${[for (var i = 1; i < count; i++) 'X$i: y\r\n'].join()}',
      ),
    ),
  for (final count in [maxFields - 2, maxFields - 1, maxFields])
    Case.text(
      '$count words of connection',
      get(
        '/limit',
        'Host: a\r\nConnection: ${[for (var i = 0; i < count; i++) 'x$i'].join(',')}\r\n',
      ),
    ),
  Case.text(
    'head over the limit by one header twice',
    get('/limit', 'Host: a\r\n${'Date: ${'v' * 120}\r\n' * 4}'),
  ),
  for (final size in [maxBody - 1, maxBody, maxBody + 1]) ...[
    Case.text('body of $size', post('Content-Length: $size\r\n', 'b' * size)),
    Case.text(
      'chunk of $size',
      _chunks('${size.toRadixString(16)}\r\n${'b' * size}\r\n0\r\n\r\n'),
    ),
    Case.text('chunks of $size', _chunks('${'1\r\nb\r\n' * size}0\r\n\r\n')),
    Case.text(
      'body of $size, not read',
      'POST /ignore HTTP/1.1\r\nHost: a\r\nContent-Length: $size\r\n\r\n${'b' * size}',
    ),
    Case.text(
      'chunk of $size, not read',
      'POST /ignore HTTP/1.1\r\nHost: a\r\n$_chunked\r\n${size.toRadixString(16)}\r\n${'b' * size}\r\n0\r\n\r\n',
    ),
  ],

  // ---- what comes behind ----
  for (final path in ['/first', '/204', '/304', '/500', '/stream', '/ignore'])
    Case.text('HEAD $path', 'HEAD $path HTTP/1.1\r\nHost: a\r\n\r\n'),
  for (final path in ['/100', '/103', '/199', '/103-text'])
    Case.text('a handler that answers $path', get(path)),
  Case.text(
    'a handler that answers /103 on HTTP/1.0',
    'GET /103 HTTP/1.0\r\nHost: a\r\n\r\n',
  ),
  Case.text(
    'HEAD on HTTP/1.0',
    'HEAD /first HTTP/1.0\r\nHost: a\r\nConnection: keep-alive\r\n\r\n',
  ),
  Case.text(
    'stream on HTTP/1.0',
    'GET /stream HTTP/1.0\r\nHost: a\r\nConnection: keep-alive\r\n\r\n',
  ),
  Case.text(
    'POST /204 with a body',
    'POST /204 HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhello',
  ),
  Case.text(
    'POST, not read',
    'POST /ignore HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhello',
  ),
  for (final length in [
    '999999999999999',
    '1000000000000000',
    '9007199254740991',
    '9007199254740992',
  ])
    Case.text(
      'length $length, not read',
      'POST /ignore HTTP/1.1\r\nHost: a\r\nContent-Length: $length\r\n\r\nhello',
    ),
  Case.text(
    'chunks, not read',
    'POST /ignore HTTP/1.1\r\nHost: a\r\n$_chunked\r\n$_abc',
  ),
  Case.text(
    'broken chunks, not read',
    'POST /ignore HTTP/1.1\r\nHost: a\r\n$_chunked\r\nx\r\n',
  ),
  Case.text(
    'a body answered at once',
    'POST /now HTTP/1.1\r\nHost: a\r\nContent-Length: 5\r\n\r\nhello',
  ),
  Case.text(
    'chunks answered at once',
    'POST /now HTTP/1.1\r\nHost: a\r\n$_chunked\r\n$_abc',
  ),
  Case.text('three requests', get('/3'), before: [get('/1'), get('/2')]),
  Case.text(
    'chunks behind a body',
    _chunks(_abc),
    before: [post('Content-Length: 5\r\n', 'hello')],
  ),
  Case.text(
    'a refused one behind a good one',
    get('/2', 'Host: a\r\nHost: b\r\n'),
    before: [get('/1')],
  ),
  for (final value in [
    'Upgrade',
    'upgrade',
    'x, upgrade',
    'keep-alive, Upgrade',
    'upgrade, close',
    'upgraded',
  ])
    Case.text(
      'upgrade without a handler, "$value"',
      get('/first', 'Host: a\r\nConnection: $value\r\nUpgrade: websocket\r\n'),
    ),
  Case.text(
    'upgrade without a protocol',
    get('/first', 'Host: a\r\nConnection: upgrade\r\n'),
  ),
  Case.text(
    'upgrade behind two requests',
    get('/first', 'Host: a\r\nConnection: upgrade\r\n'),
    before: [get('/1'), get('/2')],
  ),
  for (final (what, before) in [
    ('a request', [get('/1')]),
    ('two requests', [get('/1'), get('/2')]),
    ('a body', [post('Content-Length: 5\r\n', 'hello')]),
    (
      'a body and a request',
      [post('Content-Length: 5\r\n', 'hello'), get('/2')],
    ),
    (
      'a request and a body',
      [get('/1'), post('Content-Length: 5\r\n', 'hello')],
    ),
  ])
    Case.text(
      'WebSocket without a handler behind $what',
      get('/first', 'Host: a\r\nConnection: upgrade\r\nUpgrade: websocket\r\n'),
      before: before,
    ),
  Case.text(
    'protocol without an upgrade',
    get('/first', 'Host: a\r\nUpgrade: websocket\r\n'),
  ),
  Case.text(
    'upgrade with a length',
    post('Connection: upgrade\r\nContent-Length: 5\r\n', 'hello'),
  ),
  Case.text(
    'upgrade that puts the head over its limit',
    get(
      '/limit',
      'Host: a\r\nConnection: upgrade\r\nUpgrade: h2c\r\n'
          'X1: ${'v' * 150}\r\nX2: ${'v' * 150}\r\nX3: ${'v' * 60}\r\n',
    ),
  ),
  Case.text(
    'upgrade with a body that never comes',
    // The second request ends its head.
    'POST /first HTTP/1.1\r\nContent-Length: 5\r\nConnection: upgrade\r\nX: ',
  ),
  Case.text(
    'upgrade with chunks',
    post('Connection: upgrade\r\n$_chunked', _abc),
  ),
  Case.text(
    'WebSocket',
    get(
      '/ws',
      'Host: a\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n',
    ),
  ),
  Case.text(
    'WebSocket with a body',
    _getWith(
      '/ws',
      'Host: a\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nContent-Length: 5\r\n',
      'hello',
    ),
  ),
  Case.text(
    'WebSocket without a key',
    get(
      '/ws',
      'Host: a\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\n',
    ),
  ),
  Case.text('WebSocket route without a handshake', get('/ws')),
];
