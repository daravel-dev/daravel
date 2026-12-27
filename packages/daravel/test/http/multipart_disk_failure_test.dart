import 'dart:convert';
import 'dart:io';

import 'package:daravel/src/http/multipart.dart';
import 'package:test/test.dart';

void main() {
  for (final (size, what) in [
    (1000, 'a file'),
    // More than may wait for the disk: the parser asks how far it is.
    (300 * 1024, 'a large file'),
  ]) {
    test('$what that cannot be saved is a failure of the server, also while '
        'its body still arrives', () async {
      // As a full disk: each write to the temporary file fails.
      final gone = Directory('${Directory.systemTemp.path}/daravel_not_there');
      Stream<List<int>> body() async* {
        yield utf8.encode(
          '--x\r\ncontent-disposition: form-data; name="file"; '
          'filename="a.bin"\r\n\r\n',
        );
        for (var i = 0; i < 10; i++) {
          yield List.filled(size, 65);
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        yield utf8.encode('\r\n--x--\r\n');
      }

      await expectLater(
        parseMultipart(body(), 'x', tempDirectory: gone),
        throwsA(isA<FileSystemException>()),
      ).timeout(const Duration(seconds: 10));
      // And where no directory can be made for it.
      await expectLater(
        IOOverrides.runZoned(
          () => parseMultipart(body(), 'x'),
          getSystemTempDirectory: () => gone,
        ),
        throwsA(isA<FileSystemException>()),
      ).timeout(const Duration(seconds: 10));
      expect(gone.existsSync(), isFalse);
    });
  }
}
