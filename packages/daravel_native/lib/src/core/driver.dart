import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'core.dart';
import 'result.dart';

/// Statements outside a transaction through the native core, transactions
/// through the Dart driver. For measuring: a driver on its own is
/// step 5 of the plan.
final class CoreDriver implements DatabaseDriver {
  CoreDriver(this.base, this.dialect, this.core, ConnectionConfig config) {
    final address = InternetAddress(config.host ?? '127.0.0.1').rawAddress;
    final env = Platform.environment;
    final nonce = base64Url.encode(
      List.generate(18, (_) => Random.secure().nextInt(256)),
    );
    final text = [
      config.username ?? '',
      config.password ?? '',
      config.database,
      env['DN_SHARE'] == '0' ? '${identityHashCode(core)}-$nonce' : '',
      nonce,
    ].map(utf8.encode).toList();
    final out = BytesBuilder()
      ..addByte(
        dialect == SqlDialect.postgres
            ? (env['DN_PG_NAMED'] == '1' ? 2 : 1)
            : 0,
      )
      ..addByte(address.length)
      ..add(address);
    void number(int v, int bytes) {
      for (var i = 0; i < bytes; i++) {
        out.addByte(v >> (8 * i) & 255);
      }
    }

    number(config.port ?? (dialect == SqlDialect.postgres ? 5432 : 3306), 2);
    number(int.parse(env['DN_POOL'] ?? '10'), 4);
    number(int.parse(env['DN_DEPTH'] ?? '1'), 4);
    for (final t in text) {
      number(t.length, 4);
      out.add(t);
    }
    core.usePool(out.takeBytes());
  }

  /// [make]'s driver with its reads on the native core, or [make]'s own
  /// where there is no core.
  static DatabaseDriverFactory over(DatabaseDriverFactory make) =>
      (name, config) {
        final base = make(name, config);
        final mode = Platform.environment['DN_DB'] ?? 'shared';
        final core = switch (mode) {
          'off' => null,
          // A poll of its own beside the one of HTTP.
          'own' => NativeCore.open(),
          _ => NativeCore.instance,
        };
        return core == null
            ? base
            : CoreDriver(base, base.dialect, core, config);
      };

  final DatabaseDriver base;
  final NativeCore core;

  @override
  final SqlDialect dialect;

  @override
  String get name => base.name;

  @override
  bool get isConnected => base.isConnected;

  @override
  Future<void> connect() => base.connect();

  @override
  Future<void> close() => base.close();

  /// The result as it came.
  Future<CoreResult> rows(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    // The bookkeeping of a pooled driver (HTTP_MAX_CONCURRENCY=auto).
    final ended = ConnectionWaits.current?.begin(this, 10);
    ended?.call(connected: true);
    return core.query(sql, bindings);
  }

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async => (await rows(sql, bindings)).maps();

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async => (await rows(sql, bindings)).affected;

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) async {
    final result = await rows(sql, bindings);
    if (dialect == SqlDialect.postgres) {
      // `returning "id"`.
      return result.length == 0 ? null : result.integer(0, 0);
    }
    return result.insertId == 0 ? null : result.insertId;
  }

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      base.transaction(body);
}
