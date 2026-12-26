@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:postgres/postgres.dart' as pg;
import 'package:test/test.dart';

import 'support/postgres_trace.dart';
import 'support/test_databases.dart';

/// What A does on the only connection of a pool, and B after it.
final class _Story {
  const _Story(
    this.what, {
    required this.told,
    required this.saved,
    this.steps = const [],
    this.arrange,
    this.act = '',
    this.ask,
    this.body,
    this.isWarm = true,
    this.savepoint = false,
    this.play,
    this.leaves,
  });

  final String what;

  /// What A and B are told, and how many rows each has saved.
  final (String, String) told;
  final (int, int) saved;

  /// The steps it is about, which have to be in its run in this order.
  final List<String> steps;

  /// Before A begins.
  final Future<void> Function(_Stage stage)? arrange;

  /// What the server does as it writes the row of A: see [_schema].
  final String act;

  /// The one write of A, when it is not a plain one.
  final Future<void> Function(_Stage stage)? ask;

  /// The body of A's transaction; without one A writes a row, and no more.
  final Future<void> Function(_Stage stage)? body;

  /// Whether the connection keeps the write already.
  final bool isWarm;

  /// Whether the body begins with a savepoint.
  final bool savepoint;

  /// What happens while A waits, or after B has begun.
  final Future<void> Function(_Stage stage)? play;

  /// The step that what A did stands for, once A was told.
  final String? leaves;
}

/// How the server behaves with the row of A: `trace_script` says it.
const String _schema =
    '''
CREATE TABLE trace_script (what text);
CREATE SEQUENCE trace_times;
CREATE SEQUENCE trace_transaction;
CREATE SEQUENCE trace_ids AS integer;
CREATE TABLE $tracedTable (
  id integer NOT NULL DEFAULT nextval('trace_ids'), who text NOT NULL);
CREATE FUNCTION trace_act(after_tag boolean) RETURNS void LANGUAGE plpgsql AS \$\$
DECLARE act text;
BEGIN
  -- Not taken back with the transaction.
  PERFORM setval('trace_transaction', pg_current_xact_id()::text::bigint);
  SELECT replace(what, 'late ', '') INTO act FROM trace_script
    WHERE (what LIKE 'late %') = after_tag;
  IF act = 'wait' THEN PERFORM pg_advisory_xact_lock_shared(1);
  ELSIF act = 'refuse' THEN RAISE EXCEPTION 'refused';
  ELSIF act = 'undefined' THEN RAISE EXCEPTION USING ERRCODE = '42P01';
  ELSIF act = 'deadlock once' THEN
    IF nextval('trace_times') = 1 THEN
      RAISE EXCEPTION USING ERRCODE = '40P01';
    END IF;
  ELSIF act = 'forget' THEN EXECUTE 'DEALLOCATE ALL';
  ELSIF act = 'slow' THEN PERFORM pg_sleep(10);
  END IF;
END \$\$;
CREATE FUNCTION trace_row() RETURNS trigger LANGUAGE plpgsql AS \$\$
BEGIN
  IF NEW.who = 'A' THEN PERFORM trace_act(TG_WHEN = 'AFTER'); END IF;
  RETURN NEW;
END \$\$;
CREATE TRIGGER trace_before BEFORE INSERT ON $tracedTable
  FOR EACH ROW EXECUTE FUNCTION trace_row();
CREATE CONSTRAINT TRIGGER trace_after AFTER INSERT ON $tracedTable
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION trace_row();
-- The first run of read 2, and that of 3, waits for the lock of its number.
CREATE SEQUENCE trace_naps_2;
CREATE SEQUENCE trace_naps_3;
CREATE FUNCTION trace_nap(id integer) RETURNS integer LANGUAGE plpgsql AS \$\$
BEGIN
  IF id IN (2, 3) THEN
    IF nextval('trace_naps_' || id) = 1 THEN
      PERFORM pg_advisory_xact_lock_shared(id);
    END IF;
  END IF;
  RETURN id;
END \$\$;
CREATE VIEW $tracedView AS
  SELECT id, trace_nap(id) AS slept FROM generate_series(1, 9) AS id;
''';

const String _role = 'daravel_traces';
const String _setConfig = 'FUNCTION pg_catalog.set_config(text, text, boolean)';

/// One run: the client under test, and an administrator beside it.
final class _Stage {
  _Stage._(this.recorder, this.proxy, this._admin, this._app);

