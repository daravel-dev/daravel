// ignore_for_file: invalid_use_of_internal_member

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:daravel_permission/daravel_permission.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// The first request that needs a singleton builds it, and every later one
/// gets it: the container refuses its factory what belongs to that request.
void main() {
  test('every singleton can be made for the first time in a request', () async {
    final base = Directory.systemTemp.createTempSync('daravel_singletons');
    addTearDown(() => base.deleteSync(recursive: true));
    final app = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:${'A' * 42}E=',
          'DB_DATABASE': ':memory:',
          'CACHE_STORE': 'redis',
          'QUEUE_CONNECTION': 'redis',
          'SESSION_DRIVER': 'redis',
          'HORIZON_STORE': 'redis',
        })
        .withRedis()
        .withSession()
        .withPermissions()
        .withHorizon(createApp: () => throw UnsupportedError('no worker'))
        .create();
    await app.boot();
    addTearDown(app.shutdown);

    final made = <String>{};
    final refused = <String, Object>{};
    await app.container.runScoped<void>('request', (scope) {
      scope.put<Request>(Request.fake(path: '/first'));
      setCurrentLocale('id');
      Context.add('tenant', 'first');
      app.container.singletonFactories.forEach((key, make) {
        try {
          make();
          made.add('$key');
        } on Object catch (error) {
          refused['$key'] = error;
        }
      });
    });
    expect(refused, isEmpty);
    expect(
      made,
      containsAll(<String>[
        'RedisManager',
        'SessionManager',
        'PermissionRegistrar',
        'HorizonStore',
        'HorizonStoreDrivers',
      ]),
    );
  });
}
