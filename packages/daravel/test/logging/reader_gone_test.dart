import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';

/// The pipe of a server's log leads to somebody: its supervisor, a log
/// shipper. When that one dies the lines are lost, and nothing else.
void main() {
  late final Directory folder;
  late final String program;
  setUpAll(() async {
    folder = Directory.systemTemp.createTempSync('reader_gone');
    addTearDown(() => deleteTempDirectory(folder));
    program = await compileProgram(
      p.join('test', 'logging', 'reader_gone_main.dart'),
      folder,
    );
  });

  for (final writer in ['json', 'console', 'file', 'supervisor']) {
    test('$writer: who writes to a pipe whose reader died goes on', () async {
      final end = File(p.join(folder.path, writer));
      final child = await Process.start(Platform.resolvedExecutable, [
        program,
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
      await ready.future.timeout(const Duration(minutes: 1));
      await out.cancel();
      await err.cancel();
      await child.stdin.close();
      expect(await child.exitCode, 0);
      expect(end.readAsStringSync(), 'served on');
    });
  }
}
