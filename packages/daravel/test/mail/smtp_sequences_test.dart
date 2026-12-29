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
          'DATA' => '354 go on\r\n',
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
