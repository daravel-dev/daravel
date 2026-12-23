import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';

/// A broadcasting server for presence_stop_test.dart, all of it configured
/// by its environment.
Future<void> main() => Application.serveWith(createApp);

Application createApp() => presenceApp().create();

/// The builder, to which daravel_redis's fixture adds `withRedis()`. The
/// line `restart` on stdin restarts the worker isolates (`APP_ISOLATES`)
/// one after the other, and prints `restarted`. With `TEST_STATE_GOES_FIRST`
/// a worker isolate that stops closes its channel to the coordinator before
/// its connections have left.
ApplicationBuilder presenceApp() =>
    Application.configure(basePath: Directory.systemTemp.path)
        .withBroadcasting()
        .withShutdown((c) async {
          final channel = c.make<CoordinatorChannel>();
          if (Platform.environment['TEST_STATE_GOES_FIRST'] == 'true' &&
              channel is RemoteCoordinatorChannel) {
            channel.close();
          }
        })
        .withSupervisorHook((_, supervisor) {
          final lines = stdin
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .listen((line) async {
                if (line == 'restart') {
                  await supervisor.rollingRestart();
                  stdout.writeln('restarted');
                }
              });
          return () => unawaited(lines.cancel());
        });
