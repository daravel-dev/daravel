import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'mail_config.dart';
import 'message.dart';
import 'transport.dart';

/// An SMTP reply the transport did not expect, or a connection that failed.
final class SmtpException implements Exception {
  /// An SMTP failure with [message] and the server's [code].
  const SmtpException(this.message, [this.code]) : cause = null;

  /// A failure of the connection itself ([cause]: the `SocketException`,
  /// `HandshakeException` or `TimeoutException` it came from).
  const SmtpException.connection(this.message, Object this.cause) : code = null;

  /// What failed.
  final String message;

  /// The reply code (`535`, `550`, ...), when the server sent one.
  final int? code;

  /// The socket or TLS error behind a connection failure.
  final Object? cause;

  @override
  String toString() =>
      'SmtpException: $message${code == null ? '' : ' ($code)'}';
}

/// Sends mail over SMTP (`MAIL_MAILER=smtp`), one connection per message:
/// EHLO, STARTTLS when offered (or TLS from the start with smtps), AUTH
/// PLAIN or LOGIN when credentials are set and the server offers AUTH, then
/// the message with its lines dot-stuffed. Every step is bounded by
/// [MailConfig.timeout], from the command to the last line of its reply; the
/// reply to the message itself may take two seconds more.
final class SmtpTransport implements MailTransport {
  /// Sends over SMTP with [config]; the certificate callback can accept a
  /// self-signed server in development.
  SmtpTransport(this.config, {this.securityContext, this.onBadCertificate});

  /// The mail settings.
  final MailConfig config;

  /// For servers with private certificates (tests, internal relays).
  final SecurityContext? securityContext;

  /// Decides about a certificate the platform does not trust.
  final bool Function(X509Certificate certificate)? onBadCertificate;

  @override
  Future<void> send(MailMessage message, String mime) async {
    final session = await _SmtpSession.open(this);
    try {
      await session.deliver(message, mime);
    } finally {
      await session.close();
    }
  }

  @override
  Future<void> close() async {}
}

final class _SmtpSession {
  _SmtpSession(this._transport, this._socket) {
    _listen();
  }

  /// Connects; the session owns the socket and closes it in [close].
  static Future<_SmtpSession> open(SmtpTransport transport) async {
    final config = transport.config;
    try {
      return _SmtpSession(
        transport,
        config.implicitTls
            ? await SecureSocket.connect(
                config.host,
                config.port,
                context: transport.securityContext,
                onBadCertificate: transport.onBadCertificate,
                timeout: config.timeout,
              )
            : await Socket.connect(
                config.host,
                config.port,
                timeout: config.timeout,
              ),
      );
    } on Object catch (error) {
      if (!_isConnectionError(error)) {
        rethrow;
      }
      throw SmtpException.connection(
        'Cannot connect to ${config.host}:${config.port}: $error',
        error,
      );
    }
  }

  /// The errors a socket or a TLS handshake fails with. `dart:io` has a bare
  /// [OSError] for a connection that is reset the moment it is made.
  static bool _isConnectionError(Object error) =>
      error is SocketException ||
      error is OSError ||
      error is TlsException ||
      error is TimeoutException;

  final SmtpTransport _transport;
  Socket _socket;
  StreamSubscription<List<int>>? _subscription;
  final StringBuffer _buffer = StringBuffer();
  final List<String> _lines = [];

  /// What the server sent since its last complete reply, in bytes.
  int _received = 0;

  /// The most one reply may hold: RFC 5321 allows 512 bytes a line, and
  /// the longest reply, to EHLO, has a line per extension.
  static const int _maxReply = 64 * 1024;

  Completer<void>? _waiting;
  Object? _error;
  bool _done = false;

  /// Whether a reply did not come in time: it may still come.
  bool _unanswered = false;

  /// How long the goodbye may take, and how much longer than the other
  /// replies the one to the message itself: given up on, it is sent again by
  /// the queue, although the server may have it (RFC 5321 §4.5.3.2.6 asks for
  /// ten minutes there).
  static const Duration _patience = Duration(seconds: 2);

