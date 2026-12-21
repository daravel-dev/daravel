import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';

import 'support/xls_builder.dart';

/// The old generation the child may use, in MiB: the file and its
/// Workbook stream (48 MiB each here) fit; a list of what each CONTINUE
/// record holds (about 40 bytes for each of 12 million) does not.
const int childHeapMiB = 160;

/// CONTINUE records of no data, [count] of them, as one block of bytes.
Uint8List emptyContinues(int count) {
  final out = Uint8List(count * 4);
  for (var at = 0; at < out.length; at += 4) {
    out[at] = 0x3C; // CONTINUE, a length of 0
  }
  return out;
}

/// CONTINUE records of no data, four bytes each, after the SST and after
/// a LABEL cost the reader a list entry each: about 2.5 GB for a 256 MiB
/// stream. Each workbook is read in
/// a child process bounded in time and memory.
void main() {
  // Compiled once: run from source, the child's own compiler took about
  // 600 MiB and hid what the reading cost.
  late String child;
  setUpAll(() async {
    final dir = Directory.systemTemp.createTempSync('daravel_excel_child');
    child = '${dir.path}/xls_child${Platform.isWindows ? '.exe' : ''}';
    final compiled = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      'test/support/xls_child.dart',
      '-o',
      child,
    ]);
    if (compiled.exitCode != 0) {
      throw StateError('${compiled.stdout}${compiled.stderr}');
    }
    addTearDown(() => _deleteTempDirectory(dir));
  });

  /// Reads [bytes] in a child process whose heap is capped at
  /// [childHeapMiB]: its output line (`ok SHEETS ROWS` or `error TYPE`,
  /// `error OutOfMemoryError` when reading needed more), `hung` when it is
  /// still running after [limit], `died EXIT` when it printed nothing.
  Future<String> read(
    Uint8List bytes, {
    Duration limit = const Duration(seconds: 60),
  }) async {
    final dir = Directory.systemTemp.createTempSync('daravel_excel_bomb');
    addTearDown(() => _deleteTempDirectory(dir));
    final file = File('${dir.path}/book.xls')..writeAsBytesSync(bytes);
    final process = await Process.start(
      child,
      [file.path],
      environment: {'DART_VM_OPTIONS': '--old_gen_heap_size=$childHeapMiB'},
    );
    final output = process.stdout.transform(utf8.decoder).join();
    unawaited(process.stderr.drain<void>());
    final int exitCode;
    try {
      exitCode = await process.exitCode.timeout(limit);
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      return 'hung';
    }
    final lines = const LineSplitter().convert(await output);
    return lines.isEmpty ? 'died $exitCode' : lines.first;
  }

  test('CONTINUE records of no data cost no memory each', () async {
    const count = 6 * 1024 * 1024;
    final continues = emptyContinues(count);
    final file = compoundFile({
      'Workbook': workbookStream(
        [
          ('S', 0, [labelSst(0, 0, 0), label(1, 0, 'b'), continues]),
        ],
        sst:
            (BytesBuilder(copy: false)
                  ..add(record(0x00FC, sstData([sstString('a')])))
                  ..add(continues))
                .takeBytes(),
      ),
    }, shift: 12);
    expect(await read(file), 'ok 1 2');
  }, timeout: const Timeout(Duration(minutes: 3)));
}

/// delete is tried again after 50 ms, and after twice as long each time up
/// to 3.2 s. A directory still held after that stays and one line names
/// it; the test does not fail for it. A copy of `deleteTempDirectory` in
/// `packages/daravel/test/support/temp_directory.dart`, which has the
/// tests: packages do not share test code.
Future<void> _deleteTempDirectory(Directory directory) async {
  for (var pause = 50; ; pause *= 2) {
    try {
      if (directory.existsSync()) {
        directory.deleteSync(recursive: true);
      }
      return;
    } on FileSystemException catch (error) {
      final code = error.osError?.errorCode;
      if (!Platform.isWindows || (code != 5 && code != 32 && code != 145)) {
        rethrow;
      }
      if (pause > 3200) {
        print(
          'Left the temporary directory ${directory.path}: '
          'Windows still holds a file of it ($error).',
        );
        return;
      }
    }
    await Future<void>.delayed(Duration(milliseconds: pause));
  }
}
