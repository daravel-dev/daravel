// #207: serveWith ends a killed worker's sessions from a manager of the
// main isolate, which it closes when serving ends. An ending still opening
// its connection then (a slow server) must not end a session after that
// close, nor leave the connection it opens late.
import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/orphaned_session_ender.dart';
import 'package:test/test.dart';

/// A connection whose [connect] waits for [opened], and whose
/// [terminateSession] waits for [ending], as the real drivers do: asking
/// `proceed` once a connection is acquired.
final class _SlowDriver implements SessionTerminatingDriver {
  _SlowDriver(this.name);

  static final List<_SlowDriver> made = [];
  static Completer<void> opened = Completer<void>();
  static Completer<void> ending = Completer<void>()..complete();

  @override
  final String name;
  final List<String> terminated = [];
  bool _open = false;
  bool closed = false;

  @override
  bool get isConnected => _open;

  @override
  SqlDialect get dialect => SqlDialect.postgres;

  @override
  Future<void> connect() async {
    await opened.future;
    _open = true;
  }

  @override
  Future<void> close() async {
    _open = false;
    closed = true;
  }

  @override
  List<String> sessionIds() => const [];

  @override
  Future<bool> terminateSession(String id, {bool Function()? proceed}) async {
    if (proceed != null && !proceed()) {
      return false;
    }
    await ending.future;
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
  var opens = 0;
  DatabaseManager open() {
    opens++;
    return DatabaseManager(
      const DatabaseConfig(
        defaultConnection: 'slow',
        connections: {'slow': ConnectionConfig(driver: 'slow', database: 'x')},
      ),
      drivers: {
        'slow': (name, _) {
          final driver = _SlowDriver(name);
          _SlowDriver.made.add(driver);
          return driver;
        },
      },
    );
  }

  setUp(() {
    opens = 0;
    _SlowDriver.made.clear();
    _SlowDriver.opened = Completer<void>();
    _SlowDriver.ending = Completer<void>()..complete();
  });

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  test('a close while an ending still opens its connection: nothing is '
      'ended once it opens, and the connection is closed', () async {
    final ender = OrphanedSessionEnder(
      open,
      wait: const Duration(milliseconds: 50),
    );
    final ending = ender.terminate('slow', '7');
    await settle();
    await ender.close();

    _SlowDriver.opened.complete();
    expect(await ending, isFalse);
    final driver = _SlowDriver.made.single;
    expect(driver.terminated, isEmpty);
    await settle();
    await settle();
    expect(driver.closed, isTrue, reason: 'opened after the close');
  });

  test('close waits for an ending under way before it closes the '
      'connection', () async {
    _SlowDriver.opened.complete();
    _SlowDriver.ending = Completer<void>();
    final ender = OrphanedSessionEnder(open);
    final ending = ender.terminate('slow', '7');
    await settle();
    await settle();
    var closed = false;
    final closing = ender.close().then((_) => closed = true);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(closed, isFalse, reason: 'the ending is under way');
    final driver = _SlowDriver.made.single;
    expect(driver.closed, isFalse);

    _SlowDriver.ending.complete();
    expect(await ending, isTrue);
    await closing;
    expect(driver.terminated, ['7']);
    expect(driver.closed, isTrue);
  });

  test('the caller\'s proceed is asked too: an ending whose supervisor '
      'stopped ends nothing, though the ender is still open', () async {
    _SlowDriver.opened.complete();
    final ender = OrphanedSessionEnder(open);
    var stopped = false;
    final ending = ender.terminate('slow', '7', () => !stopped);
    stopped = true;
    expect(await ending, isFalse);
    expect(_SlowDriver.made.single.terminated, isEmpty);
    expect(await ender.terminate('slow', '8', () => true), isTrue);
    await ender.close();
  });

  test('after close, nothing is ended and no manager is opened', () async {
    _SlowDriver.opened.complete();
    final ender = OrphanedSessionEnder(open);
    await ender.close();
    expect(await ender.terminate('slow', '7'), isFalse);
    expect(opens, 0);
    expect(_SlowDriver.made, isEmpty);
  });
}
