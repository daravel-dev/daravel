// ClientSockets, as the native engine, is experimental (#762).
// ignore_for_file: experimental_member_use
import 'dart:io' hide HttpException;

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/options_refused.dart';

/// `dart:io` throws a bare [OSError] for a socket whose peer is gone in two
/// places: where an option is set (macOS answers `EINVAL`), which its
/// `HttpClient` and `HttpServer` do with every connection, and at the end of
/// a connect that was reset at once (every system).
void main() {
  /// Runs [body]; every connect in it ends with such an error.
  Future<T> resetAtOnce<T>(Future<T> Function() body) => IOOverrides.runZoned(
    body,
    socketConnect: (host, port, {sourceAddress, sourcePort = 0, timeout}) =>
        _reset(),
    socketStartConnect: (host, port, {sourceAddress, sourcePort = 0}) async =>
        ConnectionTask.fromSocket(_reset(), () {}),
  );

  Application app() =>
      Application.configure(basePath: Directory.systemTemp.path)
          .withEnv({
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            'LOG_LEVEL': 'emergency',
          })
          .withRouting(
            apiPrefix: '',
            api: (router) {
              router.get('/hello', (_) => 'hello');
            },
          )
          .create();

  test('ClientSockets tells it as a SocketException', () async {
    ClientSockets.use((host, port, {timeout}) => throw invalidArgument);
    addTearDown(() => ClientSockets.use(null));
    await expectLater(
      ClientSockets.connect('127.0.0.1', 5432, client: 'test'),
      throwsA(
        isA<SocketException>()
            .having((e) => e.osError, 'osError', same(invalidArgument))
            .having((e) => e.port, 'port', 5432),
      ),
    );
  });

  test('a server serves a connection that takes no option', () async {
    final served = app();
    await served.boot();
    final engine = ServerEngine(
      served,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: served.kernel,
      logger: Logger(minimumLevel: LogLevel.emergency),
    );
    await SocketOptionsRefused.acceptedBy(engine.start);
    addTearDown(engine.stop);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    for (var i = 0; i < 3; i++) {
      final request = await client.get('127.0.0.1', engine.port!, '/hello');
      request.persistentConnection = false;
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      expect(response.statusCode, 200);
      await response.drain<void>();
    }
    expect(engine.uncaughtErrors, 0);
  });

  test('the HTTP client tells it as a ConnectionException', () async {
    final factory = HttpClientFactory();
    await expectLater(
      resetAtOnce(() => factory.request().get('http://127.0.0.1:1/')),
      throwsA(
        isA<ConnectionException>()
            .having((e) => e.mayHaveBeenSent, 'mayHaveBeenSent', isFalse)
            .having((e) => e.message, 'message', contains('Could not reach')),
      ),
    );
  });

  test('the upstream of a proxy is a bad gateway', () async {
    final proxy = UpstreamProxy(Uri.parse('http://127.0.0.1:1'));
    await expectLater(
      resetAtOnce(() => proxy.forward(Request.fake())),
      throwsA(isA<HttpException>().having((e) => e.status, 'status', 502)),
    );
  });

  test('mail tells it as an SmtpException', () async {
    final transport = SmtpTransport(
      MailConfig(
        mailer: 'smtp',
        from: MailAddress('noreply@daravel.dev'),
        port: 1,
      ),
    );
    await expectLater(
      resetAtOnce(
        () => transport.send(
          MailMessage(
            from: MailAddress('noreply@daravel.dev'),
            to: [MailAddress('ana@example.com')],
            subject: 'Hi',
            text: 'Hello',
          ),
          'Subject: Hi\r\n\r\nHello\r\n',
        ),
      ),
      throwsA(
        isA<SmtpException>().having(
          (e) => '$e',
          'text',
          contains('Cannot connect'),
        ),
      ),
    );
  });
}

/// Fails once somebody listens.
Future<Socket> _reset() => Future(() => throw invalidArgument);
