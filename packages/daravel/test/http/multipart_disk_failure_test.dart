import 'dart:convert';
import 'dart:io';

import 'package:daravel/src/http/multipart.dart';
import 'package:test/test.dart';

void main() {
  test('a file that cannot be saved is a failure of the server, also while '
      'its body still arrives', () async {
    // As a full disk: each write to the temporary file fails.
    final gone = Directory('${Directory.systemTemp.path}/daravel_not_there');
    Stream<List<int>> body() async* {
      yield utf8.encode(
        '--x\r\ncontent-disposition: form-data; name="file"; '
        'filename="a.bin"\r\n\r\n',
      );
      for (var i = 0; i < 10; i++) {
        yield List.filled(1000, 65);
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      yield utf8.encode('\r\n--x--\r\n');
    }

    await expectLater(
      parseMultipart(body(), 'x', tempDirectory: gone),
      throwsA(isA<FileSystemException>()),
    );
  });
}
