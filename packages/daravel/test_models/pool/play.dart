/// One order of events on the pool, and what has to hold after each.
library;

import 'dart:async';

import 'pg_alarm.dart' show pgNow;
import 'pg_pool.dart';
import 'sim.dart';

/// How a statement that ran alone may end.
enum End { well, dirty, locks, fails, dies, open, stuck, spent }

final class Scene {
  const Scene(
    this.name, {
    this.max = 2,
    this.shared = 0,
    this.ones = 0,
    this.quitters = 0,
    this.leavers = 0,
    this.reads = 0,
    this.readLeavers = 0,
    this.ends = const [End.well],
    this.connects = const ['ok'],
    this.resets = const ['ok'],
    this.hasLateReads = false,
    this.hasSlowReads = false,
    this.hasDeaths = false,
    this.hasTime = false,
    this.closes = const [],
    this.hasTurns = false,
    this.depth = 200,
  });

  final String name;
  final int max;

  /// How many reads share a connection.
  final int shared;

  /// Callers with a statement of their own.
  final int ones;

  /// The same, who may stop waiting for a connection.
  final int quitters;

  /// The same, whose token may be cancelled while they wait.
  final int leavers;

  /// Callers with a read that shares.
  final int reads;

  /// The same, whose token may be cancelled while they wait.
  final int readLeavers;
  final List<End> ends;
  final List<String> connects;
  final List<String> resets;
  final bool hasLateReads;
  final bool hasSlowReads;

  /// Whether the server may end a connection.
  final bool hasDeaths;
  final bool hasTime;

  /// `false` for a close, `true` for one with force.
  final List<bool> closes;

  /// Whether callers also come, and the pool closes, in the same turn as
  /// something else ends.
  final bool hasTurns;

  /// How far it goes unless told otherwise.
  final int depth;
}

const List<Scene> scenes = [
  Scene('ones', ones: 3, ends: End.values, hasTime: true),
  Scene(
    'connects',
    ones: 3,
    connects: ['ok', 'fails', 'spent', 'fails spent'],
    hasTime: true,
  ),
  Scene(
    'resets',
    ones: 3,
    ends: [End.well, End.dirty, End.locks],
    resets: ['ok', 'fails', 'spent'],
    hasTime: true,
  ),
  Scene(
    'quitters',
    ones: 1,
    quitters: 2,
    ends: [End.well, End.dirty, End.dies],
    connects: ['ok', 'fails'],
    hasTime: true,
  ),
  Scene(
    'closing',
    ones: 2,
    quitters: 1,
    ends: [End.well, End.dirty, End.locks, End.dies, End.stuck],
    connects: ['ok', 'fails'],
    resets: ['ok', 'fails'],
    hasTime: true,
    closes: [false, true],
  ),
  Scene(
    'turns',
    ones: 2,
    quitters: 1,
    ends: [End.well, End.locks, End.dies],
    connects: ['ok', 'fails'],
    closes: [false, true],
    hasTurns: true,
  ),
  Scene(
    'shared-turns',
    shared: 2,
    ones: 1,
    reads: 2,
    hasLateReads: true,
    hasDeaths: true,
    closes: [false, true],
    hasTurns: true,
  ),
  Scene('full', max: 3, ones: 3, connects: ['ok', 'refused'], hasTime: true),
  Scene(
    'full-closing',
    ones: 2,
    quitters: 1,
    ends: [End.well, End.dies],
    connects: ['ok', 'refused', 'fails'],
    hasTime: true,
    closes: [false, true],
  ),
  Scene(
    'shared-full',
    shared: 2,
    ones: 1,
    reads: 2,
    connects: ['ok', 'refused'],
    hasDeaths: true,
    hasTime: true,
  ),
  Scene('reads', shared: 2, ones: 1, reads: 3, hasLateReads: true),
  Scene('many-reads', shared: 2, ones: 1, reads: 5),
  Scene(
    'slow',
    shared: 2,
    ones: 2,
    reads: 2,
    hasLateReads: true,
    hasSlowReads: true,
    hasTime: true,
  ),
  Scene('one-slow', shared: 2, ones: 1, reads: 3, hasSlowReads: true),
  Scene(
    'one-line',
    max: 1,
    shared: 2,
    ones: 1,
    quitters: 1,
    reads: 2,
    ends: [End.well, End.dirty],
    hasLateReads: true,
    hasDeaths: true,
    hasTime: true,
  ),
  Scene(
    'shared-closing',
    shared: 2,
    ones: 1,
    reads: 2,
    connects: ['ok', 'fails'],
    hasLateReads: true,
    hasDeaths: true,
    hasTime: true,
    closes: [false, true],
  ),
  Scene(
    'leavers',
    ones: 1,
    leavers: 2,
    ends: [End.well, End.dirty],
    connects: ['ok', 'fails'],
    hasTime: true,
  ),
  Scene(
    'leavers-turns',
    max: 1,
    ones: 1,
    leavers: 2,
    ends: [End.well, End.dirty, End.dies],
    connects: ['ok', 'fails'],
    closes: [false, true],
    hasTurns: true,
  ),
  Scene(
    'leavers-full',
    ones: 1,
    leavers: 1,
    connects: ['ok', 'refused'],
    hasTurns: true,
  ),
  Scene(
    'shared-leavers',
    max: 1,
    shared: 2,
    ones: 1,
    leavers: 1,
    reads: 1,
    readLeavers: 1,
    connects: ['ok', 'fails'],
    hasDeaths: true,
    hasTime: true,
  ),
  Scene(
    'shared-leavers-turns',
    max: 1,
    shared: 2,
    leavers: 1,
    reads: 2,
    readLeavers: 1,
    hasTurns: true,
  ),
];

