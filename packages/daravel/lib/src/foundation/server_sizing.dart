import 'dart:math' as math;

import 'exceptions.dart';

/// The memory `APP_ISOLATES=auto` counts for each HTTP isolate, of the
/// memory limit of the process or of the machine: 256 MiB. A rule of thumb, not what an
/// isolate uses, which depends on the application (from under 100 MiB to
/// several GiB for one process in the measurements of Blueprint #177): it
/// keeps a small container from starting many isolates, and cannot promise
/// that they fit.
const int autoIsolateMemory = 256 * 1024 * 1024;

/// The most HTTP isolates `APP_ISOLATES=auto` chooses, whatever the
/// processors.
const int autoIsolateCeiling = 8;

/// What held the number `APP_ISOLATES=auto` chose ([ServerSizing.heldBy]).
enum SizingLimit {
  /// The usable processors, shared by the processes.
  processors,

  /// The memory limit of the process, or the memory of the machine
  /// ([autoIsolateMemory] for each).
  memory,

  /// The isolates the VM runs at a time, or [autoIsolateCeiling].
  vm,

  /// The `MAX` of `auto:MAX`.
  maximum,

  /// SQLite: one isolate.
  sqlite,

  /// A store or queue that keeps its state in each isolate
  /// ([ServerSizing.isolateState]): one isolate, as several would split
  /// its entries, locks, rate limits or jobs.
  isolateState,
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
    this.serving = 1,
    this.embedded = 0,
    this.poolSized = false,
    this.isolateState = const [],
    this.sizedFor,
  });

  /// The HTTP isolates of each process `APP_ISOLATES=auto` chose (an
  /// unset one too, for a server); null when `APP_ISOLATES` is a number,
  /// or unset outside a server.
  final int? isolates;

  /// The connections of each pool that `DB_POOL_SIZE` stands for: sized
  /// for a server when it is `auto`, or unset with `APP_ISOLATES=auto` and
  /// a default connection that is not SQLite; 10 for a command when it is
  /// `auto`; null when it is left as it is.
  final int? pool;

  /// Whether this is the plan of a server.
  final bool server;

  /// `APP_ISOLATES` as it was given; empty when it is unset.
  final String value;

  /// The processes (`APP_PROCESSES`).
  final int processes;

  /// The usable processors.
  final int processors;

  /// The memory the process may use in bytes (its limit, or what the
  /// machine has); null when it is not known.
  final int? memory;

  /// What held [isolates] to its number; null when [isolates] is.
  final SizingLimit? heldBy;

  /// Whether the default connection is SQLite.
  final bool sqlite;

  /// The isolates that each hold a pool: the HTTP isolates and the
  /// embedded ones, in every process.
  final int owners;

  /// The HTTP isolates of each process, chosen or given.
  final int serving;

  /// The embedded isolates of each process.
  final int embedded;

  /// Whether [pool] was sized for the isolates, rather than standing for
  /// `auto` in a command, or next to a pool in `DB_URL`, which wins.
  final bool poolSized;

  /// The settings whose store or queue keeps its state in each isolate
  /// (`CACHE_STORE=memory`), which hold [isolates] to 1.
  final List<String> isolateState;

  /// The HTTP isolates `auto` chose at boot, for which the pool and
  /// hashing were sized, when the number was held to 1 after boot
  /// ([heldAfterBoot]); null otherwise.
  final int? sizedFor;

  /// This plan held to one HTTP isolate after boot, for what only the
  /// booted application showed: [settings] whose store, queue or state is
  /// kept in each isolate, or with [sqlite] a default connection of
  /// SQLite (named in [settings] as `DB_CONNECTION=name`, and what holds
  /// it, [SizingLimit.sqlite]). [isolates] is 1 and [sizedFor] the number
  /// chosen, for which [pool] stays sized.
  ServerSizing heldAfterBoot(List<String> settings, {bool sqlite = false}) =>
      ServerSizing(
        isolates: 1,
        pool: pool,
        server: server,
        value: value,
        processes: processes,
        processors: processors,
        memory: memory,
        heldBy: sqlite ? SizingLimit.sqlite : SizingLimit.isolateState,
        sqlite: sqlite || this.sqlite,
        owners: processes * (1 + embedded),
        serving: 1,
        embedded: embedded,
        poolSized: poolSized,
        isolateState: List.unmodifiable([
          for (final setting in settings)
            if (!sqlite || !setting.startsWith('DB_CONNECTION=')) setting,
        ]),
        sizedFor: isolates,
      );

  /// Whether [isolates] stands for an unset (or empty) `APP_ISOLATES`,
  /// which a server reads as `auto`.
  bool get isolatesByDefault => isolates != null && value.trim().isEmpty;

  /// The connections the pools of `DB_POOL_SIZE` can open together, when
  /// [pool] was sized: about 40, more from 9 isolates that hold a pool (at
  /// least 5 each). Not counted: a pool of another connection, and the
  /// workers an embedded isolate starts (the queue workers of Horizon read
  /// `DB_POOL_SIZE` as a command does, or take the numbers of their
  /// process of `APP_PROCESSES`).
  int? get connections => poolSized && pool != null ? pool! * owners : null;

  /// The values that stand for `auto`, to put in the environment of the
  /// application, of its HTTP isolates, embedded isolates and processes.
  Map<String, String> get environment => {
    if (isolates != null) 'APP_ISOLATES': '$isolates',
    if (pool != null) 'DB_POOL_SIZE': '$pool',
  };

  /// The line a server logs when it starts; null when nothing was sized.
  /// [defaultPool] is the pool the default connection opens, when it is
  /// known: one its configuration sets wins over [pool], and the line says
  /// what it opens.
  String? describe({int? defaultPool}) {
    if (!server) {
      return null;
    }
    final total = connections;
    // DB_POOL_SIZE=auto next to a pool in DB_URL: what it stands for.
    final kept = 'DB_POOL_SIZE=auto: $pool, as the pool in DB_URL wins.';
    final past = total != null && total > 40
        ? "; check the database's max_connections"
        : '';
    // A pool the default connection sets itself: what it opens.
    final own = defaultPool != null && (!poolSized || defaultPool != pool)
        ? ' The default connection opens $defaultPool each (its own pool), '
              '${defaultPool * owners} connections at most'
              "${defaultPool * owners > 40 ? "; check the database's max_connections" : ''}."
        : '';
    final each = processes > 1 ? ' in each of $processes processes' : '';
    final isolates = this.isolates;
    if (isolates == null) {
      if (!poolSized) {
        return pool == null ? (own.isEmpty ? null : own.trim()) : '$kept$own';
      }
      final beside = embedded == 0
          ? ''
          : ' and $embedded embedded ${embedded == 1 ? 'isolate' : 'isolates'}';
      return 'DB_POOL_SIZE=auto: $pool each for $serving HTTP '
          '${serving == 1 ? 'isolate' : 'isolates'}$beside$each, $total '
          'connections at most$past.$own';
    }
    final noun = isolates == 1 ? 'isolate' : 'isolates';
    final usable =
        '$processors usable ${processors == 1 ? 'processor' : 'processors'}';
    final afterBoot = sizedFor == null
        ? ''
        : '; seen once booted, so the database pool and hashing were sized '
              'for $sizedFor';
    final why = switch (heldBy) {
      SizingLimit.sqlite => 'SQLite: one isolate writes$afterBoot',
      SizingLimit.isolateState =>
        '${_listed(isolateState)} '
            '${isolateState.length == 1 ? 'keeps its' : 'keep their'} state '
            'in each isolate$afterBoot',
      null || SizingLimit.processors => usable,
      SizingLimit.memory =>
        '$usable; held to $isolates by ${_size(memory!)} of memory',
      SizingLimit.vm =>
        '$usable; held to $isolates by the isolates the VM runs at a time',
      SizingLimit.maximum =>
        '$usable; held to $isolates by ${value.trim().toLowerCase()}',
    };
    final pools = !poolSized
        ? (pool == null ? '' : ' $kept')
        : ' Database pool: $pool each, $total connections at most$past.';
    final given = isolatesByDefault
        ? 'auto (the default)'
        : value.trim().toLowerCase();
    return 'APP_ISOLATES=$given: $isolates HTTP '
        '$noun$each ($why).$pools$own';
  }

  static String _listed(List<String> items) => items.length < 2
      ? items.join()
      : '${items.sublist(0, items.length - 1).join(', ')} and ${items.last}';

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
/// processor of each of the [processes], held to the [memory]
/// ([autoIsolateMemory] each), to the isolates the VM runs at a time
/// ([budget], less the main isolate and the [embedded] ones, shared with
/// [hashing] isolates each), to [autoIsolateCeiling] and to `MAX`, and to 1
/// with [sqlite] or with settings whose store or queue keeps its state in
/// each isolate ([isolateState], such as `CACHE_STORE=memory`); at least
/// 1. For a [server], an unset or empty `APP_ISOLATES` is `auto`; a number,
/// 1 among them, is left as it is.
///
/// A [server] sizes `DB_POOL_SIZE` when it is `auto`, or unset with
/// `APP_ISOLATES=auto` (or unset) and a default connection other than
/// [sqlite]: about
/// 40 connections shared by the isolates that hold a pool (the HTTP and
/// [embedded] isolates of every process), 5 to 10 each. A command reads
/// `DB_POOL_SIZE=auto` as 10, and so does a server whose `DB_URL` has a
/// pool of its own ([urlPool]), which wins. A number is left as it is.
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
  bool urlPool = false,
  List<String> isolateState = const [],
}) {
  final auto =
      _auto(isolates) ??
      (server && (isolates?.trim().isEmpty ?? true) ? (max: null) : null);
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
      if (isolateState.isNotEmpty) SizingLimit.isolateState: 1,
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
  final sizes =
      server &&
      !urlPool &&
      (poolAuto || (poolValue.isEmpty && auto != null && !sqlite));
  final sized = sizes
      ? math.max(5, math.min(10, 40 ~/ owners))
      : (poolAuto ? 10 : null);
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
    serving: math.max(1, serving),
    embedded: math.max(0, embedded),
    poolSized: sizes,
    isolateState: auto == null ? const [] : List.unmodifiable(isolateState),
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
