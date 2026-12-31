import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What a mail server answers late, or against the protocol, and what the
/// caller does meanwhile.
void main() {
  late _Server server;

  setUp(() async => server = await _Server.start());
  tearDown(() => server.close());

  Mailer mailer({Duration timeout = const Duration(seconds: 5)}) {
    final config = MailConfig(
      mailer: 'smtp',
      from: MailAddress('noreply@daravel.dev'),
      port: server.port,
      timeout: timeout,
    );
    return Mailer(config, SmtpTransport(config));
  }

  MailMessage message({List<MailAddress>? to}) => MailMessage(
    from: MailAddress('noreply@daravel.dev'),
    to: to ?? [MailAddress('ana@example.com')],
    subject: 'Hi',
    text: 'Hello',
  );

  test('a list of recipients that changes while the message is on its way '
      'changes nothing in it', () async {
    final greeting = Completer<void>();
    server.greeting = greeting.future;
    final to = [MailAddress('ana@example.com')];
    final sending = mailer().sendMessage(message(to: to));
    await server.connected.future;
    to[0] = MailAddress('budi@example.com');
    greeting.complete();

    final sent = await sending;

    expect(server.recipients, ['ana@example.com']);
    expect(server.accepted.single, contains('To: ana@example.com\r\n'));
    expect(sent.message.to.single.email, 'ana@example.com');
  });

  test('a reply with a refusal in one of its lines is no acceptance, nor is '
      'one that is malformed', () async {
    Future<Object?> answeredWith(String reply) async {
      server.onMessage = (client) async => client.write(reply);
      try {
        await mailer().sendMessage(message());
        return null;
      } on SmtpException catch (error) {
        return error.code ?? error.message;
      }
    }

    expect(await answeredWith('550-Rejected\r\n250 OK\r\n'), 550);
    expect(await answeredWith('550-Rejected\r\n554 Spam\r\n'), 554);
    expect(await answeredWith('250-OK\r\n550 Rejected\r\n'), 550);
    for (final reply in ['250XOK', '+25 OK', '2500 OK', 'OK']) {
      expect(await answeredWith('$reply\r\n'), 'Malformed reply: $reply');
    }
    // The text may be missing, on every line.
    for (final reply in ['250\r\n', '250-\r\n250\r\n', '250-a\r\n250 b\r\n']) {
      expect(await answeredWith(reply), isNull);
    }
  });
  test('codes of different kinds in one reply are no go-ahead', () async {
    server.toData = '354-Preparing\r\n250 OK\r\n';
    await expectLater(
      mailer().sendMessage(message()),
      throwsA(
        isA<SmtpException>()
            .having(
              (e) => e.message,
              'message',
              'Malformed reply: 354-Preparing 250 OK',
            )
            .having((e) => e.code, 'code', isNull),
      ),
    );
    expect(server.accepted, isEmpty);
  });

  test(
    'one that the server refuses too late, or never answers, is not',
    () async {
      server.onMessage = (client) async {
        await Future<void>.delayed(const Duration(milliseconds: 700));
        client.write('554 5.7.1 looks like spam\r\n');
      };
      final hasty = mailer(timeout: const Duration(milliseconds: 400));
      await expectLater(
        hasty.sendMessage(message()),
        throwsA(isA<SmtpException>().having((e) => e.code, 'code', 554)),
      );

      server.onMessage = (client) async {};
      final watch = Stopwatch()..start();
      await expectLater(
        hasty.sendMessage(message()),
        throwsA(
          isA<SmtpException>().having(
            (e) => e.message,
            'message',
            allOf(
              startsWith('No complete reply'),
              // The 400 ms and the two seconds more.
              contains(' within 2.4s.'),
              contains('may have accepted'),
              isNot(contains('has the whole message')),
            ),
          ),
        ),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    },
  );
}

/// A small SMTP server without extensions.
final class _Server {
  _Server._(this._socket) {
    _socket.listen(_serve);
  }

  static Future<_Server> start() async =>
      _Server._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  final ServerSocket _socket;
  int get port => _socket.port;

  /// Completes with the first connection.
  final Completer<void> connected = Completer<void>();

  /// What the greeting waits for.
  Future<void> greeting = Future.value();

  /// Answers a message that has come to its end.
  Future<void> Function(Socket client) onMessage = (client) async =>
      client.write('250 2.0.0 queued\r\n');

  /// Answers DATA.
  String toData = '354 go on\r\n';

  final List<String> commands = [];
  final List<String> recipients = [];

  /// The messages the server took, whatever it answered.
  final List<String> accepted = [];

  Future<void> _serve(Socket client) async {
    client.done.ignore();
    if (!connected.isCompleted) {
      connected.complete();
    }
    await greeting;
    client.write('220 fake.local ESMTP\r\n');
    StringBuffer? data;
    try {
      await for (final line
          in client
              .cast<List<int>>()
              .transform(utf8.decoder)
              .transform(const LineSplitter())) {
        if (data != null) {
          if (line == '.') {
            accepted.add('$data');
            data = null;
            unawaited(onMessage(client));
          } else {
            data.write('$line\r\n');
          }
          continue;
        }
        commands.add(line);
        final verb = line.split(' ').first;
        if (verb == 'RCPT') {
          recipients.add(line.substring('RCPT TO:<'.length, line.length - 1));
        }
        if (verb == 'DATA') {
          data = StringBuffer();
        }
        client.write(switch (verb) {
          'DATA' => toData,
          'QUIT' => '221 bye\r\n',
          _ => '250 ok\r\n',
        });
      }
    } on SocketException {
      // The client went away.
    }
    client.destroy();
  }

  Future<void> close() => _socket.close();
}
