import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// `Storage.append` from several at once, in one isolate and in more: every
/// line is there, whole.
void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('daravel_append_');
    addTearDown(() => deleteTempDirectory(directory));
  });

  List<String> lines() =>
      File(p.join(directory.path, 'a', 'log.txt')).readAsLinesSync()..sort();

  test('of one isolate', () async {
    final disk = LocalDisk('local', directory.path);
    final expected = [for (var i = 0; i < 100; i++) 'line $i ${'x' * i}']
      ..sort();
    await Future.wait([
      for (final line in expected) disk.append('a/log.txt', line),
    ]);
    expect(lines(), expected);
  });

  test('of several isolates', () async {
    final path = directory.path;
    await Future.wait([
      for (var isolate = 0; isolate < 4; isolate++)
        Isolate.run(() => _append(path, isolate)),
    ]);
    expect(
      lines(),
      [
        for (var isolate = 0; isolate < 4; isolate++)
          for (var i = 0; i < 100; i++) 'isolate $isolate line $i',
      ]..sort(),
    );
  });
}

Future<void> _append(String path, int isolate) async {
  final disk = LocalDisk('local', path);
  for (var i = 0; i < 100; i++) {
    await disk.append('a/log.txt', 'isolate $isolate line $i');
  }
}
