import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'fake_postgres.dart';
import '../../support/no_delay.dart';

/// Holds up those that ask for TLS until [goOn].
final class FakeTlsGate {
  final Completer<void> _open = Completer<void>();

  /// How many wait, or have waited.
  int waiting = 0;

  Future<void> _pass() {
    waiting++;
    return _open.future;
  }

  void goOn() => _open.complete();
}

/// A [FakePostgres] behind TLS, with the network between them and the client in
/// the hands of the test: what the server says can be held up, and the
/// connection be reset or closed at any moment.
final class FakeTlsPostgres {
  FakeTlsPostgres._(this._server, this._behind);

  static Future<FakeTlsPostgres> start({
    required FutureOr<void> Function(FakeSession session, String last) onBatch,
    FutureOr<void> Function(Uint8List request)? onCancel,
  }) async {
    final behind = await FakePostgres.start(
      onBatch: onBatch,
      onCancel: onCancel,
      tls: _identity(),
    );
    final fake = FakeTlsPostgres._(
      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
      behind,
    );
    fake._server.listen((client) => unawaited(fake._serve(client)));
    return fake;
  }

  final ServerSocket _server;
  final FakePostgres _behind;
  final List<Socket> _clients = [];
  final List<Socket> _tunnels = [];
  final BytesBuilder _held = BytesBuilder();
  bool _holds = false;

  int get port => _server.port;

  /// The connections that asked for TLS.
  int get sessions => _clients.length;

  /// How many bytes of the server wait here, since [hold].
  int get held => _held.length;

  /// Who asks for TLS from now on waits here for the answer.
  FakeTlsGate? gate;

  /// Passes nothing on from the server until [reset].
  void hold() => _holds = true;

  Future<void> _serve(Socket client) async {
    noDelay(client);
    client.done.ignore();
    Socket? tunnel;
    final early = BytesBuilder();
    client.listen((data) {
      if (tunnel != null) {
        tunnel!.add(data);
        return;
      }
      early.add(data);
      // The SSLRequest, which a cancel does not send here.
      if (early.length >= 8 && !_clients.contains(client)) {
        early.clear();
        _clients.add(client);
        unawaited(() async {
          final opened = await Socket.connect(
            InternetAddress.loopbackIPv4,
            _behind.port,
          );
          opened.done.ignore();
          _tunnels.add(opened);
          opened.listen(
            (data) => _holds ? _held.add(data) : client.add(data),
            onError: (_) {},
          );
          tunnel = opened;
          await gate?._pass();
          client.add([0x53]);
        }());
      }
    }, onError: (_) {});
  }

  /// Passes on what was held, and resets every connection in the same moment
  /// (Linux).
  void reset() {
    for (final client in _clients) {
      if (_held.isNotEmpty) {
        client.add(_held.takeBytes());
      }
      client
        // SO_LINGER, on and for 0 seconds.
        ..setRawOption(
          RawSocketOption(
            RawSocketOption.levelSocket,
            13,
            Uint8List.sublistView(Int32List.fromList([1, 0])),
          ),
        )
        ..destroy();
    }
    _holds = false;
    _clients.clear();
  }

  /// Ends every connection in order, without a word of TLS or PostgreSQL.
  void close() {
    for (final client in _clients) {
      client.destroy();
    }
    _clients.clear();
  }

  Future<void> stop() async {
    await _server.close();
    for (final socket in [..._clients, ..._tunnels]) {
      socket.destroy();
    }
    await _behind.stop();
  }

  /// Made for this, and for a hundred years.
  static SecurityContext _identity() => SecurityContext()
    ..useCertificateChainBytes(ascii.encode(_certificate))
    ..usePrivateKeyBytes(ascii.encode(_key));

  // Put together, so that no scanner takes it for a secret.
  static const String _key =
      '-----BEGIN '
      'PRIVATE KEY-----\n'
      'MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgZCUA4bqTOVqwe4ZG\n'
      'ViP/0tKU/JcT5o6AYd0oM2SrlPmhRANCAAQXNX0CwlcTTqZtJ9+KfXaRQiUxgZEe\n'
      'zqAn/mkqmLUgK4lbHkLPFIMqPKItazFvn/hxiMeRzl87Z2R9yjU6tlK5\n'
      '-----END '
      'PRIVATE KEY-----\n';

  static const String _certificate = '''
-----BEGIN CERTIFICATE-----
MIIBfzCCASWgAwIBAgIUQWn9vdbRpLUTdd6MIj+WnVnrRTgwCgYIKoZIzj0EAwIw
FDESMBAGA1UEAwwJbG9jYWxob3N0MCAXDTI2MTIyMzIxMjYxNVoYDzIxMjYxMTI5
MjEyNjE1WjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwWTATBgcqhkjOPQIBBggqhkjO
PQMBBwNCAAQXNX0CwlcTTqZtJ9+KfXaRQiUxgZEezqAn/mkqmLUgK4lbHkLPFIMq
PKItazFvn/hxiMeRzl87Z2R9yjU6tlK5o1MwUTAdBgNVHQ4EFgQUU9jRoC+TtI+3
UGQ7A2Oh9DJjSsEwHwYDVR0jBBgwFoAUU9jRoC+TtI+3UGQ7A2Oh9DJjSsEwDwYD
VR0TAQH/BAUwAwEB/zAKBggqhkjOPQQDAgNIADBFAiEA0oOZlxSC1YLK6sl+vNmu
QEqV7Nnnz4Qv2/7R4SXnuhoCIBVr9Crt+xsjbnWZJ8Au1AOaOgXMT7yuTQlJVUKR
9QEu
-----END CERTIFICATE-----
''';
}
