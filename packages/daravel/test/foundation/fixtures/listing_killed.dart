import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';

/// Isolates that are killed while they list a tree, for
/// directory_listing_killed_test.dart: `listing_killed.dart <directory>`
/// prints `alive` when the process outlived all of them. With a listing of
/// Dart 3.14 it does not: the next request of the listing reads what the end
/// of the isolate has freed (exit code 134). The tree is made in the
/// directory, which is empty.
Future<void> main(List<String> args) async {
  final [directory] = args;
  final tree = '$directory/tree';
  // Many folders: a request opens 64 of them, and looks each time at what is
  // freed.
  for (var i = 0; i < _folders; i++) {
    Directory('$tree/$i').createSync(recursive: true);
  }
  await _collect(); // The service is there when it is needed.
  final watch = Stopwatch()..start();
  for (var round = 0; round < 10; round++) {
    await _killed(tree, 20 + 10 * (round % 4));
    await _collect();
    stderr.writeln('round $round: ${watch.elapsedMilliseconds} ms');
  }
  print('alive');
  exit(0);
}

const _folders = 1500;

/// How many listings an isolate has under way: so many requests wait when it
/// is killed that some are still to come when its memory is collected.
const _lists = 1000;

/// Has the VM free what is dead, which it would do on its own only when
/// somebody needs the room: too late for the requests that still wait.
Future<void> _collect() async {
  final uri = _service ??= (await Service.controlWebServer(
    enable: true,
    silenceOutput: true,
  )).serverUri!;
  final request = await _client.getUrl(
    uri.resolve(
      'getAllocationProfile?gc=true&isolateId='
      '${Uri.encodeQueryComponent(Service.getIsolateId(Isolate.current)!)}',
    ),
  );
  final answer = await utf8.decodeStream(await request.close());
  if (!answer.contains('dateLastServiceGC')) {
    throw StateError('nothing was collected: $answer');
  }
}

Uri? _service;
final _client = HttpClient();

/// Lists the whole tree again and again, many times at once. A listing that
/// does not work would prove nothing, so one has to end well first.
Future<void> _listOn(
  Future<int> Function() list,
  void Function() started,
) async {
  if (await list() < _folders) {
    throw StateError('the listing is not whole');
  }
  final all = [
    for (var i = 0; i < _lists; i++)
      () async {
        while (true) {
          try {
            await list();
          } on FileSystemException {
            // As many as the system lets a process have open.
            await Future<void>.delayed(Duration.zero);
          }
        }
      }(),
  ];
  started();
  await Future.wait(all);
}

Future<void> _killed(String tree, int milliseconds) async {
  final done = ReceivePort();
  final failed = ReceivePort()..listen(_fail);
  final started = ReceivePort();
  final isolate = await Isolate.spawn(
    _list,
    (tree, started.sendPort),
    onExit: done.sendPort,
    onError: failed.sendPort,
  );
  await started.first;
  await Future<void>.delayed(Duration(milliseconds: milliseconds));
  isolate.kill(priority: Isolate.immediate);
  await done.first;
  failed.close();
}

Never _fail(Object? error) {
  stderr.writeln('the listing failed: $error');
  exit(3);
}

Future<void> _list((String, SendPort) start) {
  final (tree, started) = start;
  return _listOn(
    () => listDirectory(Directory(tree), recursive: true).length,
    () => started.send(null),
  );
}