  MailConfig get _config => _transport.config;

  void _listen() {
    // A write to a connection the server reset or closed fails on the
    // socket's done future, not in the write; unobserved, that error
    // escapes to the caller's zone as a bare SocketException. It fails the
    // next reply instead, as a read error does.
    unawaited(
      _socket.done.then<void>(
        (_) {},
        onError: (Object error) {
          _error ??= error;
          _wake();
        },
      ),
    );
    _subscription = _socket.listen(
      (bytes) {
        _received += bytes.length;
        if (_received > _maxReply) {
          _error ??= const SmtpException(
            'The server sent more than 64 KiB in one reply.',
          );
          _lines.clear();
          _buffer.clear();
          unawaited(_subscription?.cancel());
          _wake();
          return;
        }
        _buffer.write(latin1.decode(bytes));
        final text = _buffer.toString();
        var start = 0;
        for (
          var newline = text.indexOf('\n');
          newline >= 0;
          newline = text.indexOf('\n', start)
        ) {
          _lines.add(text.substring(start, newline).replaceAll('\r', ''));
          start = newline + 1;
        }
        _buffer
          ..clear()
          ..write(text.substring(start));
        _wake();
      },
      onError: (Object error) {
        _error = error;
        _wake();
      },
      onDone: () {
        _done = true;
        _wake();
      },
    );
  }

  void _wake() {
    final waiting = _waiting;
    _waiting = null;
    waiting?.complete();
  }

  static final RegExp _replyLine = RegExp(r'^\d{3}(?:[ -]|$)');

