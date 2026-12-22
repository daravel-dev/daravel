import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_horizon/daravel_horizon.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// Takes any command, and keeps what it got.
final class _FakeRedis {
  _FakeRedis._(this._server) {
    _server.listen((socket) {
      unawaited(socket.done.then<void>((_) {}, onError: (Object _) {}));
      final decoder = RespDecoder((command) {
        final words = [for (final word in command! as List<Object?>) '$word'];
        received.add(words.join(' '));
        socket.write(switch (words.first.toUpperCase()) {
          'EVAL' || 'EVALSHA' => '*0\r\n',
          _ => '+OK\r\n',
        });
      });
      socket.listen(
        decoder.add,
        onDone: socket.destroy,
        onError: (Object _) {},
      );
    });
  }

  static Future<_FakeRedis> start() async =>
      _FakeRedis._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final ServerSocket _server;
  final List<String> received = [];

  String get url => 'redis://127.0.0.1:${_server.port}';

  Future<void> close() => _server.close();
}

Application createApp() => throw UnimplementedError('not started here');

/// `HORIZON_STORE=redis` resolves the redis store whichever of
/// `withHorizon()` and `withRedis()` comes first; nothing connects until
/// the store is used, so no server is needed here.
void main() {
  Future<Application> boot(
    ApplicationBuilder Function(ApplicationBuilder) wire, {
    String store = 'redis',
    Map<String, String> env = const {},
  }) async {
    final app = wire(
      Application.configure(basePath: Directory.systemTemp.path).withEnv({
        'APP_ENV': 'testing',
        'DB_DATABASE': ':memory:',
        'HORIZON_STORE': store,
        'HORIZON_STORE_MAX_PER_STATUS': '500',
        'REDIS_PREFIX': 'shop-database-',
        ...env,
      }),
    ).create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  for (final (label, wire) in [
    (
      'withHorizon() first',
      (ApplicationBuilder b) => b.withHorizon(createApp: createApp).withRedis(),
    ),
    (
      'withRedis() first',
      (ApplicationBuilder b) => b.withRedis().withHorizon(createApp: createApp),
    ),
  ]) {
    test('HORIZON_STORE=redis, $label', () async {
      final app = await boot(wire);
      final store = app.container.make<HorizonStore>();
      expect(store, isA<RedisHorizonStore>());
      store as RedisHorizonStore;
      expect(store.prefix, 'shop-database-');
      expect(store.maxPerStatus, 500);
    });
  }

  for (final (label, wire) in [
    (
      'withHorizon() first',
      (ApplicationBuilder b) => b.withHorizon(createApp: createApp).withRedis(),
    ),
    (
      'withRedis() first',
      (ApplicationBuilder b) => b.withRedis().withHorizon(createApp: createApp),
    ),
  ]) {
    test('the record of the last job reaches Redis at the shutdown, '
        '$label', () async {
      final redis = await _FakeRedis.start();
      addTearDown(redis.close);
      final app = await boot(wire, env: {'REDIS_URL': redis.url});
      await app.container.make<HorizonStore>().record(
        RecordedJob(
          uuid: 'last-job',
          name: 'SendInvoice',
          queue: 'default',
          status: 'completed',
          at: Clock.now().millisecondsSinceEpoch,
        ),
      );
      // It waits in the buffer.
      expect(redis.received, isNot(contains(contains('last-job'))));
      await app.shutdown();
      expect(redis.received, contains(contains('last-job')));
    });
  }

  test('HORIZON_STORE=redis without withRedis() stops the boot', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'HORIZON_STORE': 'redis',
        })
        .withHorizon(createApp: createApp)
        .create();
    await expectLater(app.boot(), throwsA(isA<ConfigException>()));
  });

  test('HORIZON_STORE_MAX_PER_STATUS below 1 is a config error', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'HORIZON_STORE_MAX_PER_STATUS': '0',
        })
        .withHorizon(createApp: createApp)
        .create();
    await expectLater(app.boot(), throwsA(isA<ConfigException>()));
  });
}
