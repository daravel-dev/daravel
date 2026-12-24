import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';

/// The keys `k0`, `k1`, ... that one side replaces and the other forgets.
const int keys = 20;

/// Between the look of a `replace` and its write.
const Duration beforeWrite = Duration(milliseconds: 30);

/// Before the delete of a `forget`: after that look, before that write.
const Duration beforeDelete = Duration(milliseconds: 20);

/// Has the file stores of this isolate pause at both places; calling the
/// result ends that.
void Function() pause() {
  final rename = FileStore.debugRenameFile;
  final delete = FileStore.debugDeleteFile;
  FileStore.debugRenameFile = (file, path) async {
    await Future<void>.delayed(beforeWrite);
    await rename(file, path);
  };
  FileStore.debugDeleteFile = (file) async {
    await Future<void>.delayed(beforeDelete);
    await delete(file);
  };
  return () {
    FileStore.debugRenameFile = rename;
    FileStore.debugDeleteFile = delete;
  };
}

/// Replaces every key of the store in [directory] from [start] on, each 100
/// milliseconds after the one before; how many it replaced.
Future<int> replaceAll(String directory, DateTime start) =>
    _each(directory, start, (store, key) => store.replace(key, 'late'));

/// Forgets every key at the moments [replaceAll] replaces them; how many it
/// deleted.
Future<int> forgetAll(String directory, DateTime start) =>
    _each(directory, start, (store, key) => store.forget(key));

Future<int> _each(
  String directory,
  DateTime start,
  Future<bool> Function(FileStore store, String key) call,
) async {
  final end = pause();
  try {
    final store = FileStore(directory, pruneInterval: null);
    final done = await Future.wait([
      for (var i = 0; i < keys; i++)
        Future<void>.delayed(
          start.add(Duration(milliseconds: 100 * i)).difference(DateTime.now()),
        ).then((_) => call(store, 'k$i')),
    ]);
    return done.where((one) => one).length;
  } finally {
    end();
  }
}

/// A process of `file_store_replace_forget_test.dart`: `replace` or `forget`,
/// the directory, and the start in microseconds since the epoch. Prints how
/// many keys it had. `hold` replaces `k0` and never gets to the write.
Future<void> main(List<String> args) async {
  final [what, directory, at] = args;
  if (what == 'hold') {
    FileStore.debugRenameFile = (file, path) async {
      stdout.writeln('writing');
      await stdout.flush();
      await Future<void>.delayed(const Duration(minutes: 5));
    };
    await FileStore(directory).replace('k0', 'late');
    return;
  }
  final start = DateTime.fromMicrosecondsSinceEpoch(int.parse(at));
  final all = what == 'replace' ? replaceAll : forgetAll;
  stdout.writeln(await Isolate.run(() => all(directory, start)));
}