  /// The next complete reply: its code and its lines' text. All of it has
  /// to arrive within the timeout, not each part of it.
  Future<({int code, List<String> lines})> _reply({
    bool ofMessage = false,
  }) async {
    final limit = _config.timeout + (ofMessage ? _patience : Duration.zero);
    final started = Stopwatch()..start();
    final lines = <String>[];
    while (true) {
      while (_lines.isEmpty) {
        if (_error case final error?) {
          if (error is SmtpException) {
            throw error;
          }
          throw SmtpException.connection('Connection failed: $error', error);
        }
        if (_done) {
          throw const SmtpException('The server closed the connection.');
        }
        final waiting = _waiting = Completer<void>();
        await waiting.future.timeout(
          limit - started.elapsed,
          onTimeout: () {
            _unanswered = true;
            final milliseconds = limit.inMilliseconds;
            final seconds = milliseconds % 1000 == 0
                ? limit.inSeconds
                : milliseconds / 1000;
            throw SmtpException(
              'No complete reply from ${_config.host}:${_config.port} within '
              '${seconds}s.'
              '${ofMessage ? ' The server may have accepted the message or '
                        'not.' : ''}',
            );
          },
        );
      }
      final line = _lines.removeAt(0);
      if (!_replyLine.hasMatch(line)) {
        throw SmtpException('Malformed reply: $line');
      }
      lines.add(line);
      // "250-..." continues, "250 ..." ends the reply.
      if (line.length < 4 || line[3] != '-') {
        _received = 0;
        final codes = [
          for (final line in lines) int.parse(line.substring(0, 3)),
        ];
        if (codes.any((code) => code ~/ 100 != codes.last ~/ 100)) {
          // "550-..." and then "250 ...": no answer to go by. A refusal in it
          // still gives the error its code.
          final highest = codes.reduce(max);
          throw SmtpException(
            'Malformed reply: ${lines.join(' ')}',
            highest < 400 ? null : highest,
          );
        }
        return (
          code: codes.last,
          lines: [
            for (final line in lines) line.length > 4 ? line.substring(4) : '',
          ],
        );
      }
    }
  }

  Future<({int code, List<String> lines})> _expect(
    Set<int> codes, [
    String? command,
    String? label,
    bool ofMessage = false,
  ]) async {
    if (command != null) {
      _socket.write('$command\r\n');
    }
    final reply = await _reply(ofMessage: ofMessage);
    if (!codes.contains(reply.code)) {
      // The label names the step, never the line sent: the lines of AUTH
      // LOGIN are the base64 user and password, and this message reaches
      // failed_jobs and the log.
      final shown =
          label ??
          (command == null
              ? 'greeting'
              : command.startsWith('AUTH')
              ? 'AUTH'
              : command.split(' ').first);
      throw SmtpException('$shown: ${reply.lines.join(' ')}', reply.code);
    }
    return reply;
  }

  Future<Set<String>> _ehlo() async {
    final reply = await _expect({250}, 'EHLO ${_config.localDomain}');
    return {for (final line in reply.lines.skip(1)) line.toUpperCase()};
  }

  Future<void> deliver(MailMessage message, String mime) async {
    await _expect({220});
    var extensions = await _ehlo();
    final secure = _socket is SecureSocket;
    if (!secure && extensions.contains('STARTTLS')) {
      await _expect({220}, 'STARTTLS');
      await _subscription?.cancel();
      // Bounded like every other step: a server that answers 220 and then
      // stalls the handshake would hold the send (and its job) for ever.
      try {
        _socket = await SecureSocket.secure(
          _socket,
          host: _config.host,
          context: _transport.securityContext,
          onBadCertificate: _transport.onBadCertificate,
        ).timeout(_config.timeout);
      } on Object catch (error) {
        if (!_isConnectionError(error)) {
          rethrow;
        }
        // The plain socket was handed to the handshake; nothing else will
        // close it.
        _done = true;
        _socket.destroy();
        throw SmtpException.connection(
          'STARTTLS handshake failed: $error',
          error,
        );
      }
      _lines.clear();
      _buffer.clear();
      _received = 0;
      _listen();
      extensions = await _ehlo();
    } else if (!secure && _config.requireTls) {
      throw const SmtpException(
        'MAIL_ENCRYPTION=tls but the server does not offer STARTTLS.',
      );
    }
    await _authenticate(extensions);
    await _expect({250}, 'MAIL FROM:<${message.from.email}>');
    for (final recipient in message.recipients) {
      await _expect({250, 251}, 'RCPT TO:<${recipient.email}>');
    }
    await _expect({354}, 'DATA');
    // Dot-stuffing: a line starting with "." gets another one.
    final body = mime.replaceAll('\r\n.', '\r\n..');
    _socket.write(body.startsWith('.') ? '.$body' : body);
    if (!body.endsWith('\r\n')) {
      _socket.write('\r\n');
    }
    await _expect({250}, '.', null, true);
  }

  static final RegExp _authSeparator = RegExp('[ =]');

  Future<void> _authenticate(Set<String> extensions) async {
    final user = _config.username;
    if (user == null || user.isEmpty) {
      return;
    }
    final offers = [
      for (final extension in extensions)
        if (extension.split(_authSeparator) case ['AUTH', ...final methods])
          methods,
    ];
    if (offers.isEmpty) {
      // As in Laravel: a server that asks for no login gets none. One
      // that needs it refuses MAIL FROM.
      return;
    }
    final password = _config.password ?? '';
    final auth = {
      for (final methods in offers) ...methods.where((m) => m.isNotEmpty),
    };
    if (auth.contains('PLAIN')) {
      final token = base64.encode(utf8.encode('\u0000$user\u0000$password'));
      await _expect({235}, 'AUTH PLAIN $token');
    } else if (auth.contains('LOGIN')) {
      await _expect({334}, 'AUTH LOGIN');
      await _expect({334}, base64.encode(utf8.encode(user)), 'AUTH');
      await _expect({235}, base64.encode(utf8.encode(password)), 'AUTH');
    } else {
      throw SmtpException(
        'The server offers no supported AUTH method (${auth.join(', ')}).',
      );
    }
  }

  Future<void> close() async {
    try {
      // The next reply would be the one that did not come, not QUIT's.
      if (!_done && _error == null && !_unanswered) {
        _socket.write('QUIT\r\n');
        await _reply().timeout(_patience);
      }
    } on Object {
      // The message is already accepted; a missing QUIT reply is harmless.
    }
    await _subscription?.cancel();
    _socket.destroy();
  }
}
