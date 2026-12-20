import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

/// Run by client_sink_memory_test.dart in a VM whose heap is far smaller
/// than the body: downloads 256 MiB with `sinkToFile` and with `sink` to a
/// local disk, and prints what each wrote. A client that held the body
/// would run out of memory.
Future<void> main() async {
  const chunk = 64 * 1024;
  const chunks = 4096; // 256 MiB
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    await request.drain<void>();
    final response = request.response
      ..contentLength = chunk * chunks
      ..headers.contentType = ContentType.binary;
    Stream<List<int>> body() async* {
      final bytes = Uint8List(chunk);
      for (var i = 0; i < chunks; i++) {
        yield bytes;
      }
    }

    await response.addStream(body());
    await response.close();
  });
  final temp = Directory.systemTemp.createTempSync('daravel_475_memory');
  try {
    final url = 'http://127.0.0.1:${server.port}/big';
    for (final (name, request, written) in [
      (
        'file',
        HttpClientFactory().request().sinkToFile(File('${temp.path}/a.bin')),
        File('${temp.path}/a.bin'),
      ),
      (
        'disk',
        HttpClientFactory().request().sink(
          LocalDisk('t', temp.path),
          'b/c.bin',
        ),
        File('${temp.path}/b/c.bin'),
      ),
    ]) {
      final response = await request
          .timeout(const Duration(minutes: 2))
          .maxResponseSize(null)
          .get(url);
      print('$name ${response.bytesWritten} ${written.lengthSync()}');
    }
  } finally {
    temp.deleteSync(recursive: true);
    await server.close(force: true);
  }
}