  static Future<_Stage> open(String url, {Blind? blind, int shared = 0}) async {
    final uri = Uri.parse(url);
    final recorder = PgRecorder(blind: blind);
    final proxy = await FaultyProxy.start(uri.host, uri.port, recorder);
    recorder.watch(proxy.port);
    final app = DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'pgsql',
        connections: {
          'pgsql': ConnectionConfig(
            driver: 'pgsql',
            host: '127.0.0.1',
            port: proxy.port,
            database: uri.path.substring(1),
          ),
        },
      ),
      drivers: {
        'pgsql': (name, config) => PostgresDriver(
          name: name,
          host: config.host!,
          port: config.port!,
          database: config.database,
          username: _role,
          password: 'secret',
          maxConnections: shared == 0 ? 1 : 2,
          connectTimeout: const Duration(milliseconds: 1500),
          queryTimeout: Duration(milliseconds: shared == 0 ? 300 : 2000),
          client: PostgresClient.daravel,
          sharedReads: shared,
        ),
      },
    );
    return _Stage._(recorder, proxy, postgresFromUrl(url), app);
  }

  final PgRecorder recorder;
  final FaultyProxy proxy;
  final DatabaseManager _admin;
  final DatabaseManager _app;
  final Map<int, (Completer<void>, Future<void>)> _locks = {};

  Future<void> sql(String script) => _admin.unprepared(script);

  Future<void> prepare() => sql(
    'ALTER ROLE $_role RESET ALL; DROP SCHEMA public CASCADE; '
    'CREATE SCHEMA public; $_schema'
    'GRANT ALL ON SCHEMA public TO $_role;'
    'GRANT ALL ON ALL TABLES IN SCHEMA public TO $_role;'
    'GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO $_role;'
    'GRANT EXECUTE ON $_setConfig TO PUBLIC;',
  );

  /// Who waits for the lock [key] (1 is that of `wait`) does so until [unlock].
  Future<void> lock([int key = 1]) async {
    final locked = Completer<void>();
    final go = Completer<void>();
    final all = _admin.transaction(() async {
      await _admin.statement('SELECT pg_advisory_xact_lock(?::int)', [key]);
      locked.complete();
      await go.future;
    });
    _locks[key] = (go, all);
    await locked.future;
  }

  Future<void> unlock([int key = 1]) async {
    final (go, all) = _locks.remove(key)!;
    go.complete();
    await all;
  }

  /// Until the server has begun with the row of A, and waits.
  Future<void> waits() => _until(
    "SELECT 1 FROM pg_stat_activity WHERE usename = '$_role' "
    "AND wait_event_type IN ('Lock', 'Timeout')",
  );

  /// Until the server does nothing for the client any more.
  Future<void> rests() => _until(
    'SELECT 1 WHERE NOT EXISTS (SELECT 1 FROM pg_stat_activity '
    "WHERE usename = '$_role' AND state <> 'idle')",
  );

  Future<void> _until(String sql) async {
    final watch = Stopwatch()..start();
    while ((await _admin.select(sql)).isEmpty) {
      if (watch.elapsed > const Duration(seconds: 5)) {
        fail('Waited too long for: $sql');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> terminate() => _admin.select(
    'SELECT pg_terminate_backend(pid) FROM pg_stat_activity '
    "WHERE usename = '$_role'",
  );

  /// What the client keeps as a plain write.
  Future<void> write(String who) =>
      _app.table(tracedTable).insertGetId({'who': who});

  /// The same, and it changes the session.
  Future<void> writeAndSet() => _app.statement(
    'INSERT INTO $tracedTable (who) SELECT ? '
    "WHERE set_config('work_mem', '8MB', false) IS NOT NULL",
    ['A'],
  );

  /// A short read, which may share its connection.
  Future<void> read(int number) async {
    final rows = await _app.select(
      'SELECT id, slept FROM $tracedView WHERE id = ?',
      [number],
    );
    expect(rows, [
      {'id': number, 'slept': number},
    ]);
  }

  Future<void> statement(String sql) => _app.statement(sql);
  Future<T> transaction<T>(Future<T> Function() body, {int attempts = 1}) =>
      _app.transaction(body, attempts: attempts);

  /// Until the run has [step].
  Future<void> comesTo(String step) async {
    final watch = Stopwatch()..start();
    while (!recorder.run.any((made) => made.join(' ').startsWith(step))) {
      if (watch.elapsed > const Duration(seconds: 5)) {
        fail('Waited too long for: $step');
      }
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  /// Whether the last transaction that wrote a row of A was committed.
  Future<bool> hasCommitted() async =>
      (await _admin.select(
        "SELECT pg_xact_status(last_value::text::xid8) AS status "
        'FROM trace_transaction',
      )).single['status'] ==
      'committed';

  Future<(int, int)> saved() async {
    final rows = await _admin.select(
      "SELECT count(*) FILTER (WHERE who = 'A') AS a, "
      "count(*) FILTER (WHERE who = 'B') AS b FROM $tracedTable",
    );
    return (rows.single['a']! as int, rows.single['b']! as int);
  }

  Future<void> close() async {
    for (final key in [..._locks.keys]) {
      await unlock(key);
    }
    PgRecorder.stop();
    await _app.closeAll();
    await _admin.closeAll();
    await proxy.close();
  }
}

/// The word of the model for what a caller was told.
String _word(Object? error, {required bool isTransaction}) => switch (error) {
  null => 'success',
  UnknownCommitException() => 'UnknownCommit',
  UnknownWriteException() => 'UnknownWrite',
  StateError(:final message) when message.contains('ended the transaction') =>
    'ended',
  OperationCancelledException() => 'cancelled',
  _ when isTransaction => 'aborted',
  DatabaseUnreachableException() => 'unreachable',
  QueryException(previous: pg.ServerException(code: '57014')) => 'stopped',
  QueryException(previous: pg.ServerException()) => 'error',
  QueryException() => 'NotCancelled',
  _ => 'something else: $error',
};

typedef _Run = ({
  Map<String, Object> start,
  List<List<Object?>> run,
  (String, String) told,
  (int, int) saved,
});

Future<_Run> _play(
  String url,
  _Story story, {
  Blind? blind,
  FutureOr<void> Function(FaultyProxy proxy)? break_,
}) async {
  final stage = await _Stage.open(url, blind: blind);
  try {
    final recorder = stage.recorder;
    await stage.prepare();
    if (story.isWarm) {
      for (var i = 0; i < 4; i++) {
        await stage.write('nobody');
      }
      expect(recorder.keepsWrite, isTrue);
    }
    await stage.sql("INSERT INTO trace_script VALUES ('${story.act}')");
    await story.arrange?.call(stage);
    await break_?.call(stage.proxy);

    final body = story.body;
    recorder
      ..isTransaction = body != null
      ..begin();
    Object? error;
    Future<void> caller(Future<void> Function() work) async {
      error = null;
      try {
        await work();
      } on Object catch (caught) {
        error = caught;
      }
    }

    final playing = story.play?.call(stage) ?? Future<void>.value();
    await caller(
      () => body == null
          ? story.ask?.call(stage) ?? stage.write('A')
          : stage.transaction(() => body(stage), attempts: 2),
    );
    final a = _word(error, isTransaction: body != null);
    printOnFailure('A: $error');
    recorder.note(['told', 'A', a]);
    if (story.leaves case final step?) {
      recorder.note([step]);
    }
    recorder.who = 'B';
    await caller(() => stage.write('B'));
    final b = _word(error, isTransaction: false);
    printOnFailure('B: $error');
    recorder.note(['told', 'B', b]);
    await playing;
    await stage.rests();
    var saved = await stage.saved();
    if (story.savepoint) {
      // Its row may be undone and the transaction saved.
      saved = (await stage.hasCommitted() ? 1 : 0, saved.$2);
    }
    recorder.note(['saved', saved.$1, saved.$2]);
    return (
      start: {
        'Job': body == null ? 'Write' : 'Tx',
        'Savepoint': story.savepoint,
        'KeptAtFirst': story.isWarm ? 'good' : 'none',
      },
      run: [...recorder.run],
      told: (a, b),
      saved: saved,
    );
  } finally {
    await stage.close();
  }
}

Future<void> _insert(_Stage stage) => stage.write('A');

/// A body that goes on after an error of the database.
Future<void> _caught(Future<void> Function() work) async {
  try {
    await work();
  } on QueryException catch (_) {}
}

final Map<String, _Story> _stories = {
  'kept': const _Story(
    'a kept write goes with its front, and B has the same connection',
    told: ('success', 'success'),
    saved: (1, 1),
    steps: ['send A Write kept true', 'read front', 'send B Write kept true'],
  ),
  'front': _Story(
    'the front is refused: the write is sent again without it, once',
    arrange: (s) => s.sql('REVOKE EXECUTE ON $_setConfig FROM PUBLIC'),
    told: ('success', 'success'),
    saved: (1, 1),
    steps: [
      'send A Write kept',
      'read error',
      'read Z',
      'send A Write off',
      'send B Write off true',
    ],
  ),
  'stale': _Story(
    'the table has changed: the kept write is refused and prepared again',
    arrange: (s) async {
      await s.sql('ALTER TABLE $tracedTable ALTER COLUMN id TYPE bigint');
      s.recorder.begin();
      s.recorder.note(['alter']);
    },
    told: ('success', 'success'),
    saved: (1, 1),
    steps: ['alter', 'send A Write', 'read 42', 'read Z', 'send A Write off'],
  ),
  'forgotten': const _Story(
    'a function has the server forget what it keeps: the front is prepared '
    'again, and then the write',
    act: 'forget',
    leaves: 'alter',
    told: ('success', 'success'),
    saved: (1, 1),
    steps: [
      'told A success',
      'send B Write kept true',
      'read 26000',
      'read Z',
      'send B Write new true',
      'read front',
      'read 26000',
      'read Z',
      'send B Write off false',
      'told B success',
    ],
  ),
  'forgets-always': _Story(
    'something in between never knows the front: it is prepared again once, and '
    'then the write goes without',
    arrange: (s) async => s.proxy.faults['Write'] = Fault.forget,
    told: ('success', 'success'),
    saved: (1, 1),
    steps: [
      'send A Write kept true',
      'read 26000',
      'send A Write new true',
      'read 26000',
      'send A Write off true',
      'told A success',
      'send B Write off true',
    ],
  ),
  'not-sent-again': _Story(
    'the front is refused, and the connection ends before the write can go '
    'without it',
    arrange: (s) async {
      s.proxy.faults['Write'] = Fault.loseReady;
      await s.sql('REVOKE EXECUTE ON $_setConfig FROM PUBLIC');
    },
    told: ('unreachable', 'success'),
    saved: (0, 1),
    steps: ['send A Write', 'read error', 'end', 'told A unreachable'],
  ),
  'not-sent-again-waited': _Story(
    'the same of a write that had to wait for the connection',
    arrange: (s) async {
      s.proxy.faults['Write'] = Fault.loseReady;
      await s.sql('REVOKE EXECUTE ON $_setConfig FROM PUBLIC');
    },
    ask: (s) async {
      final before = s.statement('SELECT pg_sleep(0.05)');
      await s.write('A').whenComplete(() => before);
    },
    told: ('unreachable', 'success'),
    saved: (0, 1),
    steps: ['send A Write', 'read error', 'end', 'told A unreachable'],
  ),
  'pooler': _Story(
    'a pooler has lost the server behind the write, and says so',
    arrange: (s) async => s.proxy.faults['Write'] = Fault.crash,
    told: ('UnknownWrite', 'success'),
    saved: (1, 1),
    steps: ['send A Write', 'read P', 'told A UnknownWrite', 'saved 1 1'],
  ),
  'pooler-commit': _Story(
    'a pooler has lost the server behind the COMMIT, and says so',
    arrange: (s) async => s.proxy.faults['Commit'] = Fault.crash,
    body: _insert,
    told: ('UnknownCommit', 'success'),
    saved: (1, 1),
    steps: ['send A Commit', 'read P', 'told A UnknownCommit', 'saved 1 1'],
  ),
  'undefined': const _Story(
    'a function that the write calls misses a table: it is not sent again',
    act: 'undefined',
    told: ('error', 'success'),
    saved: (0, 1),
    steps: ['read bound', 'read 42', 'read Z', 'told A error'],
  ),
  'lost-answer': _Story(
    'the write is saved and its answer lost',
    arrange: (s) async => s.proxy.faults['Write'] = Fault.loseAnswer,
    told: ('UnknownWrite', 'success'),
    saved: (1, 1),
    steps: ['send A Write', 'end', 'told A UnknownWrite', 'saved 1 1'],
  ),
  'lost-request': _Story(
    'the connection ends before the server has the write',
    arrange: (s) async => s.proxy.faults['Write'] = Fault.loseRequest,
    told: ('UnknownWrite', 'success'),
    saved: (0, 1),
    steps: ['send A Write', 'end', 'told A UnknownWrite', 'saved 0 1'],
  ),
  'terminated': _Story(
    'the server ends the session in the middle of the write, and says so',
    act: 'slow',
    play: (s) async {
      await s.waits();
      await s.terminate();
    },
    told: ('unreachable', 'success'),
    saved: (0, 1),
    steps: ['read bound', 'read F', 'told A unreachable'],
  ),
  'late-refusal': const _Story(
    'the write has its tag and is refused at the end, by a deferred constraint',
    act: 'late refuse',
    told: ('error', 'success'),
    saved: (0, 1),
    steps: ['read ok', 'read error', 'read Z', 'told A error'],
  ),
  'terminated-late': _Story(
    'the server ends the session after the tag, before anything is saved',
    act: 'late slow',
    play: (s) async {
      await s.waits();
      await s.terminate();
    },
    told: ('UnknownWrite', 'success'),
    saved: (0, 1),
    steps: ['read ok', 'read F', 'told A UnknownWrite'],
  ),
  'cancelled': const _Story(
    'the time of the write is up, the cancel stops it, and B goes on there',
    act: 'slow',
    told: ('stopped', 'success'),
    saved: (0, 1),
    // The server may close the cancel's connection before it says 57014.
    steps: ['cancel', 'handed', 'read 57014', 'told A stopped'],
  ),
  'late-cancel': _Story(
    'the cancel is late: the write has its answer, and B a connection that the '
    'cancel cannot hit',
    act: 'wait',
    arrange: (s) async {
      s.proxy.cancels = CancelWay.hold;
      await s.lock();
    },
    play: (s) async {
      await s.proxy.cancelCame;
      await s.unlock();
      await s.comesTo('send B');
      s.proxy.release();
    },
    told: ('success', 'success'),
    saved: (1, 1),
    steps: [
      'cancel',
      'read ok',
      'told A success',
      'send B Write off false false false true',
      'handed',
    ],
  ),
  'both-stop': _Story(
    'the server stops the write by itself while the cancel is on its way: '
    'nothing is sent before that has been passed on',
    act: 'slow',
    isWarm: false,
    arrange: (s) async {
      s.proxy.cancels = CancelWay.hold;
      await s.sql("ALTER ROLE $_role SET statement_timeout = '500ms'");
    },
    play: (s) async {
      await s.comesTo('read Z');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      s.proxy.release();
    },
    told: ('stopped', 'success'),
    saved: (0, 1),
    steps: [
      'cancel',
      'read timeout',
      'read Z',
      'handed',
      'cancelEnd',
      'told A stopped',
      'send B Write off false false false false',
    ],
  ),
  'server-timeout': _Story(
    'the statement_timeout of the server stops the write',
    act: 'slow',
    isWarm: false,
    arrange: (s) => s.sql("ALTER ROLE $_role SET statement_timeout = '100ms'"),
    told: ('stopped', 'success'),
    saved: (0, 1),
    steps: ['read timeout', 'read Z', 'told A stopped'],
  ),
  'set': _Story(
    'the write changes the session, which is put back for B',
    isWarm: false,
    arrange: (s) async {
      s.recorder
        ..begin()
        ..note(['set']);
    },
    ask: (s) => s.writeAndSet(),
    told: ('success', 'success'),
    saved: (1, 1),
    steps: ['set', 'send A Write', 'told A success', 'reset', 'send B Write'],
  ),
  'gone': _Story(
    'the caller is gone before the write is sent',
    arrange: (s) async {
      s.recorder
        ..begin()
        ..note(['gone']);
    },
    ask: (s) => (CancellationToken()..cancel()).run(() => s.write('A')),
    told: ('cancelled', 'success'),
    saved: (0, 1),
    steps: ['gone', 'told A cancelled', 'send B Write'],
  ),
  'commit': const _Story(
    'a transaction: BEGIN goes with its first statement',
    body: _insert,
    told: ('success', 'success'),
    saved: (1, 1),
    steps: ['send A Work off true true', 'send A Commit', 'read COMMIT'],
  ),
  'savepoint': _Story(
    'a savepoint is undone, and the rest is committed',
    act: 'refuse',
    savepoint: true,
    body: (s) => _caught(() => s.transaction(() => s.write('A'))),
    told: ('success', 'success'),
    saved: (1, 1),
    steps: [
      'send A Work off true true true',
      'read error',
      'send A Undo',
      'send A Commit',
      'read COMMIT',
    ],
  ),
  'poisoned': _Story(
    'the body catches the error of its statement: there is no COMMIT',
    act: 'refuse',
    body: (s) => _caught(() => s.write('A')),
    told: ('aborted', 'success'),
    saved: (0, 1),
    steps: ['send A Work', 'read error', 'send A Rollback', 'told A aborted'],
  ),
  'cancelled-in-transaction': const _Story(
    'the cancel stops a statement of the transaction, which is rolled back',
    act: 'slow',
    body: _insert,
    told: ('aborted', 'success'),
    saved: (0, 1),
    steps: ['cancel', 'read 57014', 'send A Rollback'],
  ),
  'cancel-hangs': _Story(
    'nobody says that the cancel was passed on: nothing is sent after it, and '
    'the connection ends',
    act: 'slow',
    savepoint: true,
    arrange: (s) async => s.proxy.cancels = CancelWay.holdEnd,
    body: (s) => _caught(() => s.transaction(() => s.write('A'))),
    told: ('aborted', 'success'),
    saved: (0, 1),
    steps: ['cancel', 'read 57014', 'read Z', 'shut', 'told A aborted'],
  ),
  'lost-commit': _Story(
    'the transaction is committed and the answer lost',
    arrange: (s) async => s.proxy.faults['Commit'] = Fault.loseAnswer,
    body: _insert,
    told: ('UnknownCommit', 'success'),
    saved: (1, 1),
    steps: ['send A Commit', 'end', 'told A UnknownCommit', 'saved 1 1'],
  ),
  'lost-commit-request': _Story(
    'the connection ends before the server has the COMMIT',
    arrange: (s) async => s.proxy.faults['Commit'] = Fault.loseRequest,
    body: _insert,
    told: ('UnknownCommit', 'success'),
    saved: (0, 1),
    steps: ['send A Commit', 'end', 'told A UnknownCommit', 'saved 0 1'],
  ),
  'commit-refused': const _Story(
    'a deferred constraint refuses the COMMIT',
    act: 'late refuse',
    body: _insert,
    told: ('aborted', 'success'),
    saved: (0, 1),
    steps: ['send A Commit', 'read error', 'told A aborted'],
  ),
  'deadlock': const _Story(
    'the transaction is refused with 40P01, and its body runs again',
    act: 'deadlock once',
    body: _insert,
    told: ('success', 'success'),
    saved: (1, 1),
    steps: ['read 40P01', 'send A Rollback', 'send A Work', 'send A Commit'],
  ),
  'own-commit': _Story(
    'the body sends COMMIT itself',
    body: (s) async {
      await s.write('A');
      await s.statement('COMMIT WORK');
    },
    told: ('success', 'success'),
    saved: (1, 1),
    steps: ['send A OwnCommit', 'read COMMIT', 'told A success'],
  ),
  'own-rollback': _Story(
    'the body sends ROLLBACK itself, and returns',
    body: (s) async {
      await s.write('A');
      await s.statement('ROLLBACK WORK');
    },
    told: ('ended', 'success'),
    saved: (0, 1),
    steps: ['send A OwnRollback', 'read ROLLBACK', 'told A ended'],
  ),
  'own-commit-of-nothing': _Story(
    'the body sends COMMIT itself after an error: the server answers ROLLBACK',
    act: 'refuse',
    body: (s) async {
      await _caught(() => s.write('A'));
      await s.statement('COMMIT WORK');
    },
    told: ('ended', 'success'),
    saved: (0, 1),
    steps: ['send A OwnCommit', 'read ROLLBACK', 'told A ended'],
  ),
  'lost-own-commit': _Story(
    'the answer to the COMMIT of the body is lost',
    arrange: (s) async => s.proxy.faults['OwnCommit'] = Fault.loseAnswer,
    body: (s) async {
      await s.write('A');
      await s.statement('COMMIT WORK');
    },
    told: ('UnknownWrite', 'success'),
    saved: (1, 1),
    steps: ['send A OwnCommit', 'end', 'told A UnknownWrite'],
  ),
};

/// Reads that share a connection, and the next to use it.
final class _Shared {
  const _Shared(this.what, {required this.steps, this.arrange, this.play});
  final String what;
  final List<String> steps;
  final Future<void> Function(_Stage stage)? arrange;
  final Future<void> Function(_Stage stage)? play;
}

final Map<String, _Shared> _sharedStories = {
  'shared': const _Shared(
    'three reads go over one connection, and the next has it after them',
    steps: ['send [1, 2, 3]', 'read 1 rows', 'read 3 rows', 'send [0]'],
  ),
  'held-up': _Shared(
    'a read is slow: it is cancelled for the one behind it, and runs again',
    arrange: (s) => s.lock(2),
    steps: [
      'send [1, 2, 3]',
      'cancel',
      'read 2 57014',
      'read 3 rows',
      'send [2]',
      'read 2 rows',
      'closed',
    ],
  ),
  'neighbour': _Shared(
    'that cancel is late and hits the one behind: it runs again, and its '
    'caller hears nothing of it',
    arrange: (s) async {
      s.proxy.cancels = CancelWay.hold;
      await s.lock(2);
      await s.lock(3);
    },
    play: (s) async {
      await s.proxy.cancelCame;
      await s.unlock(2);
      await s.comesTo('read 2 rows');
      await s.waits();
      s.proxy.release();
    },
    steps: [
      'cancel',
      'read 2 rows',
      'handed',
      'read 3 57014',
      'send [3]',
      'read 3 rows',
      'closed',
      'told 3 rows',
    ],
  ),
};

Future<List<List<Object?>>> _playShared(
  String url,
  _Shared story, {
  FutureOr<void> Function(FaultyProxy proxy)? break_,
}) async {
  final stage = await _Stage.open(url, shared: 8);
  try {
    final recorder = stage.recorder..isShared = true;
    await stage.prepare();
    // Known as short, on both connections, and prepared there.
    for (var i = 0; i < 4; i++) {
      await Future.wait([stage.read(8), stage.read(9)]);
    }
    await story.arrange?.call(stage);
    await break_?.call(stage.proxy);
    recorder.begin();
    final playing = story.play?.call(stage) ?? Future<void>.value();
    Future<void> read(int number) async {
      var word = 'rows';
      try {
        await stage.read(number);
      } on QueryException catch (error) {
        printOnFailure('$number: $error');
        word = switch (error.previous) {
          pg.ServerException(:final code?) => code,
          TimeoutException() => 'timeout',
          _ => 'unreachable',
        };
      }
      recorder.note(['told', number, word]);
    }

    // One after the other to each connection, as the pool deals them out.
    await Future.wait([
      read(1), stage.read(8), read(2), stage.read(9), read(3), //
    ]);
    // Of the two, one gets the connection that the reads have shared, unless
    // that is closed.
    await Future.wait([
      for (var i = 0; i < 2; i++) stage.transaction(() => stage.write('0')),
    ]);
    await playing;
    return [...recorder.run];
  } finally {
    await stage.close();
  }
}

void main() {
  final shared = Platform.environment['DARAVEL_TEST_PG'];
  var missing = '';
  final model = PgModel.find(missing: (what) => missing = what);
  if (shared == null || shared.isEmpty || model == null) {
    test(
      'recorded runs of the PostgreSQL client (skipped: '
      '${shared == null || shared.isEmpty ? 'DARAVEL_TEST_PG not set' : missing})',
      () => fail('It cannot run here.'),
      skip: true,
    );
    return;
  }
  late final String url;
  setUpAll(() async {
    Future<void> admin(String sql) async {
      final db = postgresFromUrl(shared);
      try {
        await db.unprepared(sql);
      } finally {
        await db.closeAll();
      }
    }

    await admin('''
DO \$\$ BEGIN CREATE ROLE $_role LOGIN PASSWORD 'secret';
EXCEPTION WHEN duplicate_object THEN NULL; END \$\$''');
    addTearDown(() => admin('DROP ROLE $_role'));
    url = await ownPostgresDatabase(shared, 'traces');
  });

  Matcher has(List<String> steps) => predicate<List<List<Object?>>>((run) {
    var at = 0;
    for (final step in run.map(_told)) {
      if (at < steps.length && step.startsWith(steps[at])) {
        at++;
      }
    }
    return at == steps.length;
  }, 'has, in this order: $steps');

  Future<String?> refused(
    String module,
    Map<String, Object> start,
    List<List<Object?>> run,
  ) async {
    printOnFailure('$start\n${run.map(_told).join('\n')}');
    final at = await model.refuses(module, start, run);
    return at == null ? null : _told(run[at - 1]);
  }

  group('A run is one of the model:', () {
    for (final MapEntry(key: name, value: story) in _stories.entries) {
      test('$name: ${story.what}', () async {
        final (:start, :run, :told, :saved) = await _play(url, story);
        expect(await refused('Recovery', start, run), isNull);
        expect(told, story.told);
        expect(saved, story.saved);
        expect(run, has(story.steps));
      });
    }
    for (final MapEntry(key: name, value: story) in _sharedStories.entries) {
      test('$name: ${story.what}', () async {
        final run = await _playShared(url, story);
        expect(await refused('Reads', const {}, run), isNull);
        expect(run, has(story.steps));
      });
    }
  });

  group('Without a guard it is none:', () {
    for (final (what, name, break_, step)
        in <(String, String, void Function(FaultyProxy proxy), String)>[
          (
            'the end of the cancel comes before it is passed on',
            'late-cancel',
            (proxy) => proxy.cancels = CancelWay.early,
            'cancelEnd',
          ),
          (
            'the server gets a write twice',
            'kept',
            (proxy) => proxy.faults['Write'] = Fault.twice,
            'saved 2 1',
          ),
          (
            'the tag says COMMIT where the server said ROLLBACK',
            'own-commit-of-nothing',
            (proxy) => proxy.faults['OwnCommit'] = Fault.tag,
            'read COMMIT',
          ),
          (
            'the error after the tag is left out',
            'late-refusal',
            (proxy) => proxy.faults['Write'] = Fault.hideError,
            'saved 0 1',
          ),
        ]) {
      test('proxy: $what', () async {
        final (:start, :run, told: _, saved: _) = await _play(
          url,
          _stories[name]!,
          break_: break_,
        );
        expect(await refused('Recovery', start, run), step);
      });
    }
    test(
      'proxy: the end of a cancel for others comes before it is passed on',
      () async {
        final run = await _playShared(
          url,
          _sharedStories['neighbour']!,
          break_: (proxy) => proxy.cancels = CancelWay.early,
        );
        expect(await refused('Reads', const {}, run), 'cancelEnd');
      },
    );

    for (final (blind, name, step) in [
      (Blind.tag, 'own-rollback', 'told A success'),
      (Blind.poison, 'poisoned', 'send A Commit off false false false false'),
      (Blind.uncertain, 'lost-answer', 'told A unreachable'),
      (Blind.detach, 'lost-commit', 'send A Work'),
      (Blind.bound, 'kept', 'send A Write'),
      (Blind.channel, 'both-stop', 'told A stopped'),
    ]) {
      test('client: ${blind.name}, in $name', () async {
        final (:start, :run, told: _, saved: _) = await _play(
          url,
          _stories[name]!,
          blind: blind,
        );
        expect(await refused('Recovery', start, run), startsWith(step));
      });
    }
  });

  // What no proxy can make the client do.
  group('A history that nobody recorded:', () {
    List<Object?> step(String words) => [
      for (final word in words.split(' '))
        switch (word) {
          'true' => true,
          'false' => false,
          _ => word,
        },
    ];
    const write = 'send A Write kept true false false false';
    const work = 'send A Work off true true false false';
    for (final (what, isWrite, steps) in [
      (
        'a write that has begun is sent again',
        true,
        [write, 'read front', 'read bound', 'read 42', 'read Z', write],
      ),
      (
        'the front is prepared again without end',
        true,
        [
          write, 'read 26000', 'read Z', //
          'send A Write new true false false false', 'read 26000', 'read Z',
          'send A Write new true false false false',
        ],
      ),
      (
        'a doubt is told of a write that was refused and not sent again',
        true,
        [write, 'read error', 'end', 'told A UnknownWrite'],
      ),
      (
        'success is told of a connection that ended',
        true,
        [write, 'read front', 'read bound', 'read ok', 'end', 'told A success'],
      ),
      (
        'B gets the connection of A, whose cancel was sent and not needed',
        true,
        [
          write, 'cancel', 'read front', 'read bound', 'read ok', 'read Z', //
          'handed', 'cancelEnd', 'told A success',
          'send B Write kept true false false false',
        ],
      ),
      (
        'COMMIT is sent for a transaction that has failed',
        false,
        [
          work, 'read front', 'read bound', 'read error', 'read Z', //
          'send A Commit off false false false false',
        ],
      ),
      (
        'a body goes on after its own COMMIT',
        false,
        [
          work, 'read front', 'read bound', 'read ok', 'read Z', //
          'send A OwnCommit off false false false false',
          'read bound', 'read COMMIT', 'read Z',
          'send A Work off true false false false',
        ],
      ),
      (
        'the transaction runs again when its COMMIT was lost',
        false,
        [
          work, 'read front', 'read bound', 'read ok', 'read Z', //
          'send A Commit off false false false false', 'end',
          'send A Work off false true false true',
        ],
      ),
    ]) {
      test(what, () async {
        expect(
          await refused(
            'Recovery',
            {
              'Job': isWrite ? 'Write' : 'Tx',
              'Savepoint': false,
              'KeptAtFirst': 'good',
            },
            [for (final words in steps) step(words)],
          ),
          steps.last,
        );
      });
    }
    for (final (what, steps) in <(String, List<List<Object?>>)>[
      (
        'a read is told of the cancel for another',
        [
          [
            'send',
            [1, 2],
          ],
          ['cancel'],
          ['handed'],
          ['read', 1, '57014'], //
          ['told', 1, '57014'],
        ],
      ),
      (
        'a read that was stopped runs again before those behind it are done',
        [
          [
            'send',
            [1, 2],
          ],
          ['cancel'],
          ['handed'],
          ['read', 1, '57014'], //
          ['cancelEnd'],
          [
            'send',
            [1],
          ],
        ],
      ),
      (
        'the next user gets a connection on which others were cancelled',
        [
          [
            'send',
            [1, 2],
          ],
          ['cancel'],
          ['handed'],
          ['read', 1, 'rows'], //
          ['cancelEnd'], ['read', 2, 'rows'], ['told', 1, 'rows'],
          ['told', 2, 'rows'],
          [
            'send',
            [0],
          ],
        ],
      ),
    ]) {
      test(what, () async {
        expect(await refused('Reads', const {}, steps), _told(steps.last));
      });
    }
  });
}

String _told(List<Object?> step) => step.join(' ');