/// What is wrong.
final class Fault implements Exception {
  Fault(this.what);

  final String what;

  @override
  String toString() => what;
}

enum Phase { fresh, waits, works, reads, retires, done }

final class Caller {
  Caller(this.id, this.kind);

  final int id;

  /// `one`, `quitter`, `leaver`, `read` or `read-leaver`.
  final String kind;
  bool get isRead => kind.startsWith('read');

  /// What ends its wait, when it is a leaver.
  late final CancellationToken? token = kind.endsWith('leaver')
      ? CancellationToken()
      : null;
  Phase phase = Phase.fresh;

  /// When it asked, and as which of all.
  int asked = 0;
  int number = 0;
  bool hasQuit = false;
  Object? failure;
  PgWireConnection? connection;
  SimRead? read;
  Completer<End>? work;
}

/// A time in the look: only its place among the others counts ([World.run]).
final class _Time {
  _Time(this.at);

  final int at;
}

final class Play {
  Play(this.scene) {
    world = World()
      ..deadlines = () =>
          callers.where(_counts).map((caller) => caller.asked + limit);
    world.run(() {
      pool = PgWirePool(
        PgSettings(maxConnections: scene.max, sharedReads: scene.shared),
      );
    });
    for (final (kind, count) in [
      ('one', scene.ones),
      ('quitter', scene.quitters),
      ('leaver', scene.leavers),
      ('read', scene.reads),
      ('read-leaver', scene.readLeavers),
    ]) {
      for (var i = 0; i < count; i++) {
        callers.add(Caller(callers.length, kind));
      }
    }
  }

  final Scene scene;
  late final PgWirePool pool;
  final List<Caller> callers = <Caller>[];

  /// The line of each connection that reads have shared.
  final Map<PgWireConnection, PgLine> _lines = <PgWireConnection, PgLine>{};

  /// Lines that nobody uses, with an answer to come: the pool only counts
  /// them.
  Iterable<PgLine> get _ending => _lines.values.where(
    (line) => line.users == 0 && line.connection.isSharing,
  );

  /// Whether close() was called, and at last with force; null before.
  bool? forced;

  /// Which calls of close() are not over: 0 the first, 1 the second.
  final Set<int> _closing = <int>{};
  bool get hasClosed => forced != null && _closing.isEmpty;

  Never _wrong(String what) => throw Fault(what);

  // --- Callers, as postgres_driver.dart does it ----------------------------

  int _asked = 0;

  void _asks(Caller caller) => caller
    ..phase = Phase.waits
    ..asked = world.now
    ..number = _asked++;

