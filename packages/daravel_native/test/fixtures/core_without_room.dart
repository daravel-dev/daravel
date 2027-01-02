import 'dart:io';

import 'package:daravel_native/native_core.dart';

/// The threads of the cores of this process. With links followed the listing
/// looks at each of them, and fails for one that has ended meanwhile.
int threads() =>
    Directory('/proc/self/task').listSync(followLinks: false).where((task) {
      try {
        return File('${task.path}/comm').readAsStringSync() == 'daravel-idle\n';
      } on FileSystemException {
        return false; // It has ended meanwhile.
      }
    }).length;

/// Prints how many threads there are with one core, and how many after five
/// more that found no memory for their buffers.
Future<void> main() async {
  NativeCore.instance!.log = stderr.writeln;
  final before = threads();
  for (var i = 0; i < 5; i++) {
    try {
      NativeCore.open(1 << 62);
      stderr.writeln('There was room for it.');
    } on Object {
      // As it should.
    }
  }
  // A thread is told to end, and does so in a moment.
  final watch = Stopwatch()..start();
  while (threads() > before && watch.elapsed < const Duration(seconds: 10)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  print('$before ${threads()}');
  exit(0);
}
