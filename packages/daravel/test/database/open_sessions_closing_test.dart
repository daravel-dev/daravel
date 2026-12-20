// #207: the sessions a worker reports to its supervisor include those of a
// connection closeAll is still closing (a pool waits for a connection in a
// transaction): killed then, the worker's sessions must still be known.
import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A connection with server session [id] from [connect] to the end of
/// [close], which waits for [release].
final class _Driver implements SessionTerminatingDriver {
  _Driver(this.name, this.id, [this.dialect = SqlDialect.postgres]);

  @override
  final String name;
  final String id;
  final Completer<void> release = Completer<void>();
  final List<String> terminated = [];
  bool _open = false;

  /// Holds its session past its close, as a PostgreSQL LISTEN connection
  /// does until its subscription is cancelled.
  bool listening = false;

  /// Its close throws before it returns a future.
  bool throwsAtOnce = false;

  @override
  bool get isConnected => _open;

  @override
  final SqlDialect dialect;

  @override
  Future<void> connect() async => _open = true;

  @override
  Future<void> close() {
    if (throwsAtOnce) {
      throw StateError('close failed at once');
    }
    return _close();
  }

  Future<void> _close() async {
    await release.future;
    _open = false;
  }

  @override
  List<String> sessionIds() => [if (_open || listening) id];

  @override
  // Ignores proceed, as a driver of before it may: the manager asks it.
  Future<bool> terminateSession(String id, {bool Function()? proceed}) async {
    terminated.add(id);
    return true;
  }

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const [],
  ]) async => const [];

  @override
  Future<int> execute(String sql, [List<Object?> bindings = const []]) async =>
      0;

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const [],
    String? sequence,
  ]) async => null;

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      body(this);
}

void main() {
  final drivers = <String, _Driver>{};
  late DatabaseManager db;
  setUp(() {
    drivers.clear();
    db = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'a',
        connections: {
          'a': ConnectionConfig(driver: 'fake', database: 'app'),
          'b': ConnectionConfig(driver: 'fake', database: 'app'),
          'lite': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
          'slowlite': ConnectionConfig(driver: 'slowlite', database: 'a.db'),
        },
      ),
      drivers: {
        'fake': (name, _) => drivers[name] = _Driver(name, 'id-$name'),
        'slowlite': (name, _) =>
            drivers[name] = _Driver(name, 'id-$name', SqlDialect.sqlite),
      },
    );
  });

  test('a connection closeAll is closing keeps its sessions listed until '
      'it has closed', () async {
    await db.connection('a');
    await db.connection('b');
    expect(db.openSessions(), {
      'a': ['id-a'],
      'b': ['id-b'],
    });
    final closing = db.closeAll(timeout: const Duration(seconds: 5));
    await Future<void>.delayed(Duration.zero);
    expect(db.openSessions(), {
      'a': ['id-a'],
      'b': ['id-b'],
    }, reason: 'still closing');
    drivers['a']!.release.complete();
    await Future<void>.delayed(Duration.zero);
    expect(db.openSessions(), {
      'b': ['id-b'],
    });
    drivers['b']!.release.complete();
    await closing;
    expect(db.openSessions(), isEmpty);
  });

  test('a connection left behind by a closeAll that timed out stays '
      'listed while its session is open', () async {
    await db.connection('a');
    await db.closeAll(timeout: const Duration(milliseconds: 20));
    expect(db.openSessions(), {
      'a': ['id-a'],
    });
  });

  test('a reopened connection and the one still closing are listed '
      'together', () async {
    await db.connection('a');
    unawaited(db.closeAll(timeout: const Duration(seconds: 5)));
    await Future<void>.delayed(Duration.zero);
    final first = drivers['a']!;
    await db.connection('a');
    expect(db.openSessions(), {
      'a': ['id-a', 'id-a'],
    });
    first.release.complete();
  });

  test('terminateSession ends it from this manager\'s connection of that '
      'name', () async {
    expect(await db.terminateSession('b', '42'), isTrue);
    expect(drivers['b']!.terminated, ['42']);
  });

  test('openSqliteFiles lists the open SQLite connections on a file, '
      'not those in memory nor those not opened', () async {
    final file =
        '${Directory.systemTemp.path}${Platform.pathSeparator}'
        'daravel_open_sqlite_$pid.sqlite';
    final files = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'file',
        connections: {
          'file': ConnectionConfig(driver: 'sqlite', database: file),
          'other': ConnectionConfig(driver: 'sqlite', database: file),
          'memory': ConnectionConfig(driver: 'sqlite', database: ':memory:'),
        },
      ),
    );
    addTearDown(() async {
      await files.closeAll();
      for (final suffix in ['', '-wal', '-shm']) {
        final leftover = File('$file$suffix');
        if (leftover.existsSync()) {
          leftover.deleteSync();
        }
      }
    });
    expect(files.openSqliteFiles(), isEmpty);
    await files.connection('file');
    await files.connection('memory');
    expect(files.openSqliteFiles(), ['file']);
    await files.closeAll();
    expect(files.openSqliteFiles(), isEmpty);
  });

  test('a SQLite file connection closeAll is still closing stays in '
      'openSqliteFiles', () async {
    await db.connection('slowlite');
    await db.connection('a');
    drivers['a']!.release.complete();
    expect(db.openSqliteFiles(), ['slowlite'], reason: 'a is not SQLite');
    final closing = db.closeAll(timeout: const Duration(seconds: 5));
    await Future<void>.delayed(Duration.zero);
    expect(db.openSqliteFiles(), ['slowlite']);
    drivers['slowlite']!.release.complete();
    await closing;
    expect(db.openSqliteFiles(), isEmpty);
  });

  test('a connection left behind by a closeAll that timed out is no longer '
      'listed once its close completes', () async {
    await db.connection('slowlite');
    await db.closeAll(timeout: const Duration(milliseconds: 20));
    expect(db.openSqliteFiles(), ['slowlite'], reason: 'still closing');
    drivers['slowlite']!.release.complete();
    await Future<void>.delayed(Duration.zero);
    expect(db.openSqliteFiles(), isEmpty);
  });

  test('a connection whose close completed but whose session lives on (a '
      'LISTEN connection) stays listed until it holds none', () async {
    await db.connection('a');
    final a = drivers['a']!
      ..listening = true
      ..release.complete();
    await db.closeAll();
    expect(db.openSessions(), {
      'a': ['id-a'],
    }, reason: 'its subscription is not cancelled');
    a.listening = false;
    expect(db.openSessions(), isEmpty);
    a.listening = true;
    expect(db.openSessions(), isEmpty, reason: 'dropped once it held none');
  });

  test('a close that throws at once is a failure like another: the next '
      'connections are still closed, then it is thrown', () async {
    await db.connection('a');
    await db.connection('b');
    drivers['a']!.throwsAtOnce = true;
    drivers['b']!.release.complete();
    await expectLater(
      db.closeAll(),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          'close failed at once',
        ),
      ),
    );
    expect(drivers['b']!.isConnected, isFalse);
  });

  test('terminateSession ends nothing when proceed says no', () async {
    expect(await db.terminateSession('b', '42', proceed: () => false), isFalse);
    expect(drivers['b']!.terminated, isEmpty);
  });

  test(
    'terminateSession is false for a driver that cannot end sessions',
    () async {
      addTearDown(db.closeAll);
      expect(await db.terminateSession('lite', '42'), isFalse);
    },
  );
}
