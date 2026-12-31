import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_pulse/daravel_pulse.dart';
import 'package:test/test.dart';

/// An application may bring a coordinator of its own, with the services it
/// needs. One without the reports of the workers has none to add: the page
/// shows what this isolate recorded.
void main() {
  test('the page answers with a coordinator that keeps no reports', () async {
    final app =
        Application.configure(basePath: Directory.systemTemp.path)
            .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withLogLevel(LogLevel.emergency)
            .withPulse()
            .create()
          ..coordinator = LocalCoordinatorChannel(Coordinator());
    await app.boot();
    addTearDown(app.shutdown);
    Pulse.auth((_) => true);
    addTearDown(() => Pulse.auth(null));

    final response = await app.handle(
      Request.fake(path: '/pulse/api/stats?period=1h'),
    );
    expect(response.status, 200);
    final page = jsonDecode(await response.bodyText()) as Map<String, Object?>;
    expect(page['workers'], hasLength(1));
  });
}
