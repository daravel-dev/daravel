import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/postgres/pg_client.dart';
import 'package:daravel/src/database/postgres/pg_connection.dart';
import 'package:daravel/src/database/postgres/pg_statement.dart';
import 'package:daravel/src/database/postgres/pg_unsent.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/fake_postgres.dart';

/// A statement that is larger than what the socket takes at once. Over TLS
/// that is 8 KB, and each part copied the whole rest: 6 GB for a value of
/// 10 MB.
void main() {
  const size = 1024 * 1024;

  Future<(PgWireConnection, _Narrow, FakePostgres)> open(
    FutureOr<void> Function(FakeSession session, String last) answer, {
    void Function()? onCancel,
  }) async {
    final server = await FakePostgres.start(
      onBatch: (session, last) =>
          last == '' ? session.send(Reply.trusted) : answer(session, last),
      onCancel: (_) => onCancel?.call(),
    );
    addTearDown(server.stop);
    _Narrow? socket;
    ClientSockets.use((host, port, {timeout}) async {
      final raw = await RawSocket.connect(host, port, timeout: timeout);
      return socket == null ? socket = _Narrow(raw) : raw;
    });
    addTearDown(() => ClientSockets.use(null));
    final connection = PgWireConnection(
      PgSettings(
        endpoint: pg.Endpoint(
          host: '127.0.0.1',
          port: server.port,
          database: 'd',
          username: 'u',
        ),
        sslMode: pg.SslMode.disable,
        securityContext: null,
        connectTimeout: const Duration(seconds: 1),
        queryTimeout: const Duration(seconds: 20),
        applicationName: 'test',
        maxConnections: 1,
        onOpen: (_) async {},
      ),
      PgStatements(),
    );
    await connection.connect();
    addTearDown(() => connection.close(force: true));
    return (connection, socket!..forget(), server);
  }

  test('is copied once, and sent in as many parts as it takes', () async {
    final value = String.fromCharCodes([
      for (var i = 0; i < size; i++) 97 + i % 23,
    ]);
    late Uint8List bound;
    final (connection, socket, _) = await open((session, _) {
      bound = session.messages.lastWhere((message) => message.$1 == 'B').$2;
      session.send(
        Reply.result(
          const {'n': 20},
          [
            [Reply.int64(size)],
          ],
        ),
      );
    });
    expect(await connection.value(r'select length($1)', [value]), size);

    expect(String.fromCharCodes(bound).contains(value), isTrue);
    // The buffer it was written into, and the rest of it: not one more for
    // each part.
    expect(socket.buffers.length, 2);
    expect(socket.writes, lessThan(2 * size / _Narrow.room + 10));

    // The connection goes on, and a small statement is one write.
    socket.forget();
    await connection.value('select 1', const []);
    expect(socket.writes, 1);
  });

  test('ends with the connection, and nothing more is written', () async {
    final (connection, socket, _) = await open((_, _) {});
    socket.onTaken = (taken) {
      if (taken > size ~/ 4 && socket.open) {
        socket.open = false;
        Timer.run(() => connection.close(force: true));
      }
    };
    await expectLater(
      connection.value(r'select $1', ['x' * size]),
      throwsA(isA<pg.PgException>()),
    );
    await connection.closed;
    final writes = socket.writes;
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(socket.writes, writes);
    expect(socket.taken, lessThan(size));
  });

  test('has its time limit while the socket takes nothing', () async {
    var cancels = 0;
    final (connection, socket, _) = await open(
      (_, _) {},
      onCancel: () => cancels++,
    );
    socket.onTaken = (taken) => socket.open = taken < size ~/ 4;
    await expectLater(
      connection.value(r'select $1', [
        'x' * size,
      ], timeout: const Duration(milliseconds: 100)),
      throwsA(isA<TimeoutException>()),
    );
    expect(cancels, 1);
    await connection.closed;
    expect(socket.taken, lessThan(size));
  });

  test('fails when the server goes in the middle', () async {
    final (connection, socket, server) = await open((_, _) {});
    socket.onTaken = (taken) {
      if (taken > size ~/ 4) {
        socket.onTaken = null;
        unawaited(server.stop());
      }
    };
    await expectLater(
      connection.value(r'select $1', ['x' * size]),
      throwsA(isA<pg.PgException>()),
    );
    await connection.closed;
  });

  test('What is written while something waits comes behind it, and what waits '
      'is not copied again', () {
    final socket = _Taking();
    final unsent = PgUnsent();
    final shared = Uint8List.fromList([for (var i = 0; i < 100; i++) i]);
    unsent.add(shared, 10);
    socket.room = 25;
    expect(unsent.sendTo(socket), isFalse);
    shared.fillRange(0, 100, 200); // The writer goes on with its buffer.
    unsent
      ..add(shared)
      ..add(Uint8List(0))
      ..add(Uint8List.fromList(const [1, 2, 3]));
    for (final room in [0, 1, 64, 99]) {
      socket.room = room;
      expect(unsent.sendTo(socket), isFalse);
    }
    socket.room = 1000;
    expect(unsent.sendTo(socket), isTrue);
    expect(socket.got, [
      for (var i = 10; i < 100; i++) i,
      ...List.filled(100, 200),
      ...const [1, 2, 3],
    ]);
    expect(socket.buffers, hasLength(3));
    expect(unsent.sendTo(socket), isTrue);
  });
}

/// A socket that takes [room] bytes, and more after the next write event, as
/// one with TLS does.
final class _Narrow extends Stream<RawSocketEvent> implements RawSocket {
  _Narrow(this._raw);

  static const int room = 8191;

  final RawSocket _raw;
  int _left = room;

  /// Whether it takes anything at all.
  bool open = true;

  /// Told after each write how much was taken.
  void Function(int taken)? onTaken;

  /// What it was given to write from.
  final Set<List<int>> buffers = Set.identity();
  int writes = 0;
  int taken = 0;

  void forget() {
    buffers.clear();
    writes = taken = 0;
    _left = room;
  }

  @override
  int write(List<int> buffer, [int offset = 0, int? count]) {
    writes++;
    buffers.add(buffer);
    final most = min(count ?? buffer.length - offset, open ? _left : 0);
    final sent = _raw.write(buffer, offset, most);
    _left -= sent;
    taken += sent;
    onTaken?.call(taken);
    return sent;
  }

  @override
  StreamSubscription<RawSocketEvent> listen(
    void Function(RawSocketEvent event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _raw.listen(
    (event) {
      if (event == RawSocketEvent.write) {
        _left = room;
      }
      onData?.call(event);
    },
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  bool get writeEventsEnabled => _raw.writeEventsEnabled;
  @override
  set writeEventsEnabled(bool value) => _raw.writeEventsEnabled = value && open;

  @override
  Uint8List? read([int? length]) => _raw.read(length);
  @override
  Future<RawSocket> close() => _raw.close();
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _raw.setOption(option, enabled);
  @override
  void setRawOption(RawSocketOption option) => _raw.setRawOption(option);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A socket that takes [room] bytes in all, 7 at a time.
final class _Taking extends Stream<RawSocketEvent> implements RawSocket {
  int room = 0;
  final List<int> got = [];
  final Set<List<int>> buffers = Set.identity();

  @override
  int write(List<int> buffer, [int offset = 0, int? count]) {
    buffers.add(buffer);
    final taken = min(min(count ?? buffer.length - offset, room), 7);
    got.addAll(buffer.sublist(offset, offset + taken));
    room -= taken;
    return taken;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
