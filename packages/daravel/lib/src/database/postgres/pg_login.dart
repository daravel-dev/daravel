import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:postgres/postgres.dart' as pg;

import 'pg_auth.dart';

/// Answers the authentication requests of a PostgreSQL server, one after the
/// other, for a connection that is opening.
///
/// What it takes is what `package:postgres` takes: SCRAM-SHA-256, an md5
/// digest, and a password in clear text. More strictly than there, only what a
/// [PgAuthPolicy] allows; a login that began with SCRAM ends only after the
/// server has proved that it knows the password too; and the work the server
/// may ask for is bounded.
final class PgLogin {
  /// For [username] with [password], as [policy] allows.
  PgLogin({
    required this.username,
    required this.password,
    required PgAuthPolicy policy,
    String? nonce,
  }) : _requests = PgAuthSequence(policy),
       _nonce = nonce ?? _newNonce();

  /// Who logs in.
  final String username;

  /// The password, null when none is configured.
  final String? password;

  final PgAuthSequence _requests;

  /// The client's part of the SCRAM nonce: 24 bytes that nobody can guess.
  final String _nonce;

  static final Random _random = Random.secure();

  static String _newNonce() =>
      base64.encode([for (var i = 0; i < 24; i++) _random.nextInt(256)]);

  /// The most rounds of PBKDF2 a server may ask for. PostgreSQL uses 4096
  /// unless `scram_iterations` says otherwise; this many take about two
  /// seconds.
  static const int maxIterations = 1000000;

  /// The most rounds worked out at once (about 100 ms, and only for the first
  /// login of a user): more go to an isolate of their own, as nothing else
  /// would be served meanwhile.
  static const int _roundsHere = 20000;

  _Scram? _scram;

  /// The body of the PasswordMessage that answers the Authentication message
  /// with the body `bytes[start..end)`, or null when none is due. Throws a
  /// [pg.PgException] when the login cannot go on; [isDone] is true once the
  /// server has let the client in. A future when the answer is much work.
  FutureOr<Uint8List>? answer(Uint8List bytes, int start, int end) {
    if (end - start < 4) {
      throw _failed('The server sent a broken authentication request.');
    }
    final request = ByteData.sublistView(bytes, start, end).getInt32(0);
    final body = Uint8List.sublistView(bytes, start + 4, end);
    _requests.request(request);
    switch (request) {
      case 0: // AuthenticationOk
        if (_scram case final scram? when !scram.verified) {
          throw _failed(
            'The server ended the SCRAM login without proving that it knows '
            'the password.',
          );
        }
        isDone = true;
        return null;
      case 3: // AuthenticationCleartextPassword
        return _terminated(_password('clear text'));
      case 5: // AuthenticationMD5Password
        if (body.length != 4) {
          throw _failed('The server sent a broken authentication request.');
        }
        final inner = md5
            .convert(utf8.encode('${_password('md5')}$username'))
            .toString();
        final outer = md5.convert([...ascii.encode(inner), ...body]);
        return _terminated('md5$outer');
      case 10: // AuthenticationSASL
        final offered = _text(body).split('\x00').where((m) => m.isNotEmpty);
        if (!offered.contains('SCRAM-SHA-256')) {
          throw _failed(
            'Server does not support the SCRAM-SHA-256 SASL mechanism '
            '(offered: ${offered.join(', ')}).',
          );
        }
        final scram = _scram = _Scram(
          username,
          _password('SCRAM-SHA-256'),
          _nonce,
        );
        final first = utf8.encode(scram.first);
        final length = ByteData(4)..setInt32(0, first.length);
        return Uint8List.fromList([
          ...ascii.encode('SCRAM-SHA-256'),
          0,
          ...length.buffer.asUint8List(),
          ...first,
        ]);
      case 11: // AuthenticationSASLContinue
        final answer = _started.answer(_text(body));
        return answer is Future<String>
            ? answer.then(utf8.encode)
            : utf8.encode(answer);
      case 12: // AuthenticationSASLFinal
        _started.verify(_text(body));
        return null;
      default:
        throw _failed(
          'Unsupported authentication type $request, closing connection.',
        );
    }
  }

  /// Whether the server has let the client in.
  bool isDone = false;

  _Scram get _started =>
      _scram ??
      (throw _failed('The server continued a SCRAM login that has not begun.'));

  String _password(String kind) =>
      password ??
      (throw _failed(
        'The server requested $kind authentication, but no password was '
        'provided.',
      ));

  static Uint8List _terminated(String text) {
    if (text.contains('\x00')) {
      throw _failed('The password holds a NUL character.');
    }
    return Uint8List.fromList([...utf8.encode(text), 0]);
  }

  static String _text(Uint8List bytes) {
    try {
      return utf8.decode(bytes);
    } on FormatException {
      throw _failed('The server sent a broken authentication request.');
    }
  }
}

pg.PgException _failed(String message) =>
    pg.PgException(message, severity: pg.Severity.fatal);

/// The client's side of one SCRAM-SHA-256 exchange (RFC 5802, RFC 7677),
/// without channel binding.
final class _Scram {
  _Scram(String username, this._password, this._nonce)
    : _firstBare =
          'n=${username.replaceAll('=', '=3D').replaceAll(',', '=2C')},'
          'r=$_nonce';

  final String _password;
  final String _nonce;
  final String _firstBare;
  List<int>? _serverSignature;
  bool _challenged = false;

