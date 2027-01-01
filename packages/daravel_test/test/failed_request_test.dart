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

      if (transport == .socket) {
        test(
          'also where the client hears of a reset, and not of an end that '
          'came too soon',
          () => HttpOverrides.runZoned(
            () => expectLater(
              client.post('/cut'),
              throwsA(
                predicate((Object e) => '$e'.contains('half way'), 'says why'),
              ),
            ),
            createHttpClient: (_) =>
                _ResetClient(_RealOverrides().createHttpClient(null)),
          ),
        );
      }
    });
  }
}

final class _RealOverrides extends HttpOverrides {}

/// A client whose every answer ends with a reset, whatever the system makes of
/// the end of its connection.
final class _ResetClient implements HttpClient {
  _ResetClient(this._inner);

  final HttpClient _inner;

  @override
  set userAgent(String? value) => _inner.userAgent = value;

  @override
  set autoUncompress(bool value) => _inner.autoUncompress = value;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _ResetRequest(await _inner.openUrl(method, url));

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _ResetRequest implements HttpClientRequest {
  _ResetRequest(this._inner);

  final HttpClientRequest _inner;

  @override
  HttpHeaders get headers => _inner.headers;

  @override
  set followRedirects(bool value) => _inner.followRedirects = value;

  @override
  set persistentConnection(bool value) => _inner.persistentConnection = value;

  @override
  Future<HttpClientResponse> close() async {
    try {
      await (await _inner.close()).drain<void>();
    } on IOException {
      // The answer ended too soon, or was reset.
    }
    throw const SocketException('Connection reset by peer');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
