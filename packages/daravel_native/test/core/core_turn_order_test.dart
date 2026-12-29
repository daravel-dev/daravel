// The turn after a batch that is answered whole comes at once; what it brings
// is handed out through the event loop all the same.
// ignore_for_file: experimental_member_use
@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

ServerTransportResponse _whole(String text) => ServerTransportResponse(
  status: 200,
  headers: Headers(),
  bytes: utf8.encode(text),
);

String _get(int n, {bool last = false}) =>
    'GET /$n HTTP/1.1\r\nHost: a\r\n${last ? 'Connection: close\r\n' : ''}\r\n';

void main() {
  final skip = testCore() == null ? 'no library of the core' : null;

  test('the work of an answered request ends before the next one of its '
      'connection begins, and a timer has its turn', () async {
    const requests = 20;
    final said = <String>[];
    final server = await CoreTransport().bind(
      const ServeOptions(host: '127.0.0.1', port: 0),
      (exchange) {
        final n = exchange.target.path.substring(1);
        said.add('$n begins');
        unawaited(exchange.respond(_whole(n)));
        Timer.run(() => said.add('$n timer'));
        unawaited(() async {
          for (var i = 0; i < 50; i++) {
            await null;
          }
          said.add('$n ends');
        }());
      },
    );
    addTearDown(() => server.forceClose());

    final client = await Socket.connect('127.0.0.1', server.port);
    addTearDown(client.destroy);
    // All at once, so the next one is there as soon as one is answered.
    client.add(
      utf8.encode(
        [for (var n = 1; n <= requests; n++) _get(n, last: n == requests)]
            .join(),
      ),
    );
    final answers = await utf8
        .decodeStream(client)
        .timeout(const Duration(seconds: 10));

    expect('HTTP/1.1 200'.allMatches(answers), hasLength(requests));
    final work = said.where((one) => !one.endsWith('timer'));
    expect(work, [
      for (var n = 1; n <= requests; n++) ...['$n begins', '$n ends'],
    ]);
    // Not one turn after the other until no request is left.
    expect(said.indexOf('1 timer'), lessThan(said.indexOf('$requests begins')));
  }, skip: skip);

  test('a server that ends with requests fetched and not handed out hands '
      'them to nobody, and the next one serves', () async {
    final heard = <String>[];
    late ServerTransportListener first;
    final ended = Completer<void>();
    first = await CoreTransport().bind(
      const ServeOptions(host: '127.0.0.1', port: 0),
      (exchange) {
        heard.add('first ${exchange.target.path}');
        unawaited(exchange.respond(_whole('first')));
        // After the turn that follows the answer, and before what it brought
        // is handed out.
        scheduleMicrotask(() => ended.complete(first.forceClose()));
      },
    );
    final client = await Socket.connect('127.0.0.1', first.port);
    addTearDown(client.destroy);
    client.add(utf8.encode(_get(1) + _get(2) + _get(3)));
    await ended.future.timeout(const Duration(seconds: 10));

    final second = await CoreTransport().bind(
      const ServeOptions(host: '127.0.0.1', port: 0),
      (exchange) {
        heard.add('second ${exchange.target.path}');
        unawaited(exchange.respond(_whole('second')));
      },
    );
    addTearDown(() => second.forceClose());
    final other = await Socket.connect('127.0.0.1', second.port);
    addTearDown(other.destroy);
    other.add(utf8.encode(_get(4, last: true)));
    final answer = await utf8
        .decodeStream(other)
        .timeout(const Duration(seconds: 10));

    expect(answer, endsWith('second'));
    expect(heard, ['first /1', 'second /4']);
  }, skip: skip);
}
