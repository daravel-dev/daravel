/// What the application does once it has answered is done when a request of
/// a [TestClient] returns, whichever way the client goes.
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final class _Terminable implements TerminableMiddleware {
  _Terminable(this.log);

  final List<String> log;

  @override
  Future<Response> handle(Request request, Next next) => next(request);

  @override
  Future<void> terminate(Request request, Response response) async {
    await Future<void>.delayed(const Duration(milliseconds: 5));
    log.add('terminate ${response.status} ${Request.current == request}');
  }
}

/// Changes the answer when it is on its way already.
final class _TooLate implements TerminableMiddleware {
  const _TooLate();

  @override
  Future<Response> handle(Request request, Next next) => next(request);

  @override
  void terminate(Request request, Response response) => response.headers
    ..remove('set-cookie')
    ..set('x-late', 'yes');
}

void main() {
  for (final transport in TestTransport.values) {
    group('${transport.name}:', () {
      late Directory dir;
      late List<String> log;
      late TestClient client;

      setUp(() async {
        log = <String>[];
        dir = Directory.systemTemp.createTempSync('daravel_after');
        final app = Application.configure(basePath: dir.path)
            .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withLogLevel(LogLevel.critical)
            .withRouting(
              web: (router) {
                router
                    .get('/deferred', (Request request) {
                      request
                        ..defer(() => throw StateError('one that fails'))
                        ..defer(() async {
                          await Future<void>.delayed(
                            const Duration(milliseconds: 5),
                          );
                          log.add('deferred ${Request.current == request}');
                        });
                      return Response.text('ok');
                    })
                    .middleware([_Terminable(log)]);
                router.get('/stream', (Request request) {
                  request.defer(() => log.add('deferred'));
                  return Response.stream(() async* {
                    yield const [111];
                    log.add('written');
                    yield const [107];
                  }(), contentType: 'text/plain');
                });
                router.get('/file', (Request request) {
                  final file = File('${dir.path}/export.txt')
                    ..writeAsStringSync('the export');
                  request.defer(file.deleteSync);
                  return Response.file(file);
                });
                router.get('/cut', (Request request) {
                  request.defer(() => log.add('deferred'));
                  return Response.stream(() async* {
                    yield const [111];
                    throw StateError('half way');
                  }(), contentType: 'text/plain');
                });
                router
                    .get(
                      '/cookie',
                      (Request request) =>
                          Response.text('ok').withCookie('seen', '1'),
                    )
                    .middleware([const _TooLate()]);
                router.get('/boom', (Request request) {
                  request.defer(() => log.add('deferred'));
                  throw StateError('boom');
                });
              },
            )
            .create();
        await app.boot();
        addTearDown(() => dir.deleteSync(recursive: true));
        addTearDown(app.shutdown);
        client = TestClient(app, transport: transport);
      });

      test('terminate() and the deferred callbacks have run', () async {
        expect((await client.get('/deferred')).assertOk().body, 'ok');
        expect(log, ['terminate 200 true', 'deferred true']);
      });

      test('after a streamed body, once that is read', () async {
        expect((await client.get('/stream')).assertOk().body, 'ok');
        expect(log, ['written', 'deferred']);
      });

      test('a file that is deleted once it was sent arrives', () async {
        expect((await client.get('/file')).assertOk().body, 'the export');
        expect(File('${dir.path}/export.txt').existsSync(), isFalse);
      });

      test('after a body that failed half way', () async {
        await expectLater(client.get('/cut'), throwsA(anything));
        expect(log, ['deferred']);
      });

      test(
        'what it does to the answer then changes nothing any more',
        () async {
          final response = (await client.get('/cookie')).assertOk();
          expect(response.headers.first('set-cookie'), startsWith('seen=1'));
          expect(response.headers.first('x-late'), isNull);
        },
      );

      test('after a 500 too', () async {
        (await client.get('/boom')).assertStatus(500);
        expect(log, ['deferred']);
      });
    });
  }
}
