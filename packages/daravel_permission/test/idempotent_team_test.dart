import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:test/test.dart';

/// `.idempotent()` with `PERMISSION_TEAMS`: one user, one key, two teams.
void main() {
  for (final teams in [true, false]) {
    test('the current team is ${teams ? '' : 'not '}part of who asks with '
        'PERMISSION_TEAMS=$teams', () async {
      var runs = 0;
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withPermissions()
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'PERMISSION_TEAMS': '$teams',
          })
          .withLogLevel(LogLevel.emergency)
          .withMiddleware(
            (middleware) => middleware.alias(
              'team',
              FunctionalMiddleware((request, next) {
                setPermissionsTeamId(request.header('x-team'));
                return next(request);
              }),
            ),
          )
          .withRouting(
            apiPrefix: '',
            api: (router) => router
                .post('/reports', (_) => {'run': ++runs})
                .idempotent()
                .middleware(const ['team']),
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);

      Future<Object?> post(String? team) async => jsonDecode(
        await (await app.handle(
          Request.fake(
            method: 'POST',
            path: '/reports',
            json: const {'month': 1},
            headers: {'idempotency-key': 'key-1', 'x-team': ?team},
          ),
        )).bodyText(),
      );

      expect(await post('1'), {'run': 1});
      expect(await post('2'), {'run': teams ? 2 : 1});
      expect(await post(null), {'run': teams ? 3 : 1});
      expect(await post('1'), {'run': 1});
    });
  }
}
