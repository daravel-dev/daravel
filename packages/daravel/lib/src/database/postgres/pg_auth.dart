import 'dart:async';
import 'dart:io';

import 'package:postgres/messages.dart' as messages;
import 'package:postgres/postgres.dart' as pg;
import 'package:stream_channel/stream_channel.dart';

/// How a PostgreSQL server may ask for the password (`DB_REQUIRE_AUTH`), the
/// same for every connection Daravel opens.
final class PgAuthPolicy {
  /// Takes only [accepted], by libpq's names; without it, whatever keeps the
  /// password from those who listen: in clear text only where [isPrivate].
  const PgAuthPolicy(this.accepted, {required this.isPrivate});

  /// The policy of a connection to [endpoint].
  PgAuthPolicy.of(
    pg.Endpoint endpoint,
    pg.SslMode sslMode, [
    Set<String>? accepted,
  ]) : this(
         accepted,
         isPrivate: sslMode != pg.SslMode.disable || _isLocal(endpoint),
       );

  /// What `DB_REQUIRE_AUTH` may name.
  static const Set<String> methods = {
    'scram-sha-256',
    'md5',
    'password',
    'none',
  };

  /// The methods of [methods] that are allowed, null when none are named.
  final Set<String>? accepted;

  /// Whether listening on the way is no use: the connection has TLS, or does
  /// not leave this machine. Who answers in place of the server still reads
  /// everything, unless TLS checks the certificate (`verify-full`).
  final bool isPrivate;

  static bool _isLocal(pg.Endpoint endpoint) =>
      endpoint.isUnixSocket ||
      endpoint.host.toLowerCase() == 'localhost' ||
      (InternetAddress.tryParse(endpoint.host)?.isLoopback ?? false);

  /// Throws a [pg.PgException] when the server may not ask for [method], one
  /// of [methods] (`none`: it lets the client in without asking).
  void check(String method) {
    final accepted = this.accepted;
    if (accepted != null && !accepted.contains(method)) {
      throw _refused(
        method == 'none'
            ? 'The PostgreSQL server asked for no login, and DB_REQUIRE_AUTH '
                  'allows only ${accepted.join(', ')}.'
            : 'The PostgreSQL server asked for a login with $method, and '
                  'DB_REQUIRE_AUTH allows only ${accepted.join(', ')}.',
      );
    }
    if (accepted == null && method == 'password' && !isPrivate) {
      throw _refused(
        'The PostgreSQL server asked for the password in clear text, and this '
        'connection has no TLS: anybody on the way could read it. Use TLS '
        '(DB_SSLMODE=require or verify-full), or allow it with '
        'DB_REQUIRE_AUTH=password.',
      );
    }
  }

  static pg.PgException _refused(String message) =>
      pg.PgException(message, severity: pg.Severity.fatal);

  /// The same for a connection of `package:postgres`: it sees each request of
  /// the server before the package answers it.
  StreamChannelTransformer<messages.Message, messages.Message> get guard =>
      _Guard(this);
}

final class _Guard
    implements StreamChannelTransformer<messages.Message, messages.Message> {
  _Guard(this._policy);

  final PgAuthPolicy _policy;

  @override
  StreamChannel<messages.Message> bind(
    StreamChannel<messages.Message> channel,
  ) {
    final login = PgAuthSequence(_policy);
    var isRefused = false;
    return StreamChannel.withCloseGuarantee(
      channel.stream.transform(
        StreamTransformer.fromHandlers(
          handleData: (message, sink) {
            if (isRefused) {
              return;
            }
            if (message is messages.AuthenticationMessage) {
              try {
                login.request(message.type);
              } on pg.PgException catch (error) {
                isRefused = true;
                sink.addError(error);
                return;
              }
            }
            sink.add(message);
          },
        ),
      ),
      channel.sink,
    );
  }
}

/// The requests of a server while one connection logs in, against a
/// [PgAuthPolicy].
final class PgAuthSequence {
  /// Starts with nothing asked yet.
  PgAuthSequence(this._policy);

  final PgAuthPolicy _policy;
  bool _asked = false;
  bool _isProved = true;

  /// The server sends the authentication request [type]. Throws a
  /// [pg.PgException] when it may not, before anything is answered.
  void request(int type) {
    switch (type) {
      case messages.AuthenticationMessageType.ok:
        if (!_asked) {
          _policy.check('none');
        } else if (!_isProved) {
          throw PgAuthPolicy._refused(
            'The server ended the SCRAM login without proving that it knows '
            'the password.',
          );
        }
      case messages.AuthenticationMessageType.clearTextPassword:
        _ask('password');
      case messages.AuthenticationMessageType.md5Password:
        _ask('md5');
      case messages.AuthenticationMessageType.sasl:
        _ask('scram-sha-256');
        _isProved = false;
      case messages.AuthenticationMessageType.saslFinal:
        // Checked by whoever answers: a wrong signature ends the login.
        _isProved = true;
    }
  }

  /// A server asks for one kind of login, once.
  void _ask(String method) {
    if (_asked) {
      throw PgAuthPolicy._refused(
        'The server asked for a second login ($method).',
      );
    }
    _policy.check(method);
    _asked = true;
  }
}
