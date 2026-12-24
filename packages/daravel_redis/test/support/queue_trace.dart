import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';

/// A guard taken out of a script of [RedisQueue]: [from], which is in the
/// script named [script] once, becomes [to] on its way to the server.
typedef Fault = ({String script, String from, String to});

/// What only the script of this name has in its source.
const Map<String, List<String>> _scripts = {
  'push': ["'payload', ARGV[2], 'attempts', '0'"],
  'pop': ["redis.call('LPOP', KEYS[1])", "redis.call('XAUTOCLAIM'"],
  'touch': ["'JUSTID'"],
  'release': ["'available_at', ARGV[2]"],
  'delete': ["redis.call('LREM', KEYS[1], 1, ARGV[1])"],
  'state': ["'ended'"],
  'reclaim': ["if ARGV[4] ~= '' then"],
};

/// A command that does not go on (or its reply) until the story says so.
final class Hold {
  Hold._(this._script, this._reply);

  final String _script;
  final bool _reply;
  final Completer<void> _there = Completer();
  final Completer<void> _open = Completer();

  /// It is there and waits.
  Future<void> get there => _there.future;

  /// Lets it go on.
  void go() => _open.complete();
}

/// The way of one process to Redis. Every script of the queue goes on wrapped
/// in one that appends what it returned to the list [log], so the server
/// itself puts the steps of all processes in their order. The driver and the
/// server know nothing of it: the driver sends a script by its hash, is told
/// that nobody knows it, and sends the source.
final class TracingProxy {
  TracingProxy._(this.who, this.log, this._listener, this._redis, this._fault);

