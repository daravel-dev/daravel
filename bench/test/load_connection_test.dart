import 'dart:convert';
import 'dart:typed_data';

import 'package:daravel_bench/load_connection.dart';
import 'package:test/test.dart';

/// [AnswerReader] on answers cut at every place.
void main() {
  /// Reads [answer] in two pieces, cut at each byte in turn, and byte for
  /// byte: whole at its last byte and not before.
  void isWholeAtItsEnd(
    String answer, {
    required int status,
    bool last = false,
  }) {
    final bytes = ascii.encode(answer);
    void check(AnswerReader reader, String how) {
      expect(reader.status, status, reason: how);
      expect(reader.isLast, last, reason: how);
      reader.clear();
    }

    final reader = AnswerReader();
    expect(reader.add(bytes), isTrue, reason: 'in one piece');
    check(reader, 'in one piece');
    for (var cut = 1; cut < bytes.length; cut++) {
      expect(reader.add(Uint8List.sublistView(bytes, 0, cut)), isFalse);
      expect(reader.add(Uint8List.sublistView(bytes, cut)), isTrue);
      check(reader, 'cut at $cut');
    }
    for (var i = 0; i < bytes.length; i++) {
      expect(
        reader.add(Uint8List.sublistView(bytes, i, i + 1)),
        i == bytes.length - 1,
        reason: 'byte $i',
      );
    }
    check(reader, 'byte for byte');
  }

  test('a counted body', () {
    isWholeAtItsEnd(
      'HTTP/1.1 200 OK\r\nX-A: b\r\nCONTENT-length:  12 \r\n\r\nhello\r\n\r\nyou',
      status: 200,
    );
    isWholeAtItsEnd(
      'HTTP/1.1 422 Unprocessable Content\r\ncontent-length:0\r\n\r\n',
      status: 422,
    );
  });

  test('a chunked body, whatever its chunks hold', () {
    isWholeAtItsEnd(
      'HTTP/1.1 200 OK\r\nTransfer-Encoding: Chunked\r\n\r\n'
      '1a;a=0\r\n0\r\n\r\nabcdefghijklmnopqrstu\r\nB\r\n0123456789\n\r\n'
      '0\r\nX: 0\r\nY: 1\r\n\r\n',
      status: 200,
    );
  });

  test('no body with 204 and 304', () {
    isWholeAtItsEnd('HTTP/1.1 204 No Content\r\n\r\n', status: 204);
    isWholeAtItsEnd(
      'HTTP/1.1 304 Not Modified\r\nContent-Length: 9\r\n\r\n',
      status: 304,
    );
  });

  test('the last answer of a connection', () {
    isWholeAtItsEnd(
      'HTTP/1.1 503 Service Unavailable\r\nConnection: Close\r\n'
      'Content-Length: 1\r\n\r\nx',
      status: 503,
      last: true,
    );
    isWholeAtItsEnd(
      'HTTP/1.0 200 OK\r\nContent-Length: 1\r\n\r\nx',
      status: 200,
      last: true,
    );
  });

  test('a body that ends with the connection is never whole by itself', () {
    final reader = AnswerReader();
    expect(reader.endsWithConnection, isFalse);
    expect(reader.add(ascii.encode('HTTP/1.1 200 OK\r\n\r\nabc')), isFalse);
    expect(reader.endsWithConnection, isTrue);
    expect(reader.isLast, isTrue);
  });

  test('refuses what is no answer, and bytes after its end', () {
    for (final wrong in [
      'hello, this is no answer\r\n\r\n',
      'HTTP/2 200\r\n\r\n',
      'HTTP/1.1 2x0 OK\r\n\r\n',
      'HTTP/1.1 103 Early Hints\r\n\r\n',
      'HTTP/1.1 200 OK\r\nContent-Length: ten\r\n\r\n',
      'HTTP/1.1 200 OK\r\nContent-Length:\r\n\r\n',
      'HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\nab',
      'HTTP/1.1 204 No Content\r\n\r\nx',
      'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nx\r\n',
      'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n\r\n',
      'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nx',
    ]) {
      expect(
        () => AnswerReader().add(ascii.encode(wrong)),
        throwsFormatException,
        reason: wrong,
      );
    }
    final endless = Uint8List(65 * 1024)..fillRange(0, 65 * 1024, 0x61);
    expect(() => AnswerReader().add(endless), throwsFormatException);
  });
}
