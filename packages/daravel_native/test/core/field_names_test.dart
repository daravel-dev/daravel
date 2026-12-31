// ignore_for_file: experimental_member_use
@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/native_core.dart';
import 'package:daravel_native/src/core/field_names.dart';
import 'package:test/test.dart';

import '../support/backend.dart';

void main() {
  test('the usual names stay, whatever an application makes up', () {
    final names = FieldNames();
    final usual = names.length;
    expect(utf8.decode(names['content-type']!.bytes), 'content-type: ');
    names.keep('x-mine');
    expect(utf8.decode(names['x-mine']!.bytes), 'x-mine: ');
    for (var i = 0; i < 10000; i++) {
      names.keep('x-$i');
    }
    expect(names.length, FieldNames.most);
    expect(names['x-0'], isNotNull);
    expect(names['x-9999'], isNull);
    expect(names['x-mine'], isNotNull);
    for (final name in ['content-type', 'set-cookie', 'x-request-id', 'vary']) {
      expect(names[name], isNotNull, reason: name);
    }
    expect(usual, lessThan(FieldNames.most ~/ 2));
  });

  test('a whole line only for a constant of the framework, itself', () {
    final names = FieldNames();
    const value = 'nosniff';
    final line = names['x-content-type-options']!.line(value);
    expect(utf8.decode(line!), 'x-content-type-options: nosniff\r\n');
    // The same text from anywhere else is checked and written as any value.
    final made = String.fromCharCodes(value.codeUnits);
    expect(names['x-content-type-options']!.line(made), isNull);
    expect(names['x-content-type-options']!.line('DENY'), isNull);
    expect(names['x-frame-options']!.line(value), isNull);
    names.keep('x-mine');
    expect(names['x-mine']!.line(value), isNull);
  });

  test('the first lines are those of these fields, whatever the answers '
      'before had', () {
    final first = FirstFields(FieldNames());
    final made = String.fromCharCodes('nosniff'.codeUnits);
    const fields = [
      ('content-type', 'application/json'),
      ('content-type', 'text/html; charset=utf-8'),
      ('x-content-type-options', 'nosniff'),
      ('cache-control', 'no-store'),
      ('x-frame-options', 'DENY'),
    ];
    final random = Random(38);
    for (var i = 0; i < 20000; i++) {
      first.begin();
      final expected = StringBuffer();
      // More of them than are kept, now and then.
      final length = random.nextInt(i % 100 == 0 ? 60 : 5);
      for (var n = 0; n < length; n++) {
        final (name, value) = fields[random.nextInt(fields.length)];
        expect(first.takes(name, value), n < FirstFields.most);
        if (n < FirstFields.most) expected.write('$name: $value\r\n');
      }
      // Not a constant, though it says the same, nor a name that has none.
      expect(first.takes('x-content-type-options', made), isFalse);
      expect(first.takes('x-mine', 'nosniff'), isFalse);
      expect(
        latin1.decode(Uint8List.sublistView(first.bytes, 0, first.length)),
        '$expected',
      );
    }
  });

  test('a long name is not kept', () {
    final names = FieldNames();
    final name = 'x${'-a' * FieldNames.longest}';
    names.keep(name);
    expect(names[name], isNull);
  });

  test('every answer has its own fields in their order', () async {
    const all = [
      ('content-type', 'application/json'),
      ('x-mine', 'nosniff'),
      ('x-content-type-options', 'nosniff'),
      ('x-frame-options', 'DENY'),
      ('cache-control', 'no-store'),
      ('x-bad', 'a\x01b'),
    ];
    final asked = <List<(String, String)>>[];
    final server = await CoreTransport().bind(
      const ServeOptions(host: '127.0.0.1', port: 0),
      (exchange) {
        final fields = [
          for (final n in exchange.target.path.substring(1).codeUnits)
            all[n - 0x30],
        ];
        ServerTransportResponse answer(Iterable<(String, String)> fields) =>
            ServerTransportResponse(
              status: 200,
              headers: Headers({
                for (final (name, value) in fields) name: value,
              }),
              bytes: utf8.encode('ok'),
              contentLength: 2,
            );
        asked.add(fields);
        try {
          exchange.respond(answer(fields));
        } on FormatException {
          // Nothing was sent, and the next begins anew.
          exchange.respond(answer(fields.where((it) => it.$1 != 'x-bad')));
        }
      },
    );
    addTearDown(server.forceClose);
    final random = Random(38);
    final socket = await Socket.connect('127.0.0.1', server.port);
    addTearDown(socket.destroy);
    final answers = StreamIterator(socket);
    for (var i = 0; i < 300; i++) {
      final order = [0, 1, 2, 3, 4, if (i.isOdd) 5]..shuffle(random);
      final path = order.take(1 + random.nextInt(order.length)).join();
      socket.write('GET /$path HTTP/1.1\r\nhost: x\r\n\r\n');
      expect(await answers.moveNext(), isTrue);
      expect(
        latin1.decode(answers.current),
        'HTTP/1.1 200 OK\r\ncontent-length: 2\r\n'
        '${[for (final (name, value) in asked.last)
          if (name != 'x-bad') '$name: $value\r\n'].join()}\r\nok',
      );
    }
  }, skip: testCore() == null ? 'No library of the core here.' : null);

  test('they are whole however much is said before them in one turn', () async {
    final asked = <String, ServerTransportExchange>{};
    final large = Uint8List(1 << 17);
    var size = 0;
    final server = await CoreTransport().bind(
      const ServeOptions(host: '127.0.0.1', port: 0),
      (exchange) {
        asked[exchange.target.path] = exchange;
        if (asked.length < 2) return;
        asked
            .remove('/large')!
            .respond(
              ServerTransportResponse(
                status: 200,
                headers: Headers(),
                bytes: Uint8List.sublistView(large, 0, size),
              ),
            );
        asked
            .remove('/small')!
            .respond(
              ServerTransportResponse(
                status: 200,
                headers: Headers({
                  'content-type': 'application/json',
                  'x-content-type-options': 'nosniff',
                  'x-frame-options': 'DENY',
                  'referrer-policy': 'strict-origin-when-cross-origin',
                }),
                bytes: utf8.encode('{}'),
              ),
            );
      },
    );
    addTearDown(server.forceClose);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    Future<(HttpHeaders, int)> get(String path) async {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${server.port}$path'),
      );
      final response = await request.close();
      final parts = await response.toList();
      return (response.headers, parts.fold(0, (sum, it) => sum + it.length));
    }

    // What is said in a turn has 128 KB at first, and more for good once that
    // was too little: the small answer begins nearer to their end each time.
    for (var left = 480; left >= 0; left -= 20) {
      size = large.length - left;
      final [(_, first), (headers, second)] = await Future.wait([
        get('/large'),
        get('/small'),
      ]).timeout(const Duration(seconds: 20));
      expect((first, second), (size, 2));
      expect(headers.value('x-frame-options'), 'DENY', reason: '$left left');
      expect(
        headers.value('referrer-policy'),
        'strict-origin-when-cross-origin',
      );
    }
  }, skip: testCore() == null ? 'No library of the core here.' : null);

  test('every name goes out as it is, kept or not', () async {
    final server = await CoreTransport().bind(
      const ServeOptions(host: '127.0.0.1', port: 0),
      (exchange) {
        final n = exchange.target.path.substring(1);
        exchange.respond(
          ServerTransportResponse(
            status: 200,
            headers: Headers({
              'content-type': 'text/plain',
              'x-made-up-$n': 'v$n',
              'x-twice': ['a', n],
              'x${'-long' * 30}-$n': n,
            }),
            bytes: utf8.encode('ok'),
            contentLength: 2,
          ),
        );
      },
    );
    addTearDown(server.forceClose);
    // The first answer has names that are not kept yet, the second not one.
    for (var i = 0; i < 2; i++) {
      final socket = await Socket.connect('127.0.0.1', server.port);
      socket.write('GET /raw HTTP/1.1\r\nhost: x\r\nconnection: close\r\n\r\n');
      final text = latin1.decode([
        for (final part in await socket.toList()) ...part,
      ]);
      expect(text, contains('\r\ncontent-type: text/plain\r\n'));
      expect(text, contains('\r\nx-made-up-raw: vraw\r\n'));
      expect(text, contains('\r\nx-twice: a\r\nx-twice: raw\r\n'));
      socket.destroy();
    }
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    for (var n = 0; n < 2 * FieldNames.most; n++) {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${server.port}/$n'),
      );
      final response = await request.close();
      expect(await utf8.decodeStream(response), 'ok');
      expect(response.headers.value('x-made-up-$n'), 'v$n');
      expect(response.headers['x-twice'], ['a', '$n']);
      expect(response.headers.value('x${'-long' * 30}-$n'), '$n');
      expect(response.headers.value('content-type'), contains('text/plain'));
    }
  }, skip: testCore() == null ? 'No library of the core here.' : null);
}
