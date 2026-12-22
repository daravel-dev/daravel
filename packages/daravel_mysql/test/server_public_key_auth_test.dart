import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:daravel_mysql/src/wire/src/mysql_client/caching_sha2_auth.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// #853 without a server: what the client sends, through a scripted server
/// (the MySQL 9.7 exchange of test/wire/fixtures, as protocol_faults_test
/// replays it), when `caching_sha2_password` wants the full password over a
/// connection without TLS; and that a key the boot check accepts is one the
/// client can encrypt with.
void main() {
  final sha2 = _fixture('mysql97');
  final greeting = sha2[0];
  // 0x01 0x04: "perform full authentication".
  final fullAuthentication = sha2[1];
  // The server's key, after 0x01: a real 2048-bit key.
  final serverKey = utf8.decode(_payload(sha2[2]).sublist(1)).trim();

  test('the fixture has the full authentication request and the key', () {
    expect(_payload(fullAuthentication), [0x01, 0x04]);
    expect(serverKey, startsWith('-----BEGIN PUBLIC KEY-----'));
  });

  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('mysql_key_'));
  tearDown(() => deleteTempDirectory(dir));

  String file(String name, String content) {
    final path = '${dir.path}${Platform.pathSeparator}$name';
    File(path).writeAsStringSync(content);
    return path;
  }

  const password = 'pinned-853';

  /// Logs in to [server] with the driver made from [options], and gives
  /// what the login threw.
  Future<Object?> login(_Server server, Map<String, Object?> options) async {
    final driver = MySqlDriver.fromConfig(
      'mysql',
      ConnectionConfig(
        driver: 'mysql',
        database: 'banco_teste',
        host: '127.0.0.1',
        port: server.port,
        username: 'dart',
        password: password,
        options: {
          'pool': 1,
          'connect_timeout': '5',
          'sslmode': 'disable',
          ...options,
        },
      ),
    );
    try {
      await driver.connect();
      await driver.select('SELECT 1');
      return null;
    } catch (error) {
      return error;
    } finally {
      await driver.close();
    }
  }

  group('after "perform full authentication" without TLS', () {
    test('a pinned key sends the password encrypted with it, never asking '
        'the server for its key', () async {
      for (final retrieval in [null, 'true']) {
        final server = await _Server.start(greeting, [fullAuthentication]);
        final error = await login(server, {
          'server_public_key': file('server.pem', serverKey),
          'public_key_retrieval': ?retrieval,
        });
        final sent = await server.close();
        expect(error, isNotNull, reason: 'the script ends with an ERR');
        expect(sent, hasLength(2), reason: 'retrieval: $retrieval');
        final answer = sent[1];
        expect(answer, isNot([0x02]), reason: 'no request for the key');
        expect(answer, hasLength(256), reason: "the key's modulus length");
        expect(_contains(answer, utf8.encode(password)), isFalse);
      }
    });

    test('without a key the client asks the server for one by default, and '
        'with retrieval off fails before sending anything', () async {
      var server = await _Server.start(greeting, [fullAuthentication]);
      await login(server, {});
      var sent = await server.close();
      expect(sent, hasLength(2));
      expect(sent[1], [0x02], reason: 'the request for the key, as before');

      server = await _Server.start(greeting, [fullAuthentication]);
      final error = await login(server, {'public_key_retrieval': 'false'});
      sent = await server.close();
      expect('$error', contains('caching_sha2_password requires TLS'));
      expect(sent, hasLength(1), reason: 'only the handshake response');
    });
  });

  test('a switch to a plugin that sends the password in clear or to the '
      'server\'s key is refused, whatever the pinned key', () async {
    for (final plugin in ['mysql_clear_password', 'sha256_password']) {
      for (final options in [
        <String, Object?>{},
        {'server_public_key': file('server.pem', serverKey)},
      ]) {
        final server = await _Server.start(greeting, [
          _frame(2, [
            0xfe,
            ...ascii.encode(plugin),
            0,
            ...List.filled(20, 0x41),
            0,
          ]),
        ]);
        final error = await login(server, options);
        final sent = await server.close();
        expect(
          '$error',
          contains('Unsupported auth plugin name: $plugin'),
          reason: '$plugin $options',
        );
        expect(sent, hasLength(1), reason: '$plugin: nothing after the switch');
        expect(_contains(sent.single, utf8.encode(password)), isFalse);
      }
    }
  });

  test('a key the boot check accepts is one the client encrypts with', () {
    final der = base64.decode(
      serverKey.split('\n').where((l) => !l.startsWith('-----')).join(),
    );
    String pem(List<int> bytes, {String label = 'PUBLIC KEY'}) =>
        '-----BEGIN $label-----\n${base64.encode(bytes)}\n'
        '-----END $label-----\n';
    final variants = <String>[
      pem(der),
      'text before\n${pem(der)}',
      '${pem(der)}${pem(der.sublist(0, der.length - 1))}',
      pem(der).replaceAll('\n', '\r\n'),
      // Every byte changed, and the key cut at every length.
      for (var i = 0; i < der.length; i++)
        for (final flip in [0x01, 0x80, 0xff])
          pem([...der.sublist(0, i), der[i] ^ flip, ...der.sublist(i + 1)]),
      for (var n = 0; n < der.length; n++) pem(der.sublist(0, n)),
      pem([...der, 0]),
    ];
    var accepted = 0;
    final mismatches = <String>[];
    for (final (i, variant) in variants.indexed) {
      final String? block;
      try {
        block = DatabaseConfig.serverPublicKeyOption(
          file('key.pem', variant),
          connection: 'mysql',
        );
      } on ConfigException {
        continue;
      }
      accepted++;
      try {
        buildCachingSha2EncryptedPassword(
          'p' * 64,
          Uint8List.fromList(List.filled(20, 7)),
          block!,
        );
      } on Object catch (error) {
        mismatches.add('variant $i: $error');
      }
    }
    expect(mismatches, isEmpty, reason: mismatches.join('\n'));
    // Changed bytes inside the modulus still make a key.
    expect(accepted, greaterThan(100));
    expect(accepted, lessThan(variants.length));
  });
}

