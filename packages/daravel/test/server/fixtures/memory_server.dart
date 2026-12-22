import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/server/memory_watch.dart';

/// `Application.serveWith` for memory_cgroup_test.dart, in a container with
/// a memory limit:
///
///     memory_server <port>
///
/// It reads its real cgroup, only faster than a server does: every 200 ms,
/// and it may restart once it has served for three seconds.
/// `GET /keep/{mib}` keeps so much memory for ever, `GET /garbage/{mib}`
/// lets go of it at once, `GET /file/{mib}` writes and reads a file of that
/// size, which fills the page cache, and `GET /slow` answers after two
/// seconds.
final class _Fast extends MemoryProbe {
  const _Fast();

  @override
  Duration get every => const Duration(milliseconds: 200);

  @override
  Duration get minUptime => const Duration(seconds: 3);
}

final List<Uint8List> _kept = [];

List<Uint8List> _fill(Request request) => [
  // Written to, or the kernel gives no memory for it.
  for (var i = 0; i < int.parse(request.param('mib')!); i++)
    Uint8List(1024 * 1024)..fillRange(0, 1024 * 1024, 1),
];

Application createApp() => Application.configure(basePath: '/tmp')
    .withEnv({
      'APP_ENV': 'local',
      'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
      'DB_CONNECTION': 'sqlite',
      'DB_DATABASE': '/tmp/db.sqlite',
      'LOG_CHANNEL': 'console',
      'HTTP_ACCESS_LOG': 'false',
      'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
      'SHUTDOWN_TIMEOUT': '10s',
    })
    .withHealthChecks(const [], defaults: false)
    .withRouting(
      apiPrefix: '',
      api: (router) => router
        ..get('/pid', (_) => {'pid': pid})
        ..get('/keep/{mib}', (request) {
          _kept.addAll(_fill(request));
          return {'kept': _kept.length, 'pid': pid};
        })
        ..get('/garbage/{mib}', (request) => {'made': _fill(request).length})
        ..get('/file/{mib}', (request) async {
          final file = File('/var/tmp/cached');
          final sink = file.openWrite();
          for (var i = 0; i < int.parse(request.param('mib')!); i++) {
            sink.add(Uint8List(1024 * 1024));
            await sink.flush();
          }
          await sink.close();
          var read = 0;
          for (var i = 0; i < 2; i++) {
            await for (final chunk in file.openRead()) {
              read += chunk.length;
            }
          }
          return {'read': read};
        })
        ..get('/slow', (_) async {
          await Future<void>.delayed(const Duration(seconds: 2));
          return {'slow': 'done'};
        }),
    )
    .create();

Future<void> main(List<String> arguments) async {
  MemoryProbe.current = const _Fast();
  exitCode = await Application.serveWith(
    createApp,
    host: '0.0.0.0',
    port: int.parse(arguments.first),
    childArguments: arguments,
  );
  stdout.writeln('served');
}
