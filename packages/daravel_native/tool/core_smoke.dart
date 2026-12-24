// The server is told what to use through the experimental engine API.
// ignore_for_file: experimental_member_use
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';
import 'package:daravel_native/native_core.dart';

/// Loads the library of the native core that this build bundles and serves
/// one HTTP request with it, as an application does:
///
///     dart run tool/core_smoke.dart
///     dart build cli -t tool/core_smoke.dart -o <directory>
///
/// with `core_lib:` or `core: true` in the workspace's pubspec.yaml (see
/// hook/build.dart). Exits 1 when there is no library, when it does not
/// load, or when anything but the core answered: Daravel itself would go on
/// with `dart:io` and a warning.
Future<void> main() async {
  void log(String text) => stdout.writeln('core_smoke: $text');
  if (NativeCore.instance == null) {
    log(
      'NOT LOADED: this build has no library of the core for '
      '${Abi.current()}, or it does not load here.',
    );
    exit(1);
  }
  final app = Application.configure(basePath: Directory.systemTemp.path)
      .withNativeEngine()
      .withEnv({
        'APP_ENV': 'testing',
        'DARAVEL_ENGINE': 'native',
        'HTTP_NATIVE_BACKEND': 'core',
      })
      .withRouting(
        apiPrefix: '',
        api: (router) => router.post(
          '/echo',
          (request) async => Response.text('core: ${await request.body()}'),
        ),
      )
      .create();
  await app.boot();
  final server = ServerEngine(
    app,
    ServeOptions(
      host: '127.0.0.1',
      port: 0,
      handleSignals: false,
      engine: 'native',
      shutdownTimeout: const Duration(seconds: 5),
    ),
    kernel: app.kernel,
    logger: app.container.make<Logger>(),
  );
  await server.start();
  final client = HttpClient();
  try {
    if (server.engineName != 'native') {
      log('NOT LOADED: ${server.engineName} serves, not the core.');
      exit(1);
    }
    final request = await client.post('127.0.0.1', server.port!, '/echo');
    request.write('hello');
    final response = await request.close();
    final body = await utf8.decodeStream(response);
    if (response.statusCode != 200 || body != 'core: hello') {
      log('WRONG ANSWER: ${response.statusCode} "$body"');
      exit(1);
    }
    log(
      'loaded on ${Abi.current()} (${Platform.operatingSystemVersion}) '
      'and served one request.',
    );
  } finally {
    client.close(force: true);
    await server.stop(force: true);
    await app.shutdown();
  }
  exit(0);
}
