import 'package:daravel/daravel.dart';
import 'package:daravel_relic_native/daravel_relic_native.dart';

/// Serves an application on the relic engine when `DARAVEL_ENGINE=relic`
/// is set, and on `dart:io` otherwise. Build it with `dart build cli`,
/// which bundles relic_native's library: `dart compile exe` leaves it out,
/// and the server then falls back to `dart:io` with a warning.
Application createApp() => Application.configure(basePath: '.')
    .withRelicEngine()
    .withRouting(
      api: (router) => router.get('/hello', (_) => Response.text('Hello')),
    )
    .create();

Future<void> main() async => Application.serveWith(createApp);
