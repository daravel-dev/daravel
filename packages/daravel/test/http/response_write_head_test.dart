import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Records the calls `Response` makes on the headers of a `dart:io`
/// response, and keeps the values they leave.
final class RecordingHeaders implements HttpHeaders {
  final calls = <String>[];
  final values = <String, List<String>>{
    // A value inherited from the server's default headers.
    'x-frame-options': ['SAMEORIGIN'],
  };

  @override
  bool chunkedTransferEncoding = false;

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    calls.add('set $name');
    values[name] = [
      if (value is Iterable<Object?>)
        for (final item in value) '$item'
      else
        '$value',
    ];
  }

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    calls.add('add $name');
    (values[name] ??= []).add('$value');
  }

  @override
  void removeAll(String name) {
    calls.add('removeAll $name');
    values.remove(name);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Just what `Response.writeTo` touches on a response held in memory.
final class RecordingResponse implements HttpResponse {
  @override
  final RecordingHeaders headers = RecordingHeaders();

  @override
  int statusCode = 200;

  @override
  int contentLength = -1;

  final body = <int>[];

  @override
  void add(List<int> data) => body.addAll(data);

  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('Response.writeTo sets the headers', () {
    test('with one set call per header, without removeAll', () async {
      final response = Response.json(
        {'a': 1},
        headers: {'x-frame-options': 'DENY', 'x-one': '1'},
      );
      final out = RecordingResponse();
      await response.writeTo(out);
      expect(out.headers.calls, [
        for (final name in response.headers.names)
          if (name != 'content-length') 'set $name',
      ]);
      expect(out.headers.values['x-frame-options'], ['DENY']);
      expect(out.headers.values['x-one'], ['1']);
      expect(out.contentLength, 7);
      expect(out.body, '{"a":1}'.codeUnits);
    });

    test('a header with several values replaces the inherited one', () async {
      final response = Response.text('ok')
          .withHeaderList('x-frame-options', ['DENY', 'SAMEORIGIN']);
      final out = RecordingResponse();
      await response.writeTo(out);
      expect(out.headers.values['x-frame-options'], ['DENY', 'SAMEORIGIN']);
      expect(
        out.headers.calls.where((call) => call.endsWith('x-frame-options')),
        ['set x-frame-options'],
      );
    });

    test('the length is set by the body, never as a header', () async {
      final response = Response.text('ok').withHeader('content-length', '99');
      final out = RecordingResponse();
      await response.writeTo(out);
      expect(out.headers.calls, isNot(contains('set content-length')));
      expect(out.contentLength, 2);
    });
  });
}
