@TestOn('!windows')
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/compiled_program.dart';
import '../support/temp_directory.dart';

/// Lines for stdout and stderr where these are files (`server >> server.log`)
/// on a disk that is full for a while. The limit of the shell on the size of a
/// file stands for it: the write fails in the same way.
void main() {
  late final Directory dir;
  late final String program;
  setUpAll(() async {
    dir = Directory.systemTemp.createTempSync('daravel_full_output_');
    addTearDown(() => deleteTempDirectory(dir));
    program = await compileProgram(
      p.join('test', 'logging', 'full_output_main.dart'),
      dir,
    );
  });

  /// Runs [writer] with its stdout in the file [out], and its stderr in [err]
  /// if there is one.
  Future<ProcessResult> run(String writer, File out, [File? err]) =>
      Process.run('sh', [
        '-c',
        // The program lifts it again.
        r'''trap '' XFSZ; ulimit -S -f 16; '''
            '''exec "\$@" >>"\$0" ${err == null ? '' : r'2>>"$4"'}''',
        out.path,
        Platform.resolvedExecutable,
        program,
        writer,
        ?err?.path,
      ]);

  for (final (writer, last) in [
    ('logger', r'\[WARNING\] after, [1-9]\d* dropped$'),
    ('supervisor', r'^\[OUT\] after, 0 dropped$'),
  ]) {
    test('$writer: the log goes on once the disk has room again', () async {
      final out = File(p.join(dir.path, '$writer.out'));
      final err = File(p.join(dir.path, '$writer.err'));
      final result = await run(writer, out, err);
      expect(result.exitCode, 0, reason: err.readAsStringSync());
      expect(out.readAsLinesSync().last, 'printed');
      expect(
        out.readAsLinesSync(),
        contains(matches(last.replaceFirst('WARNING', 'INFO'))),
      );
      expect(err.readAsLinesSync(), contains(matches(last)));
    });

    test('$writer: that stdout is full is told on stderr', () async {
      final result = await run(writer, File(p.join(dir.path, '$writer.log')));
      expect(result.exitCode, 0);
      // Once, where the process was: behind the half of a line, say.
      expect(
        'Cannot write to the file of stdout'.allMatches('${result.stderr}'),
        hasLength(1),
      );
    });
  }
}
