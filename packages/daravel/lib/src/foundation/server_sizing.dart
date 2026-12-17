import 'dart:math' as math;

import 'exceptions.dart';

/// The memory `APP_ISOLATES=auto` counts for each HTTP isolate when the
/// process has a memory limit: 256 MiB. Not what an isolate uses, which
/// depends on the application (from under 100 MiB to several GiB for one
/// process in the measurements of Blueprint #177), but a bound that keeps a
/// small container from running more isolates than it can hold.
const int autoIsolateMemory = 256 * 1024 * 1024;

/// The most HTTP isolates `APP_ISOLATES=auto` chooses, whatever the
/// processors.
const int autoIsolateCeiling = 8;

/// What held the number `APP_ISOLATES=auto` chose ([ServerSizing.heldBy]).
enum SizingLimit {
  /// The usable processors, shared by the processes.
  processors,

  /// The memory limit of the process ([autoIsolateMemory] for each).
  memory,

  /// The isolates the VM runs at a time, or [autoIsolateCeiling].
  vm,

  /// The `MAX` of `auto:MAX`.
  maximum,

  /// SQLite: one isolate.
  sqlite,
}

/// The numbers `APP_ISOLATES=auto` and `DB_POOL_SIZE=auto` stand for, as
/// [planServerSizing] chose them.
final class ServerSizing {
  /// A plan; [planServerSizing] makes them.
  const ServerSizing({
    this.isolates,
    this.pool,
    this.server = false,
    this.value = '',
    this.processes = 1,
    this.processors = 1,
    this.memory,
    this.heldBy,
    this.sqlite = false,
    this.owners = 1,
  });

  /// The HTTP isolates of each process `APP_ISOLATES=auto` chose; null
  /// when `APP_ISOLATES` is a number or unset.
  final int? isolates;

  /// The connections of each pool that `DB_POOL_SIZE` stands for: sized
  /// for a server when it is `auto`, or unset with `APP_ISOLATES=auto`; 10
  /// for a command when it is `auto`; null when it is left as it is.
  final int? pool;

  /// Whether this is the plan of a server.
  final bool server;

  /// `APP_ISOLATES` as it was given.
  final String value;

  /// The processes (`APP_PROCESSES`).
  final int processes;

  /// The usable processors.
  final int processors;

  /// The memory limit of the process in bytes; null without one.
  final int? memory;

  /// What held [isolates] to its number; null when [isolates] is.
  final SizingLimit? heldBy;

  /// Whether the default connection is SQLite.
  final bool sqlite;

  /// The isolates that each hold a pool: the HTTP isolates and the
  /// embedded ones, in every process.
  final int owners;

  /// The connections all pools can open together; null when [pool] is.
  int? get connections => pool == null ? null : pool! * owners;

  /// The values that stand for `auto`, to put in the environment of the
  /// application, of its HTTP isolates, embedded isolates and processes.
  Map<String, String> get environment => {
    if (isolates != null) 'APP_ISOLATES': '$isolates',
    if (pool != null) 'DB_POOL_SIZE': '$pool',
  };

  /// The line a server logs when it starts; null when nothing was sized.
  String? describe() {
    if (!server) {
      return null;
    }
    final total = connections;
    final past = total != null && total > 40
        ? "; check the database's max_connections"
        : '';
    final isolates = this.isolates;
    if (isolates == null) {
      if (pool == null) {
        return null;
      }
      final serving = owners ~/ processes;
      return 'DB_POOL_SIZE=auto: $pool each for $serving HTTP '
          '${serving == 1 ? 'isolate' : 'isolates'}, $total connections at '
          'most$past.';
    }
    final noun = isolates == 1 ? 'isolate' : 'isolates';
    final each = processes > 1 ? ' in each of $processes processes' : '';
    final usable =
        '$processors usable ${processors == 1 ? 'processor' : 'processors'}';
    final why = switch (heldBy) {
      SizingLimit.sqlite => 'SQLite: one isolate writes',
      null || SizingLimit.processors => usable,
      SizingLimit.memory =>
        '$usable; held to $isolates by the ${_size(memory!)} memory limit',
      SizingLimit.vm =>
        '$usable; held to $isolates by the isolates the VM runs at a time',
      SizingLimit.maximum =>
        '$usable; held to $isolates by ${value.trim().toLowerCase()}',
    };
    final pools = pool == null || sqlite
        ? ''
        : ' Database pool: $pool each, $total connections at most$past.';
    return 'APP_ISOLATES=${value.trim().toLowerCase()}: $isolates HTTP '
        '$noun$each ($why).$pools';
  }

