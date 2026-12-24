// ignore_for_file: experimental_member_use
@TestOn('!windows')
library;

import 'dart:convert';
import 'dart:io';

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

  test('a long name is not kept', () {
    final names = FieldNames();
    final name = 'x${'-a' * FieldNames.longest}';
    names.keep(name);
    expect(names[name], isNull);
  });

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