  /// Whether the server has shown the signature that only the password gives.
  bool verified = false;

  /// The client-first-message.
  String get first => 'n,,$_firstBare';

  /// The client-final-message for the server-first-message [challenge].
  FutureOr<String> answer(String challenge) {
    if (_challenged) {
      throw _failed('The server sent a second SCRAM challenge.');
    }
    _challenged = true;
    final fields = _fields(challenge);
    if (fields.containsKey('m')) {
      // RFC 5802, 5.1: who does not know it must not go on.
      throw _failed('The server asked for an unknown SCRAM extension.');
    }
    final nonce = fields['r'];
    if (nonce == null ||
        nonce.length <= _nonce.length ||
        !nonce.startsWith(_nonce)) {
      throw _failed('Server nonce does not start with client nonce');
    }
    final iterations = int.tryParse(fields['i'] ?? '');
    if (iterations == null || iterations < 1) {
      throw _failed('Invalid SCRAM iteration count from server.');
    }
    if (iterations > PgLogin.maxIterations) {
      throw _failed(
        'The server asked for $iterations SCRAM iterations, more than the '
        '${PgLogin.maxIterations} this client does.',
      );
    }
    final salted = _saltedOnce(_password, _bytes(fields['s']), iterations);
    return salted is Future<List<int>>
        ? salted.then((salted) => _proved(salted, challenge, nonce))
        : _proved(salted, challenge, nonce);
  }

  /// What [_salted] gave before, or gives once it is worked out, the newest
  /// last. RFC 5802 lets a client keep it, and a user has one salt on a server:
  /// a pool that opens its connections again after an outage would otherwise
  /// hold up its isolate for some 20 ms with each.
  static final Map<(String, String, int), FutureOr<List<int>>> _known = {};

  /// Not many: a server may name another salt each time.
  static const int _mostKnown = 16;

  static FutureOr<List<int>> _saltedOnce(
    String password,
    List<int> salt,
    int iterations,
  ) {
    final key = (password, base64.encode(salt), iterations);
    if (_known[key] case final known?) {
      return known;
    }
    void keep(FutureOr<List<int>> salted) {
      _known.remove(key);
      while (_known.length >= _mostKnown) {
        _known.remove(_known.keys.first);
      }
      _known[key] = salted;
    }

    if (iterations <= PgLogin._roundsHere) {
      final salted = _salted(password, salt, iterations);
      keep(salted);
      return salted;
    }
    final work = _saltedApart(password, salt, iterations);
    keep(work);
    // Who waits for it gets the error as well; the next login tries again.
    work.then(keep, onError: (Object _) => _known.remove(key)).ignore();
    return work;
  }

  String _proved(List<int> salted, String challenge, String nonce) {
    // `c=` is the GS2 header `n,,`.
    final withoutProof = 'c=biws,r=$nonce';
    final signed = utf8.encode('$_firstBare,$challenge,$withoutProof');
    final clientKey = _hmac(salted, ascii.encode('Client Key'));
    final signature = _hmac(sha256.convert(clientKey).bytes, signed);
    _serverSignature = _hmac(_hmac(salted, ascii.encode('Server Key')), signed);
    final proof = [
      for (var i = 0; i < clientKey.length; i++) clientKey[i] ^ signature[i],
    ];
    return '$withoutProof,p=${base64.encode(proof)}';
  }

  /// Checks the server-final-message [last].
  void verify(String last) {
    final expected = _serverSignature;
    if (expected == null || verified) {
      throw _failed('The server ended a SCRAM login out of turn.');
    }
    final fields = _fields(last);
    if (fields['e'] case final error?) {
      throw _failed('SCRAM authentication failed: $error');
    }
    final given = _bytes(fields['v']);
    // Every byte compared, whatever the first ones say.
    var difference = given.length ^ expected.length;
    for (var i = 0; i < given.length && i < expected.length; i++) {
      difference |= given[i] ^ expected[i];
    }
    if (difference != 0) {
      throw _failed('Server signature verification failed');
    }
    verified = true;
  }

  // A function of its own, so that the isolate gets these three and no more.
  static Future<List<int>> _saltedApart(
    String password,
    List<int> salt,
    int iterations,
  ) => Isolate.run(() => _salted(password, salt, iterations));

  /// PBKDF2 with HMAC-SHA-256, one block long.
  static List<int> _salted(String password, List<int> salt, int iterations) {
    // One Hmac for all rounds: they have the same key.
    final hmac = Hmac(sha256, utf8.encode(password));
    var round = hmac.convert([...salt, 0, 0, 0, 1]).bytes;
    final out = Uint8List.fromList(round);
    for (var i = 1; i < iterations; i++) {
      round = hmac.convert(round).bytes;
      for (var j = 0; j < out.length; j++) {
        out[j] ^= round[j];
      }
    }
    return out;
  }

  static List<int> _hmac(List<int> key, List<int> message) =>
      Hmac(sha256, key).convert(message).bytes;

  static List<int> _bytes(String? text) {
    try {
      return base64.decode(text ?? '');
    } on FormatException {
      throw _failed('The server sent a broken SCRAM message.');
    }
  }

  static Map<String, String> _fields(String message) => {
    for (final part in message.split(','))
      if (part.length >= 2 && part[1] == '=') part[0]: part.substring(2),
  };
}