  /// Listens for the process [who] before the server at [url].
  static Future<TracingProxy> start(
    String url,
    String who,
    String log, {
    Fault? fault,
  }) async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = TracingProxy._(who, log, listener, Uri.parse(url), fault);
    listener.listen((client) => unawaited(proxy._serve(client)));
    return proxy;
  }

  /// The process, as the trace names it.
  final String who;

  /// The key of the list.
  final String log;

  final ServerSocket _listener;
  final Uri _redis;
  final Fault? _fault;
  final List<Socket> _sockets = [];
  final List<Hold> _holds = [];
  final List<(String, bool)> _lost = [];
  final Map<String, String> _sources = {};
  bool _stopped = false;
  Future<void> _underWay = Future.value();

  /// The scripts sent to the server: name, arguments, and whether the reply
  /// was kept from the process.
  final Map<String, ({String script, List<String> args, bool lost})> calls = {};

  /// Scripts that are none of the queue's as this file knows them.
  final List<String> unknown = [];

  /// The address for the process.
  String get url =>
      _redis.replace(host: '127.0.0.1', port: _listener.port).toString();

  /// Holds the next [script], or with [reply] what it answered.
  Hold hold(String script, {bool reply = false}) {
    final hold = Hold._(script, reply);
    _holds.add(hold);
    return hold;
  }

  /// The connection ends when the next [script] has run, before its reply; or,
  /// when it never [ran], before it is sent. Said twice, that of the one after
  /// it too.
  void loseReply(String script, {bool ran = true}) => _lost.add((script, ran));

  /// Sends nothing on any more, once what is under way has been answered.
  Future<void> stop() {
    _stopped = true;
    return _underWay;
  }

  /// Ends the connections.
  Future<void> close() async {
    _stopped = true;
    await _listener.close();
    for (final socket in _sockets) {
      socket.destroy();
    }
  }

  Hold? _held(String script, {required bool reply}) {
    final at = _holds.indexWhere(
      (hold) => hold._script == script && hold._reply == reply,
    );
    return at < 0 ? null : _holds.removeAt(at);
  }

  Future<void> _serve(Socket client) async {
    final redis = await Socket.connect(_redis.host, _redis.port);
    _sockets.addAll([client, redis]);
    client.done.ignore();
    redis.done.ignore();

    // One command at a time, so the bytes that come are its reply.
    Completer<List<int>>? answer;
    final raw = BytesBuilder();
    final replies = RespDecoder((_) => answer!.complete(raw.takeBytes()));
    redis.listen(
      (data) {
        raw.add(data);
        replies.add(data);
      },
      onDone: client.destroy,
      onError: (Object _) {},
    );
    Future<List<int>> send(List<Object?> command) {
      answer = Completer();
      redis.add(encodeCommand(command));
      return answer!.future;
    }

    final commands = StreamController<List<String>>();
    final requests = RespDecoder(
      (value) => commands.add((value! as List).cast<String>()),
    );
    client.listen(
      requests.add,
      onDone: () {
        redis.destroy();
        unawaited(commands.close());
      },
      onError: (Object _) {},
    );
    await for (final command in commands.stream) {
      if (!await _pass(command, client, send)) {
        client.destroy();
        redis.destroy();
        return;
      }
    }
  }

  /// Sends [command] on and its reply back; false when the connection ends.
  Future<bool> _pass(
    List<String> command,
    Socket client,
    Future<List<int>> Function(List<Object?> command) send,
  ) async {
    final call = '$who${calls.length}';
    final String script;
    final String source;
    final int keys;
    switch (command) {
      case ['EVALSHA', final sha, ...] when !_sources.containsKey(sha):
        client.add(utf8.encode('-NOSCRIPT No matching script.\r\n'));
        return true;
      case ['EVALSHA' || 'EVAL', final given, final count, ...]:
        final original = _sources[given] ?? given;
        _sources[RedisScript(original).sha] = original;
        final names = [
          for (final MapEntry(key: name, value: marks) in _scripts.entries)
            if (marks.any(original.contains)) name,
        ];
        if (names.length != 1) {
          unknown.add(original);
          client.add(await send(['EVAL', original, ...command.skip(2)]));
          return true;
        }
        script = names.single;
        source = _faulty(script, original);
        keys = int.parse(count);
      case ['HMGET', final key, 'attempts', 'reservation']:
        script = 'owns';
        source =
            "return redis.call('HMGET', KEYS[1], 'attempts', 'reservation')";
        keys = 1;
        command = ['EVAL', source, '1', key, key];
      default:
        client.add(await send(command));
        return true;
    }

    if (_held(script, reply: false) case final hold?) {
      hold._there.complete();
      await hold._open.future;
    }
    if (_stopped) {
      return Completer<bool>().future; // The process is dead or dies.
    }
    final at = _lost.indexWhere((next) => next.$1 == script);
    final lost = at >= 0;
    if (lost && !_lost.removeAt(at).$2) {
      await send([
        'RPUSH', log, //
        jsonEncode({
          'who': who,
          'step': ['unsent', script],
        }),
      ]);
      return false;
    }
    calls[call] = (script: script, args: command.sublist(3 + keys), lost: lost);
    final sent = send([
      'EVAL',
      // Its own function: whichever `return` it takes, what it says is kept.
      'local function script()\n$source\nend\n'
          'local result = script()\n'
          "redis.call('RPUSH', '$log', cjson.encode({'$call', result}))\n"
          'return result',
      ...command.skip(2),
    ]);
    _underWay = sent;
    final reply = await sent;
    if (_held(script, reply: true) case final hold?) {
      hold._there.complete();
      await hold._open.future;
    }
    if (lost) {
      return false;
    }
    client.add(reply);
    return true;
  }

  String _faulty(String script, String source) {
    final fault = _fault;
    if (fault == null || fault.script != script) {
      return source;
    }
    if (fault.from.allMatches(source).length != 1) {
      throw StateError('Not once in $script: ${fault.from}');
    }
    return source.replaceFirst(fault.from, fault.to);
  }
}

/// SQLite that appends each step on `failed_jobs`, once it is done, to the
/// list the scripts append to.
final class TracingSqlite implements DatabaseDriver, QueryErrors {
  /// [append] writes one step.
  TracingSqlite(this._inner, this.append);

  final SqliteDriver _inner;

  /// Writes a step of this process.
  final Future<void> Function(List<Object?> step) append;

  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) async {
    _TracingExecutor? executor;
    try {
      final result = await _inner.transaction(
        (tx) => body(executor = _TracingExecutor(tx, this)),
      );
      if (executor?.used ?? false) {
        await append(['commit']);
      }
      return result;
    } on Object {
      if (executor?.used ?? false) {
        await append(['rollback']);
      }
      rethrow;
    }
  }

  late final _TracingExecutor _alone = _TracingExecutor(_inner, this);

  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _alone.select(sql, bindings);
  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _alone.execute(sql, bindings);
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _alone.insertGetId(sql, bindings);

  @override
  bool isUniqueConstraintError(Object error) =>
      _inner.isUniqueConstraintError(error);
  @override
  SqlDialect get dialect => _inner.dialect;
  @override
  String get name => _inner.name;
  @override
  bool get isConnected => _inner.isConnected;
  @override
  Future<void> connect() => _inner.connect();
  @override
  Future<void> close() => _inner.close();
}