  static String _size(int bytes) {
    const gib = 1024 * 1024 * 1024;
    if (bytes >= gib) {
      final whole = bytes % gib == 0;
      return '${whole ? bytes ~/ gib : (bytes / gib).toStringAsFixed(1)} GiB';
    }
    return '${bytes ~/ (1024 * 1024)} MiB';
  }
}

/// What `APP_ISOLATES` ([isolates]) and `DB_POOL_SIZE` ([pool]) stand for
/// when they are `auto`, as values of the environment.
///
/// `APP_ISOLATES=auto` (or `auto:MAX`) is one HTTP isolate for each
/// processor of each of the [processes], held to the [memory] limit
/// ([autoIsolateMemory] each), to the isolates the VM runs at a time
/// ([budget], less the main isolate and the [embedded] ones, shared with
/// [hashing] isolates each), to [autoIsolateCeiling] and to `MAX`, and to 1
/// with [sqlite]; at least 1.
///
/// A [server] sizes `DB_POOL_SIZE` when it is `auto`, or unset with
/// `APP_ISOLATES=auto`: 40 connections shared by the isolates that hold a
/// pool (the HTTP and [embedded] isolates of every process), 5 to 10 each.
/// A command reads `DB_POOL_SIZE=auto` as 10. A number is left as it is.
///
/// A value of `APP_ISOLATES` that begins with `auto` and is not `auto` or
/// `auto:` and a whole number of 1 or more is an [EnvException].
ServerSizing planServerSizing({
  required String? isolates,
  required String? pool,
  required bool server,
  int processes = 1,
  int embedded = 0,
  int hashing = 1,
  required int processors,
  int? memory,
  required int budget,
  bool sqlite = false,
}) {
  final auto = _auto(isolates);
  final perProcess = math.max(1, processes);
  final poolValue = pool?.trim().toLowerCase() ?? '';
  final poolAuto = poolValue == 'auto';
  int? chosen;
  SizingLimit? heldBy;
  if (auto != null) {
    final share = math.max(1, processors ~/ perProcess);
    // On a tie the first named holds it: SQLite whatever the others are.
    final limits = <SizingLimit, int>{
      if (sqlite) SizingLimit.sqlite: 1,
      SizingLimit.processors: share,
      if (memory != null)
        SizingLimit.memory: memory ~/ (perProcess * autoIsolateMemory),
      SizingLimit.vm: math.min(
        autoIsolateCeiling,
        (budget - 1 - embedded) ~/ (1 + math.max(1, hashing)),
      ),
      if (auto.max != null) SizingLimit.maximum: auto.max!,
    };
    final fewest = limits.entries.reduce(
      (fewest, limit) => limit.value < fewest.value ? limit : fewest,
    );
    chosen = math.max(1, fewest.value);
    heldBy = fewest.key;
  }
  final serving = chosen ?? int.tryParse(isolates?.trim() ?? '') ?? 1;
  final owners =
      perProcess * (math.max<int>(1, serving) + math.max<int>(0, embedded));
  int? sized;
  if (poolAuto && (!server || sqlite)) {
    sized = 10;
  } else if (server &&
      !sqlite &&
      (poolAuto || (poolValue.isEmpty && auto != null))) {
    sized = math.max(5, math.min(10, 40 ~/ owners));
  }
  return ServerSizing(
    isolates: chosen,
    pool: sized,
    server: server,
    value: isolates ?? '',
    processes: perProcess,
    processors: processors,
    memory: memory,
    heldBy: heldBy,
    sqlite: sqlite,
    owners: owners,
  );
}

/// `auto` with its `MAX`, or null when [value] does not begin with `auto`.
({int? max})? _auto(String? value) {
  final text = value?.trim().toLowerCase() ?? '';
  if (!text.startsWith('auto')) {
    return null;
  }
  if (text == 'auto') {
    return (max: null);
  }
  final max = text.startsWith('auto:')
      ? int.tryParse(text.substring('auto:'.length))
      : null;
  if (max == null || max < 1) {
    throw EnvException(
      'APP_ISOLATES must be a whole number, auto, or auto:MAX with a MAX of '
      '1 or more; got "$value".',
    );
  }
  return (max: max);
}
