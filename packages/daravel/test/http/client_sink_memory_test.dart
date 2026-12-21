import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// `sink` (#475) keeps memory bounded: a 256 MiB body is written by a VM
/// whose heap is held to 96 MB, where holding the body runs out of memory.
void main() {
  test('a 256 MiB body is written within a 96 MB heap', () async {
    final run = await Process.run(Platform.resolvedExecutable, [
      '--old_gen_heap_size=96',
      'test/http/support/sink_memory_child.dart',
    ]);
    expect(run.exitCode, 0, reason: '${run.stdout}\n${run.stderr}');
    const size = 256 * 1024 * 1024;
    expect(const LineSplitter().convert('${run.stdout}'), [
      'file $size $size',
      'disk $size $size',
    ]);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