final class _TracingExecutor implements QueryExecutor {
  _TracingExecutor(this._inner, this._driver);

  final QueryExecutor _inner;
  final TracingSqlite _driver;

  /// Whether it touched `failed_jobs`.
  bool used = false;

  static final RegExp _rows = RegExp(
    r'^\s*(select|insert|update|delete)\b.*\bfailed_jobs\b',
    caseSensitive: false,
    dotAll: true,
  );

  /// Runs a statement and writes down which it was and [what] it did; an
  /// insert that a record refused did 0.
  Future<T> _step<T>(
    String sql,
    Future<T> Function() run,
    List<Object?> Function(T result) what,
  ) async {
    final verb = _rows.firstMatch(sql)?[1]!.toLowerCase();
    if (verb == null) {
      return run();
    }
    used = true;
    final name = identical(this, _driver._alone)
        ? verb
        : '$verb in transaction';
    final T result;
    try {
      result = await run();
    } on Object catch (error) {
      if (_driver.isUniqueConstraintError(error)) {
        await _driver.append([name, 0]);
      }
      rethrow;
    }
    await _driver.append([name, ...what(result)]);
    return result;
  }

  @override
  SqlDialect get dialect => _inner.dialect;

  // Inserts too, which return the id.
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _step(
    sql,
    () => _inner.select(sql, bindings),
    (rows) => [rows.isEmpty ? 0 : '${rows.first['id']}'],
  );

  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _step(
    sql,
    () => _inner.execute(sql, bindings),
    (count) => ['${bindings.firstOrNull}', count],
  );

  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _step(sql, () => _inner.insertGetId(sql, bindings), (id) => ['$id']);
}