List<Uint8List> _fixture(String server) {
  final fixture = jsonDecode(
    File('test/wire/fixtures/server_packets_$server.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final handshake = (fixture['exchanges'] as List).first as Map;
  return [
    for (final hex in handshake['packets'] as List)
      Uint8List.fromList([
        for (var i = 0; i < (hex as String).length; i += 2)
          int.parse(hex.substring(i, i + 2), radix: 16),
      ]),
  ];
}

Uint8List _payload(Uint8List packet) => Uint8List.sublistView(packet, 4);

Uint8List _frame(int sequence, List<int> payload) => Uint8List.fromList([
  payload.length & 0xff,
  payload.length >> 8 & 0xff,
  payload.length >> 16 & 0xff,
  sequence,
  ...payload,
]);

bool _contains(List<int> haystack, List<int> needle) {
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    var all = true;
    for (var j = 0; j < needle.length && all; j++) {
      all = haystack[i + j] == needle[j];
    }
    if (all) {
      return true;
    }
  }
  return false;
}

/// Sends [greeting] on accept and [replies] one per client packet, then
/// ERR 1045 to the next; records the payload of every client packet.
final class _Server {
  _Server._(this._socket, this._greeting, this._replies);

  final ServerSocket _socket;
  final Uint8List _greeting;
  final List<Uint8List> _replies;
  final List<Uint8List> _sent = [];
  final List<Socket> _clients = [];
  final Completer<void> _gone = Completer<void>();

  int get port => _socket.port;

  static Future<_Server> start(
    Uint8List greeting,
    List<Uint8List> replies,
  ) async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final server = _Server._(socket, greeting, replies);
    socket.listen(server._serve);
    return server;
  }

  void _serve(Socket client) {
    if (_clients.isNotEmpty) {
      // One login per test: a retry would be a second exchange.
      client.destroy();
      return;
    }
    _clients.add(client);
    client.add(_greeting);
    final buffer = BytesBuilder();
    client.listen(
      (data) {
        buffer.add(data);
        var bytes = buffer.takeBytes();
        while (bytes.length >= 4) {
          final length = bytes[0] | bytes[1] << 8 | bytes[2] << 16;
          if (bytes.length < 4 + length) {
            break;
          }
          final sequence = bytes[3];
          _sent.add(Uint8List.fromList(bytes.sublist(4, 4 + length)));
          bytes = Uint8List.sublistView(bytes, 4 + length);
          final turn = _sent.length - 1;
          client.add(
            turn < _replies.length
                ? _replies[turn]
                : _frame(sequence + 1, [
                    0xff,
                    0x15,
                    0x04, // 1045
                    ...ascii.encode('#28000Access denied'),
                  ]),
          );
        }
        buffer.add(bytes);
      },
      onDone: () {
        client.destroy();
        if (!_gone.isCompleted) {
          _gone.complete();
        }
      },
      onError: (Object _) {
        if (!_gone.isCompleted) {
          _gone.complete();
        }
      },
    );
  }

  /// What the client sent, once it has gone (or after a second).
  Future<List<Uint8List>> close() async {
    if (_clients.isNotEmpty) {
      await _gone.future.timeout(const Duration(seconds: 1), onTimeout: () {});
    }
    for (final client in _clients) {
      client.destroy();
    }
    await _socket.close();
    return _sent;
  }
}