  void _start(Caller caller) {
    _asks(caller);
    runZoned(
      () => unawaited(caller.isRead ? _read(caller) : _one(caller)),
      zoneValues: {#caller: caller.id, #token: caller.token},
    );
  }

  void _failed(Caller caller, Object error) {
    if (error is! TimeoutException &&
        error is! PgException &&
        !(error is OperationCancelledException && _hasLeft(caller))) {
      world.uncaught.add('caller ${caller.id} got $error');
    }
    caller
      ..failure = error
      ..phase = Phase.done;
  }

  static bool _hasLeft(Caller caller) => caller.token?.isCancelled ?? false;

  void _notLeft(Caller caller, PgWireConnection connection) {
    if (_hasLeft(caller)) {
      world.uncaught.add(
        'connection ${connection.id} goes to caller ${caller.id}, who has left',
      );
    }
  }

  /// Notes in the model's own books that [caller] has [connection] alone.
  void _own(Caller caller, PgWireConnection connection) {
    _notLeft(caller, connection);
    if (connection.owner case final other?) {
      world.uncaught.add(
        'connection ${connection.id} goes to caller ${caller.id} while caller '
        '$other has it',
      );
    }
    if (connection.isSharing || connection.isBusy) {
      world.uncaught.add(
        'connection ${connection.id} goes to caller '
        '${caller.id} while reads or a statement run on it',
      );
    }
    if (!connection.isOpen && !(forced ?? false)) {
      world.uncaught.add(
        'connection ${connection.id} goes to caller '
        '${caller.id} and is closed',
      );
    }
    if (connection.isDirty || connection.isSpent || connection.mayHoldLocks) {
      world.uncaught.add(
        'connection ${connection.id} goes to caller '
        '${caller.id} as another left it',
      );
    }
    connection.owner = caller.id;
    caller.connection = connection;
  }

  Future<void> _one(Caller caller) async {
    final PgWireConnection connection;
    try {
      connection = pool.takeReady(pgNow()) ?? await pool.acquire();
    } catch (error) {
      _failed(caller, error);
      return;
    }
    _own(caller, connection);
    final since = world.now;
    Object? failure;
    if (!caller.hasQuit) {
      caller.phase = Phase.works;
      connection.isRunning = connection.isOpen;
      connection.queries++;
      final end = await (caller.work = Completer<End>()).future;
      switch (end) {
        case End.well || End.stuck:
          break;
        case End.dirty:
          connection.isDirty = true;
        case End.locks:
          connection.mayHoldLocks = true;
        case End.fails:
          failure = PgException('Failed.');
        case End.dies:
          failure = PgException('Ended.', severity: Severity.fatal);
          connection.shut(failure);
        case End.open:
          connection.isIdle = false;
        case End.spent:
          connection.isSpent = true;
      }
      if (end == End.stuck) {
        failure = TimeoutException('The statement ran out of time.');
      } else {
        connection.ended();
      }
    }
    connection.owner = null;
    caller
      ..connection = null
      ..phase = Phase.retires;
    final retiring = pool.giveBack(connection, since, failure);
    if (retiring != null) {
      try {
        await retiring;
      } catch (error) {
        world.uncaught.add('giveBack failed: $error');
      }
    }
    caller.phase = Phase.done;
  }

  Future<void> _read(Caller caller) async {
    while (true) {
      _asks(caller);
      final PgLine line;
      try {
        line = pool.takeLine(pgNow()) ?? await pool.waitForLine();
      } catch (error) {
        _failed(caller, error);
        return;
      }
      final connection = line.connection;
      _notLeft(caller, connection);
      _lines[connection] = line;
      if (connection.owner case final other?) {
        world.uncaught.add(
          'connection ${connection.id} takes the read of '
          '${caller.id} while caller $other has it alone',
        );
      }
      caller
        ..phase = Phase.reads
        ..connection = connection;
      try {
        final read = caller.read = connection.read();
        await read.answer.future;
        caller.phase = Phase.done;
        return;
      } on NotRun {
        // To another connection.
      } catch (error) {
        _failed(caller, error);
        return;
      } finally {
        caller
          ..read = null
          ..connection = null;
        pool.leave(line);
      }
    }
  }

  // --- Events ---------------------------------------------------------------

  /// The most microtasks after which something may come in the same turn.
  static const int _turns = 16;
  static const String _then = ', and ';

  /// The names of all that can happen now. Not each can: a turn may end before.
  Iterable<String> get names sync* {
    final can = moves().keys.toList();
    yield* can;
    if (!scene.hasTurns) {
      return;
    }
    for (final first in can) {
      if (_isCall(first) || first == 'time' || first.startsWith('slow')) {
        continue;
      }
      for (final second in can.where(_isCall)) {
        for (var after = 0; after < _turns; after++) {
          yield '$first$_then$after microtasks later: $second';
        }
      }
    }
  }

  static bool _isCall(String move) =>
      move.endsWith('asks') ||
      move.endsWith('waits no longer') ||
      move.endsWith('gives up') ||
      move.startsWith('close');

  /// What can happen now, by name.
  Map<String, void Function()> moves() {
    final can = <String, void Function()>{};
    String? fresh;
    for (final caller in callers) {
      final id = caller.id;
      switch (caller.phase) {
        case Phase.fresh:
          // Which of two alike comes first makes no difference.
          if (fresh != caller.kind) {
            can['${caller.kind} $id asks'] = () => _start(caller);
          }
          fresh = caller.kind;
        case Phase.waits:
          if (caller.kind == 'quitter' && !caller.hasQuit) {
            can['$id waits no longer'] = () => caller.hasQuit = true;
          }
          if (caller.token case final token? when !token.isCancelled) {
            can['$id gives up'] = () {
              // In the same turn it may have a connection by now.
              if (caller.phase == Phase.waits) {
                token.cancel();
              }
            };
          }
        case Phase.works:
          for (final end in scene.ends) {
            can['$id ends: ${end.name}'] = () => caller.work!.complete(end);
          }
        case Phase.reads:
          final connection = caller.connection!;
          final read = caller.read!;
          if (scene.hasLateReads && !connection.isCancelling) {
            can['read $id is late'] = () =>
                connection.late(read, wereSent: false);
            if (connection.reads.length > 1) {
              can['read $id is late among sent ones'] = () =>
                  connection.late(read, wereSent: true);
            }
            if (identical(read, connection.reads.first)) {
              can['read $id is cancelled'] = connection.cancel;
            }
          }
        case Phase.retires || Phase.done:
          break;
      }
    }
    for (final connection in world.all) {
      final id = connection.id;
      if (connection.opening case final waiting? when !waiting.isCompleted) {
        for (final end in scene.connects) {
          if (end.endsWith('spent') && !_mayTryAgain) {
            continue;
          }
          can['connect $id: $end'] = () {
            connection.isSpent = end.endsWith('spent');
            end.startsWith('ok') || end == 'spent'
                ? waiting.complete()
                : waiting.completeError(
                    PgException(end == 'refused' ? noneLeft : 'Refused.'),
                  );
          };
        }
      }
      if (connection.resetting case final waiting?) {
        for (final end in scene.resets) {
          can['reset $id: $end'] = () {
            connection
              ..resetting = null
              ..isSpent = end == 'spent';
            end == 'fails'
                ? waiting.completeError(PgException('Failed.'))
                : waiting.complete();
          };
        }
      }
      if (connection.isCancelling) {
        can['cancel on $id: ok'] = () => connection.cancelled(tooLate: false);
        can['cancel on $id: too late'] = () =>
            connection.cancelled(tooLate: true);
      } else if (connection.reads.isNotEmpty) {
        can['answer on $id'] = connection.answer;
        if (scene.hasSlowReads && !connection.isSlow) {
          can['slow read on $id'] = () => connection.isSlow = true;
        }
      }
      if (connection.isShut && !connection.hasClosed) {
        can['connection $id is gone'] = connection.gone;
      }
      if (scene.hasDeaths && connection.isOpen && connection.opening == null) {
        can['the server ends $id'] = () =>
            connection.shut(PgException('Ended.', severity: Severity.fatal));
      }
    }
    if (scene.hasTime && world.timers.isNotEmpty) {
      can['time'] = () {};
    }
    if (world.isPaused && !pool.isClosing) {
      can['the pause is over'] = () => world.isPaused = false;
    }
    if (world.asksAgain &&
        world.asked < 2 &&
        !world.isPaused &&
        !pool.isClosing) {
      can['the pool asks again'] = () {
        world
          ..asksAgain = false
          ..asked += 1;
        pool.askAgain();
      };
    }
    for (final force in scene.closes) {
      // The driver closes again, with force, when the first takes long.
      if (forced == null || (forced == false && force && !hasClosed)) {
        can[force ? 'close with force' : 'close'] = () => _close(force: force);
      }
    }
    return can;
  }

  void _close({required bool force}) {
    final call = forced == null ? 0 : 1;
    forced = force;
    _closing.add(call);
    runZoned(
      () => unawaited(
        pool.close(force: force).then((_) => _closing.remove(call)),
      ),
      zoneValues: {#caller: callers.length + call},
    );
  }

  /// Lets [move] happen; false when its turn ended before.
  bool step(String move) {
    final looks = _looks(move);
    if (move == 'time') {
      world.ring();
    } else if (move.split(_then) case [final first, final second]) {
      final can = moves();
      final [count, ...] = second.split(' ');
      final isThere = world.run(
        can[first]!,
        after: int.parse(count),
        then: can[second.split(': ').skip(1).join(': ')],
      );
      if (!isThere) {
        return false;
      }
    } else {
      final run = moves()[move];
      if (run == null) {
        _wrong('the model cannot repeat "$move"');
      }
      world.run(run);
    }
    _check();
    if (looks || _begins(move)) {
      _checkMoving();
    }
    return true;
  }

  /// Whether a line began in [move], which has been.
  bool _begins(String move) =>
      move.startsWith('connect ') &&
      move.endsWith(': ok') &&
      pool.shared.any((line) => move == 'connect ${line.connection.id}: ok');

  /// Whether the pool looks at each line in [move], which is still to come:
  /// somebody comes who waits for a connection, or a read leaves others behind.
  bool _looks(String move) {
    if (move.contains(_then)) {
      return false;
    }
    if (move.startsWith('answer on ')) {
      final id = int.parse(move.split(' ').last);
      final line = pool.shared.where((one) => one.connection.id == id);
      return line.isNotEmpty &&
          line.single.users > 1 &&
          !line.single.connection.reads.first.isDropped;
    }
    if (move.startsWith('read ') && move.contains(' is late')) {
      final caller = callers[int.parse(move.split(' ')[1])];
      final connection = caller.connection!;
      // Else all behind it leave as well.
      final othersStay =
          move.endsWith('among sent ones') ||
          !identical(connection.reads.first, caller.read);
      return othersStay &&
          pool.shared.any((line) {
            return identical(line.connection, connection) && line.users > 1;
          });
    }
    return move.endsWith(' asks') && !move.startsWith('read');
  }

  /// A line that does not move helps nobody who waits for a connection.
  void _checkMoving() {
    final moving = pool.shared.where((line) => !line.connection.isSlow);
    final kept = moving.where((line) => line.isReserved).length;
    if (kept < moving.length && kept < pool.waiting.length) {
      _wrong(
        '${pool.waiting.length} wait for a connection, and $kept of '
        '${moving.length} lines that move are kept for them',
      );
    }
  }

  /// What holds whenever nothing runs.
  void _check() {
    if (world.uncaught.isNotEmpty) {
      _wrong('${world.uncaught.first}');
    }
    for (final caller in callers) {
      if (caller.phase == Phase.waits && _hasLeft(caller)) {
        _wrong('caller ${caller.id} has left, and still waits');
      }
    }
    final free = pool.free;
    if (free.toSet().length != free.length) {
      _wrong('a connection is free twice');
    }
    for (final connection in free) {
      if (connection.owner != null ||
          connection.isSharing ||
          (connection.isBusy && connection.isOpen)) {
        _wrong('connection ${connection.id} is free and in use');
      }
    }
    for (final line in pool.shared) {
      if (line.connection.owner != null) {
        _wrong('connection ${line.connection.id} is shared and has an owner');
      }
      final here = callers
          .where((caller) => identical(caller.connection, line.connection))
          .length;
      if (here != line.users) {
        _wrong('a line counts ${line.users} reads and has $here');
      }
    }
    if (pool.taken != pool.every.length) {
      _wrong(
        '${pool.taken} places are taken by ${pool.every.length} '
        'connections',
      );
    }
    if (pool.taken > pool.room || pool.room > scene.max) {
      _wrong('${pool.taken} connections, and ${pool.room} are allowed');
    }
    final waits = pool.waiting.length + pool.reading.length;
    if (waits > callers.where((one) => one.phase == Phase.waits).length) {
      _wrong('one that waits no more stands in the queue');
    }
    if (waits > 0 && (free.isNotEmpty || pool.taken < pool.room)) {
      _wrong('$waits wait while there is a connection or a place');
    }
    if (waits > 0 && pool.room < scene.max && !world.asksAgain) {
      _wrong('$waits wait, and nobody asks the server again');
    }
    if (pool.promised > pool.waiting.length && !pool.isClosing) {
      _wrong(
        '${pool.promised} places are promised to ${pool.waiting.length} '
        'callers',
      );
    }
    // They get the place as well of one that ends.
    final leaving = pool.every.where((one) => one.isShut).length;
    final kept = pool.shared
        .followedBy(_ending)
        .where((line) => line.isReserved)
        .length;
    if (_ending.length != pool.ending) {
      _wrong(
        '${pool.ending} lines are ending, and there are '
        '${_ending.length}',
      );
    }
    if (kept < pool.shared.length && kept + leaving < pool.waiting.length) {
      _wrong(
        '${pool.waiting.length} wait for a connection, and of '
        '${pool.shared.length} that reads share $kept are kept for them',
      );
    }
    if (pool.waiting.isEmpty &&
        !pool.isClosing &&
        pool.shared.any((line) => line.isReserved)) {
      _wrong('a line is kept for nobody');
    }
    if (pool.reading.isNotEmpty && pool.shared.any(pool.hasRoom)) {
      _wrong('a read waits while there is room for it');
    }
  }

  // --- The end ----------------------------------------------------------------

  void _all(bool Function(String move) which) {
    for (var i = 0; i < 1000; i++) {
      final next = moves().keys.where(which).firstOrNull;
      if (next == null) {
        return;
      }
      step(next);
    }
    _wrong('it does not come to rest');
  }

  static bool _isWell(String move) =>
      move.endsWith('ends: well') ||
      move.endsWith(': ok') ||
      move.startsWith('answer') ||
      move.endsWith('is gone');

  /// All that is under way ends well, or with [byTime] nothing does until every
  /// deadline is over. Then the pool closes.
  void runOut({required bool byTime}) {
    // Those whose connection has failed hear of it once its socket is closed,
    // and who is being cancelled once that is over.
    final failed =
        callers.where((caller) => caller.failure != null).length +
        world.all
            .where((one) => (one.isShut && !one.hasClosed) || one.isCancelling)
            .length;
    if (byTime) {
      _all((move) => move.endsWith('is gone'));
      for (var i = 0; world.timers.isNotEmpty; i++) {
        if (i > 100) {
          _wrong('there is always one more timer');
        }
        step('time');
        // A socket closes without the server.
        _all((move) => move.endsWith('is gone'));
      }
      for (final caller in callers) {
        if (caller.phase == Phase.waits) {
          _wrong('caller ${caller.id} still waits after every deadline');
        }
      }
      if (forced == false && !hasClosed) {
        world.run(() => _close(force: true));
      }
      if (forced ?? false) {
        // Nobody has to end anything for that.
        _all((move) => move.endsWith('is gone'));
        if (!hasClosed) {
          _wrong('a close with force waits for those at work');
        }
      }
    }
    _all(_isWell);
    for (final caller in callers) {
      if (caller.phase != Phase.done && caller.phase != Phase.fresh) {
        _wrong('caller ${caller.id} never ends (${caller.phase.name})');
      }
    }
    if (!byTime &&
        forced == null &&
        callers.where((caller) => caller.failure != null).length > failed) {
      _wrong('a caller fails although all goes well');
    }
    if (pool.waiting.isNotEmpty ||
        pool.reading.isNotEmpty ||
        pool.shared.isNotEmpty ||
        pool.ending != 0 ||
        pool.promised != 0) {
      _wrong('something is left when all have ended');
    }
    if (forced == null) {
      world.run(() => _close(force: byTime));
      _all(_isWell);
    }
    if (!hasClosed) {
      _wrong('close() never ends');
    }
    if (pool.every.isNotEmpty || pool.taken != 0) {
      _wrong('the pool has closed and counts ${pool.taken} connections');
    }
    if (world.all.any((connection) => !connection.hasClosed)) {
      _wrong('the pool has closed and a connection is open');
    }
    if (world.timers.isNotEmpty) {
      _wrong('the pool has closed and a timer runs');
    }
  }

  /// Each connection that is spent when it opens leads to another: some, not
  /// one after the other for ever.
  static bool get _mayTryAgain => world.connections <= 4;

  /// Whether the deadline of [caller] still counts though it has its place: a
  /// connection is opened or reset for it, and there may be another try.
  static bool _counts(Caller caller) =>
      (caller.phase == Phase.waits || _hasLeft(caller)) &&
      world.all.any(
        (one) =>
            one.by == caller.id &&
            (one.opening != null || one.resetting != null),
      );

  /// Who of [ids] is still there; the others have no name any more.
  String _names(Set<int> ids) => ([
    for (final id in ids)
      if (id >= 0 && id < callers.length && callers[id].phase == Phase.done)
        'x'
      else
        '$id',
  ]..sort()).join(',');

  /// The state, the same for those that behave alike from here.
  String look() {
    final parts = <Object>[
      pool.taken, ' ', pool.promised, ' ', pool.ending, ' ', //
      pool.isClosing, ' ', forced ?? '-', _closing, //
      ' ', pool.room, world.isPaused, world.asksAgain, world.asked,
    ];
    final names = <PgWireConnection, int>{};
    for (final connection in world.all) {
      if (!connection.hasClosed || pool.every.contains(connection)) {
        names[connection] = names.length;
      }
    }
    for (final connection in names.keys) {
      final c = connection;
      parts.addAll([
        '\nc', names[c]!, pool.every.contains(c), c.owner ?? '-', //
        c.isRunning, c.isShut, c.hasClosed, c.isDirty, c.isSpent, //
        c.mayHoldLocks, c.isIdle, c.isSharing, c.takesNoMore, c.isSlow, //
        c.isCancelling, //
        c.opening == null ? '' : 'opens', c.resetting == null ? '' : 'resets',
        c.opening == null && c.resetting == null ? '' : c.by,
        if (_ending.any((line) => identical(line.connection, c)))
          _lines[c]!.isReserved ? 'ends for one' : 'ends',
        ' ', _names(c.closing), ' ', //
        for (final read in c.reads)
          'r${callers.indexWhere((one) => identical(one.read, read))}',
      ]);
    }
    parts.add('\nfree');
    for (final connection in pool.free) {
      parts.addAll([' ', names[connection] ?? 'x']);
    }
    for (final line in pool.shared) {
      parts.addAll([
        '\nline ', names[line.connection] ?? 'x', ' ', //
        line.users, line.isReserved,
      ]);
    }
    for (final (name, list) in [('\nw', pool.waiting), ('\nr', pool.reading)]) {
      parts.add(name);
      for (final deadline in list) {
        parts.add(_Time(deadline));
      }
    }
    for (final caller in callers) {
      parts.addAll([
        '\n', caller.phase.index, caller.hasQuit, //
        caller.failure != null,
        // Its place among those that wait.
        if (caller.phase == Phase.waits)
          '#${callers.where((other) {
            return other.phase == Phase.waits && other.number < caller.number;
          }).length}',
        if (_counts(caller)) _Time(caller.asked + limit),
        if (caller.connection case final connection?) names[connection] ?? 'x',
      ]);
    }
    parts.add('\nt');
    // In the order in which they ring.
    final timers = [...world.timers.indexed]
      ..sort((a, b) {
        final byDue = a.$2.due.compareTo(b.$2.due);
        return byDue == 0 ? a.$1.compareTo(b.$1) : byDue;
      });
    for (final (_, timer) in timers) {
      parts.addAll([' ', timer.by, _Time(timer.due)]);
    }
    parts.addAll(['\nnow', _Time(world.now)]);
    if (scene.connects.contains('spent')) {
      parts.add('\n${_mayTryAgain ? world.connections : 'enough'}');
    }
    final times = {
      for (final part in parts)
        if (part is _Time) part.at,
    }.toList()..sort();
    return parts
        .map((part) => part is _Time ? '@${times.indexOf(part.at)}' : part)
        .join();
  }
}