/// The history in [entries], as the server has them in its list, in the words
/// of `test_models/queue/QueueTrace.tla`: the workers A and B, which fail a
/// job for good after [tries], and everybody else as `R`. Throws a
/// [StateError] when it is not whole: then it says nothing about the queue.
List<List<Object?>> projected(
  List<String> entries,
  List<TracingProxy> proxies, {
  required Map<String, int> tries,
}) {
  final calls = {for (final proxy in proxies) ...proxy.calls};
  Never broken(String why) =>
      throw StateError('No whole record: $why\n${entries.join('\n')}');
  for (final proxy in proxies) {
    if (proxy.unknown.isNotEmpty) {
      broken('a script nobody knows: ${proxy.unknown.first}');
    }
  }
  final trace = <List<Object?>>[
    ['run', tries['A'], tries['B'], const <String>[]],
  ];
  final has = <String, (int, String)>{}; // The delivery a worker works on.
  Object? uuid;
  Object? retried;
  var refused = false; // The push of the retry was, which rolls it back.
  Object? replaced;
  Object? inserted;

  for (final entry in entries) {
    final decoded = jsonDecode(entry) as Object;
    if (decoded case [final String call, final Object? result]) {
      final sent = calls.remove(call);
      if (sent == null) {
        broken('$call, which nobody sent');
      }
      final (:script, :args, :lost) = sent;
      final who = call[0];
      final (id, step) = switch (script) {
        'push' => (args[0], ['push', retried, result]),
        'pop' when result == false => (uuid, null),
        'pop' => (
          (result as List)[0],
          ['pop', who, result[2], args[3], lost ? 'lost' : 'ok'],
        ),
        'touch' => (
          args[1],
          ['touch', who, int.parse(args[2]), args[5], result],
        ),
        'release' => (
          args[0],
          [
            'release', who, int.parse(args[5]), args[6], //
            int.parse(args[1]) > int.parse(args[2]) ? 'delayed' : 'ready',
            result,
          ],
        ),
        'delete' => (
          args[0],
          [
            lost ? 'lostDelete' : 'delete',
            who,
            int.parse(args[1]),
            args[2],
            result,
          ],
        ),
        'state' => (
          args[0],
          ['state', who, int.parse(args[1]), args[4], result],
        ),
        'reclaim' => (
          args[0],
          ['reclaim', int.parse(args[3]), args[4], result],
        ),
        // The comparison of RedisQueue.owns. One that says something else
        // shows in what the worker does next.
        _ => (
          args[0].split(':').last,
          [
            'owns', who, has[who]!.$1, has[who]!.$2, //
            '$result' == '[${has[who]!.$1}, ${has[who]!.$2}]' ? 1 : 0,
          ],
        ),
      };
      if (lost && !const ['pop', 'push', 'delete'].contains(script)) {
        broken('the model has no lost reply of $script');
      }
      if (uuid == null) {
        // The model begins with a job that waits.
        if (script != 'push' || result != 1) {
          broken('it does not begin with a push');
        }
        uuid = id;
        continue;
      }
      if (id != uuid) {
        broken('$call is of another job');
      }
      if (step == null) {
        continue;
      }
      if (script == 'pop') {
        if (!lost) {
          has[who] = (step[2]! as int, step[3]! as String);
        }
      } else if (script == 'push') {
        refused = result == -1;
      }
      trace.add(step);
      continue;
    }

    final {'who': who as String, 'step': step as List} = decoded as Map;
    final what = step[0] as String;
    if (who == 'R') {
      switch (what) {
        case 'select':
          retried = step[1];
          trace.add(['find', retried]);
        case 'delete in transaction':
          trace.add(['forget', step[1], step[2]]);
          if (step[2] == 0) {
            retried = null; // The end of this retry, whatever it commits.
          }
        case 'commit' when retried == null:
          break;
        case 'commit':
          trace.add(['commit', retried]);
        case 'rollback' when refused:
          refused = false;
        case 'rollback':
          trace.add(['abort', retried]);
        case final other:
          broken('$other of a retry');
      }
      continue;
    }
    final (attempts, reservation) = has[who]!;
    List<Object?> worker(String action, [List<Object?> more = const []]) => [
      action, who, attempts, reservation, ...more, //
    ];
    switch (what) {
      case 'unsent' when step[1] == 'delete':
        trace.add(worker('lostDelete', [-1]));
      case 'crash':
        trace.add(worker('crash'));
      case 'announce':
        trace.add(worker('announce', [step[1]]));
      case 'insert':
        trace.add(worker('log', [step[1]]));
      case 'select':
        trace.add(worker('earlier', [step[1]]));
      case 'delete':
        trace.add(worker('takeBack', [step[1], step[2]]));
      case 'delete in transaction':
        replaced = step[1];
      case 'insert in transaction':
        inserted = step[1];
      case 'commit' when replaced != null && inserted != null:
        trace.add(worker('replace', [replaced, inserted]));
        replaced = inserted = null;
      case 'rollback' when replaced != null:
        trace.add(worker('replace', [replaced, 0]));
        replaced = inserted = null;
      case final other:
        broken('$other of a worker');
    }
  }
  if (calls.isNotEmpty) {
    broken('${calls.keys.join(', ')} left no trace');
  }
  return trace;
}

/// TLC on `test_models/queue`: whether a history is one of `Queue.tla`.
final class QueueModel {
  QueueModel._(this._jar);

  final String _jar;

  static const String _models = 'test_models/queue';

  /// Null, and [missing] says what, when something it needs is not there.
  /// `tla2tools.jar` is that of `TLA2TOOLS` or the one that
  /// `test_models/queue/check.sh` has loaded.
  static QueueModel? find({void Function(String what)? missing}) {
    final env = Platform.environment;
    final cache = env['XDG_CACHE_HOME'] ?? '${env['HOME']}/.cache';
    final jar = env['TLA2TOOLS'] ?? '$cache/daravel/tla2tools-v1.7.4.jar';
    try {
      if (!File('$_models/QueueTrace.tla').existsSync()) {
        missing?.call('$_models is not there');
      } else if (!File(jar).existsSync()) {
        missing?.call('no tla2tools.jar: TLA2TOOLS not set');
      } else if (Process.runSync('java', ['-version']).exitCode != 0) {
        missing?.call('java does not run');
      } else {
        return QueueModel._(File(jar).absolute.path);
      }
    } on ProcessException {
      missing?.call('no java');
    }
    return null;
  }

