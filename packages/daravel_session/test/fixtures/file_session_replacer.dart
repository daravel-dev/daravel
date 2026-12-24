import 'dart:io';
import 'dart:isolate';

import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_session/src/session_file.dart';

/// The sessions `s0`, `s1`, ... that one side replaces and the other removes.
const int sessions = 20;

/// Between the look of a `replace` and its write.
const Duration beforeWrite = Duration(milliseconds: 30);

/// Before the delete of a `remove`: after that look, before that write.
const Duration beforeDelete = Duration(milliseconds: 20);

FileSessionHandler handlerOf(String directory) =>
    FileSessionHandler(directory, lifetime: const Duration(hours: 2));

/// Has the file driver of this isolate pause at both places; calling the
/// result ends that.
void Function() pause() {
  debugRename = (file, path) {
    sleep(beforeWrite);
    renameNow(file, path);
  };
  debugDelete = (file) async {
    await Future<void>.delayed(beforeDelete);
    await deleteNow(file);
  };
  return () {
    debugRename = renameNow;
    debugDelete = deleteNow;
  };
}

/// Replaces every session in [directory] from [start] on, each 100
/// milliseconds after the one before; how many it replaced.
Future<int> replaceAll(String directory, DateTime start) =>
    _each(directory, start, (handler, id) => handler.replace(id, 'late'));

/// Removes every session at the moments [replaceAll] replaces them; how many
/// it ended.
Future<int> removeAll(String directory, DateTime start) =>
    _each(directory, start, (handler, id) => handler.remove(id));

Future<int> _each(
  String directory,
  DateTime start,
  Future<bool> Function(FileSessionHandler handler, String id) call,
) async {
  final end = pause();
  try {
    final handler = handlerOf(directory);
    final done = await Future.wait([
      for (var i = 0; i < sessions; i++)
        Future<void>.delayed(
          start.add(Duration(milliseconds: 100 * i)).difference(DateTime.now()),
        ).then((_) => call(handler, 's$i')),
    ]);
    return done.where((one) => one).length;
  } finally {
    end();
  }
}

/// A process of `replace_remove_test.dart`: `replace` or `remove`, the
/// directory, and the start in microseconds since the epoch. Prints how many
/// sessions it had. `hold` replaces `s0` and never gets to the write; it
/// makes the file named in place of the start when it is there.
Future<void> main(List<String> args) async {
  final [what, directory, at] = args;
  if (what == 'hold') {
    debugRename = (file, path) {
      File(at).writeAsStringSync('writing');
      sleep(const Duration(minutes: 5));
    };
    await handlerOf(directory).replace('s0', 'late');
    return;
  }
  final start = DateTime.fromMicrosecondsSinceEpoch(int.parse(at));
  final all = what == 'replace' ? replaceAll : removeAll;
  stdout.writeln(await Isolate.run(() => all(directory, start)));
}
