import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';

/// A server whose handler keeps the processor busy for as long as asked.
Application createApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withNativeEngine()
        .withRouting(
          apiPrefix: '',
          api: (router) {
            router.get('/work', (request) {
              final us = int.parse(request.query['us'] ?? '1000');
              final watch = Stopwatch()..start();
              while (watch.elapsedMicroseconds < us) {}
              return {'ok': true};
            });
          },
        )
        .create();

Future<void> main() async => exitCode = await Application.serveWith(createApp);
