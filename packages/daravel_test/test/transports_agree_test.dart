/// What a test sees of an application does not depend on the way its
/// [TestClient] goes.
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

void main() {
  for (final transport in TestTransport.values) {
    group('${transport.name}:', () {
      late Application app;
      late TestClient client;

      setUp(() async {
        app = Application.configure(basePath: Directory.systemTemp.path)
            .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withLogLevel(LogLevel.critical)
            .withRouting(
              web: (router) {
                router.get('/orders', (Request request) async {
                  return {'count': await DB.table('orders').count()};
                });
                router.get('/named', (Request request) {
                  return Response.text('ok').withHeader('x-name', 'Zoë €');
                });
              },
            )
            .create();
        await app.boot();
        addTearDown(app.shutdown);
        client = TestClient(app, transport: transport);
      });

      test('a request in a transaction of the test is in it, and the next '
          'one is not', () async {
        Future<void> expectCount(int count) async =>
            (await client.get('/orders'))
                .assertOk()
                .assertJsonPath('count', count);

        await app.run(() async {
          await DB.statement('create table orders (id integer)');
          await DB.transaction(() async {
            await DB.table('orders').insert({'id': 1});
            await expectCount(1);
          });
          await expectCount(1);
          await DB.transaction(() async {
            await DB.table('orders').insert({'id': 2});
            await expectCount(2);
          });
        });
        await expectCount(2);
      });

      test('a header that is not ASCII is the text that was given', () async {
        (await client.get('/named')).assertHeader('x-name', 'Zoë €');
      });
    });
  }
}
