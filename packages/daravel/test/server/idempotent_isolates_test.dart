import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/free_port.dart';

/// Where the workers find the database and the store of the test: they are
/// given nothing but the top-level factory.
const String _database = 'orders.sqlite';

Application _serve(String store) => Application.configure(basePath: _base.path)
    .withEnv({
      'APP_ENV': 'testing',
      'DB_CONNECTION': 'sqlite',
      'DB_DATABASE': '${_base.path}${Platform.pathSeparator}$_database',
      'PENNANT_STORE': 'database',
      'CACHE_STORE': store,
    })
    .withLogLevel(LogLevel.critical)
    .withMiddleware(
      (m) => m.use([
        FunctionalMiddleware(
          (request, next) async =>
              (await next(request))
                  .withHeader('x-isolate', '${Isolate.current.debugName}'),
        ),
      ]),
    )
    .withRouting(
      apiPrefix: '',
      api: (router) => router.post('/orders', (request) async {
        // Long enough for every other request to arrive meanwhile.
        await Future<void>.delayed(const Duration(milliseconds: 300));
        final id = await DB.table('orders').insertGetId({
          'item': await request.input<String>('item'),
          'isolate': Isolate.current.debugName,
        });
        return Response.created({'order': id});
      }).idempotent(),
    )
    .create();

/// One directory per test process, so that the isolates find it again.
final Directory _base = Directory(
  '${Directory.systemTemp.path}${Platform.pathSeparator}'
  'daravel_idempotent_$pid',
);

Application _processStore() => _serve('process');
Application _databaseStore() => _serve('database');

void main() {
  for (final (store, factory) in [
    ('process', _processStore),
    ('database', _databaseStore),
  ]) {
    test('50 identical posts to 4 isolates at once make one row '
        '($store store)', () async {
      _base.createSync(recursive: true);
      addTearDown(() async {
        try {
          await _base.delete(recursive: true);
        } on FileSystemException {
          // Windows may still hold the database; it is a temporary file.
        }
      });
      final app = factory();
      await app.boot();
      final schema = SchemaBuilder(
        await app.container.make<DatabaseManager>().executor(),
      );
      await const CreateCacheTable().up(schema);
      await schema.create('orders', (table) {
        table.id();
        table.string('item');
        table.string('isolate');
      });
      final port = await freePort();
      final supervisor = Supervisor(
        factory,
        ServeOptions(
          host: '127.0.0.1',
          port: port,
          isolates: 4,
          handleSignals: false,
          shutdownTimeout: const Duration(seconds: 5),
        ),
        logger: Logger(minimumLevel: LogLevel.critical),
      );
      await supervisor.start();
      addTearDown(supervisor.stop);

      final isolates = <String?>{};
      Future<(int, String, bool)> post(int order) async {
        // A connection each: the kernel spreads them over the isolates.
        final client = HttpClient();
        try {
          final request = await client.postUrl(
            Uri.parse('http://127.0.0.1:$port/orders'),
          );
          request.headers
            ..contentType = ContentType.json
            ..set('idempotency-key', '"order-$order"');
          request.write(jsonEncode({'item': 'tea'}));
          final response = await request.close();
          isolates.add(response.headers.value('x-isolate'));
          return (
            response.statusCode,
            await utf8.decodeStream(response),
            response.headers.value('idempotency-replayed') == 'true',
          );
        } finally {
          client.close();
        }
      }

      // On a busy machine the kernel may give one isolate all 50: that proves
      // nothing, so another order is tried.
      var order = 0;
      do {
        order++;
        isolates.clear();
        final answers = await Future.wait([
          for (var i = 0; i < 50; i++) post(order),
        ]);
        expect([
          for (final (status, _, _) in answers) status,
        ], everyElement(anyOf(201, 409)));
        expect(answers.where((a) => a.$1 == 201 && !a.$3), hasLength(1));
      } while (isolates.length == 1 && order < 20);
      expect(isolates.length, greaterThan(1));

      final later = await Future.wait([
        for (var i = 0; i < 20; i++) post(order),
      ]);
      expect(later, everyElement((201, '{"order":$order}', true)));

      final rows = await app.container
          .make<DatabaseManager>()
          .table('orders')
          .get();
      expect(rows, hasLength(order));
      await app.shutdown();
    }, timeout: const Timeout(Duration(seconds: 100)));
  }
}
