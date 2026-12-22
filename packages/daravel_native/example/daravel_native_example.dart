import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';

/// Serves an application on the native engine when `DARAVEL_ENGINE=native`
/// is set, and on `dart:io` otherwise. Build it with `dart build cli`,
/// which bundles the native library (`dart compile exe` refuses
/// packages with build hooks), and run it behind a reverse proxy that
/// frames request bodies again.
Application createApp() => Application.configure(basePath: '.')
    .withNativeEngine()
    .withRouting(
      api: (router) => router.get('/hello', (_) => Response.text('Hello')),
    )
    .create();

Future<void> main() async => Application.serveWith(createApp);
