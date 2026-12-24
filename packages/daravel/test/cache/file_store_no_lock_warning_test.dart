import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// Where the lock file of the turns cannot be used, `replace` and `forget` go
/// on, and the log says so once for each process and file.
void main() {
  late Directory temp;
  late Coordinator coordinator;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('daravel_no_lock_');
    coordinator = createStandardCoordinator();
  });
  tearDown(() async {
    coordinator.close();
    await deleteTempDirectory(temp);
  });

  String cacheOf(String name, {bool broken = true}) {
    final path = p.join(temp.path, name);
    if (broken) {
      // As one that belongs to another user.
      Directory(p.join(path, 'mutex', 'forget.lock'))
          .createSync(recursive: true);
    }
    return path;
  }

  test('once in an isolate, for each file', () async {
    final one = cacheOf('one');
    final two = cacheOf('two');
    final log = await _use([one, one, two]);
    expect(log, hasLength(2));
    for (final (i, path) in [one, two].indexed) {
      expect(log[i], startsWith('warning '));
      expect(log[i], contains(p.join(path, 'mutex', 'forget.lock')));
      expect(log[i], contains('as one user'));
    }
  });

  test('once for all isolates of a process', () async {
    final path = cacheOf('one');
    final ports = [for (var i = 0; i < 3; i++) coordinator.listen()];
    final logs = await Future.wait([
      for (final port in ports) _elsewhere(path, port),
    ]);
    expect(logs.expand((log) => log), hasLength(1));
  });

  test('all the same when the coordinator is gone', () async {
    final path = cacheOf('one');
    final port = coordinator.listen();
    coordinator.close();
    expect(await _elsewhere(path, port), hasLength(1));
  });

  test('not when the file can be locked', () async {
    expect(await _use([cacheOf('fine', broken: false)]), isEmpty);
  });

  test('without an application nothing is logged and nothing fails', () async {
    final store = FileStore(cacheOf('one'), pruneInterval: null);
    await store.put('k', 1);
    expect(await store.replace('k', 2), isTrue);
    expect(await store.forget('k'), isTrue);
  });
}

/// [_use] in an isolate of its own.
Future<List<String>> _elsewhere(String directory, SendPort port) =>
    Isolate.run(() => _use([directory], port: port));

/// Replaces and forgets a few keys in each of [directories], as an application
/// whose coordinator is at [port]; what it logged.
Future<List<String>> _use(List<String> directories, {SendPort? port}) async {
  final handler = MemoryHandler();
  final container = Container()..instance<Logger>(Logger(handlers: [handler]));
  final channel = port == null ? null : RemoteCoordinatorChannel(port);
  if (channel != null) {
    container.instance<CoordinatorChannel>(channel);
  }
  try {
    await container.runScoped('test', (_) async {
      for (final directory in directories) {
        final store = FileStore(directory, pruneInterval: null);
        for (var i = 0; i < 3; i++) {
          // Of this isolate alone: there are no turns with the others.
          final key = 'k$i of ${Isolate.current.hashCode}';
          await store.put(key, 1);
          if (!await store.replace(key, 2) || !await store.forget(key)) {
            throw StateError('$key was not there');
          }
        }
      }
      // The coordinator is asked beside the request, which does not wait.
      await Future<void>.delayed(const Duration(milliseconds: 1500));
    });
  } finally {
    channel?.close();
  }
  return [
    for (final record in handler.records)
      '${record.level.name} ${record.message}',
  ];
}
