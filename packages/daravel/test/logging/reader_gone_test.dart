import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The pipe of a server's log leads to somebody: its supervisor, a log
/// shipper. When that one dies the lines are lost, and nothing else.
void main() {
  for (final writer in ['json', 'console', 'supervisor']) {
    test('$writer: who writes to a pipe whose reader died goes on', () async {
      final folder = Directory.systemTemp.createTempSync('reader_gone');
      addTearDown(() => folder.deleteSync(recursive: true));
      final end = File(p.join(folder.path, 'end'));
      final child = await Process.start(Platform.resolvedExecutable, [
        p.join('test', 'logging', 'reader_gone_main.dart'),
        end.path,
        writer,
      ]);
      final ready = Completer<void>();
      final out = child.stdout.transform(utf8.decoder).listen((text) {
        if (text.contains('ready') && !ready.isCompleted) {
          ready.complete();
        }
      });
      final err = child.stderr.listen((_) {});
      // It compiles Daravel first, a minute on a busy machine.
      await ready.future.timeout(const Duration(minutes: 3));
      await out.cancel();
      await err.cancel();
      await child.stdin.close();
      expect(await child.exitCode, 0);
      expect(end.readAsStringSync(), 'served on');
    }, timeout: const Timeout(Duration(minutes: 5)));
  }
}