  /// The number of the first step of [trace] that the model cannot make after
  /// those before it, from 1 (its header is 0); null when it can make all.
  Future<int?> refuses(List<List<Object?>> trace) async {
    final dir = Directory.systemTemp.createTempSync('queue_trace_');
    try {
      for (final file in ['Queue.tla', 'QueueTrace.tla', 'QueueTrace.cfg']) {
        File('$_models/$file').copySync('${dir.path}/$file');
      }
      File('${dir.path}/TraceData.tla').writeAsStringSync(traceData(trace));
      final tlc = await Process.start('java', [
        '-Djava.io.tmpdir=${dir.path}', '-XX:+UseParallelGC', '-Xmx512m', //
        '-cp', _jar, 'tlc2.TLC', '-workers', '1',
        '-config', 'QueueTrace.cfg', 'QueueTrace.tla',
      ], workingDirectory: dir.path);
      final late = Timer(const Duration(seconds: 60), tlc.kill);
      final errors = tlc.stderr.transform(utf8.decoder).join();
      final out = await tlc.stdout.transform(utf8.decoder).join();
      final code = await tlc.exitCode;
      late.cancel();
      // How far it got in each state there is: a prefix of the history.
      final reached = {
        for (final line in RegExp(
          r'^<<"prefix", (\d+)>>\r?$',
          multiLine: true,
        ).allMatches(out))
          int.parse(line[1]!),
      };
      final steps = trace.length - 1;
      if (code != 0 ||
          !out.contains('Model checking completed. No error has been found.') ||
          reached.isEmpty ||
          reached.length > steps + 1 ||
          !reached.containsAll([for (var i = 0; i < reached.length; i++) i])) {
        throw StateError('TLC ended with $code:\n$out${await errors}');
      }
      return reached.length > steps ? null : reached.length;
    } finally {
      dir.deleteSync(recursive: true);
    }
  }
}

/// The module `TraceData` with [trace], whose reservations and rows become the
/// numbers they have in the model: the serial of a delivery, and that of the
/// delivery whose worker wrote the row.
String traceData(List<List<Object?>> trace) {
  final [_, a, b, blind as List] = trace.first;
  final deliveries = <Object?, int>{};
  final rows = <Object?, int>{};
  // Where a step has its reservation, a row there is, and a new one.
  const at = <String, (int?, int?, int?)>{
    'pop': (3, null, null),
    'touch': (3, null, null),
    'release': (3, null, null),
    'delete': (3, null, null),
    'lostDelete': (3, null, null),
    'state': (3, null, null),
    'owns': (3, null, null),
    'announce': (3, null, null),
    'crash': (3, null, null),
    'reclaim': (2, null, null),
    'log': (3, null, 4),
    'earlier': (3, 4, null),
    'replace': (3, 4, 5),
    'takeBack': (3, 4, null),
    'find': (null, 1, null),
    'forget': (null, 1, null),
    'push': (null, 1, null),
    'commit': (null, 1, null),
    'abort': (null, 1, null),
  };
  final steps = [
    for (final step in trace.skip(1))
      () {
        final (reservation, row, fresh) = at[step[0]]!;
        final args = [...step];
        if (reservation != null) {
          if (step[0] == 'pop') {
            deliveries[step[3]] ??= deliveries.length + 1;
          }
          // One that no pop gave is none that the model has.
          args[reservation] = deliveries[step[reservation]] ?? -1;
        }
        if (row != null && step[row] != 0) {
          args[row] = rows[step[row]] ?? -1;
        }
        if (fresh != null && step[fresh] != 0) {
          args[fresh] = rows.containsKey(step[fresh]) ? -1 : args[3];
          rows[step[fresh]] = args[fresh]! as int;
        }
        return '<<${args.map(jsonEncode).join(', ')}>>';
      }(),
  ];
  return '---- MODULE TraceData ----\n'
      'EXTENDS Integers\n'
      'Limits == [i \\in {"A","B"} |-> IF i = "A" THEN $a ELSE $b]\n'
      'Blind == {${blind.map(jsonEncode).join(', ')}}\n'
      'Trace == <<${steps.join(',\n')}>>\n'
      '====\n';
}
