/// A request that fails without an answer that says so (an error nobody
/// waits for, a body that stops half way) fails the call of a [TestClient],
/// whichever way it goes, and with the reason.
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

void main() {
  for (final transport in TestTransport.values) {
    group('${transport.name}:', () {
      late TestClient client;

      setUp(() async {
        final app = Application.configure(basePath: Directory.systemTemp.path)
            .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withLogLevel(LogLevel.critical)
            .withRouting(
              web: (router) {
                router.get('/plain', (Request request) async {
                  await Future<void>.delayed(const Duration(milliseconds: 10));
                  return Response.text('ok');
                });
                router.get('/stray', (Request request) async {
                  unawaited(Future<void>.error(StateError('nobody waits')));
                  await Future<void>.delayed(const Duration(milliseconds: 5));
                  return Response.text('ok');
                });
                Response cut(Request request) => Response.stream(() async* {
                  yield const [111];
                  throw StateError('half way');
                }(), contentType: 'text/plain');
                router.get('/cut', cut);
                router.post('/cut', cut);
              },
            )
            .create();
        await app.boot();
        addTearDown(app.shutdown);
        client = TestClient(app, transport: transport);
      });

      test(
        'an error that nobody waits for, and only its own request',
        () async {
          final others = [client.get('/plain'), client.get('/plain')];
          await expectLater(
            client.get('/stray'),
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'text',
                'nobody waits',
              ),
            ),
          );
          for (final other in await Future.wait(others)) {
            other.assertOk();
          }
          (await client.get('/plain')).assertOk();
        },
      );

      test('a body that stops half way says why', () async {
        await expectLater(
          client.get('/cut'),
          throwsA(
            predicate((Object e) => '$e'.contains('half way'), 'says why'),
          ),
        );
        (await client.get('/plain')).assertOk();
      });

      test('also to a request whose body nobody has read', () async {
        await expectLater(
          client.post('/cut', json: {'x': 'a' * (1 << 20)}),
          throwsA(
            predicate((Object e) => '$e'.contains('half way'), 'says why'),
          ),
        );
        (await client.get('/plain')).assertOk();
      });
    });
  }
}
