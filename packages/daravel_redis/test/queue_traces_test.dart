@Tags(['integration'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

import 'support/queue_trace.dart';
import 'support/queue_trace_app.dart';

/// What happens to one job between two workers, `queue:retry` and the master
/// of `daravel_horizon`, and what is left of it.
final class _Story {
  const _Story(
    this.what, {
    required this.tries,
    required this.play,
    required this.steps,
    this.queued = 0,
    this.recorded = 0,
  });

  final String what;

  /// After how many attempts A and B fail the job.
  final (int, int) tries;
  final Future<void> Function(_Stage stage) play;

  /// The steps it is about, which have to be in its history in this order.
  final List<String> steps;

  /// How many jobs are in the queue at the end, and in `failed_jobs`.
  final int queued;
  final int recorded;
}

final class _Stage {
  _Stage(this.a, this.b, this._operator, this._way, this._append, this._job);

  final TracedWorker a;
  final TracedWorker b;
  final Application _operator;
  final TracingProxy _way;
  final Future<void> Function(String who, List<Object?> step) _append;
  final Object _job;

  Future<void> crash(TracedWorker worker) =>
      worker.crash((step) => _append(worker.proxy.who, step));

  /// What the master does with the job of a worker that is gone.
  Future<bool> reclaim((int, String) reserved) => _operator.run(
    () => (Queue.connection() as RedisQueue).reclaimReservation(
      'default',
      _job,
      attempts: reserved.$1,
      reservation: reserved.$2,
    ),
  );

  /// `queue:retry` of the job; whether it was queued. Without [answered] its
  /// push reaches Redis and the reply is lost.
  Future<bool> retry({bool answered = true}) => _operator.run(() async {
    if (!answered) {
      _way.loseReply('push');
    }
    return await Queue.manager.retryFailed(_job) != null;
  });
}

const Duration _retryAfter = Duration(milliseconds: 300);

/// B takes the job A has had for too long and fails it for good, a retry
/// queues it, and B has it again: its first attempt, as it was A's.
Future<void> _queuedAgain(_Stage stage) async {
  stage.b.work(Ending.givesUp, tries: 2);
  await stage.b.ended;
  expect(await stage.retry(), isTrue);
  stage.b.work(Ending.wait, tries: 2);
  await stage.b.reserved;
}

final Map<String, _Story> _stories = {
  'normal': _Story(
    'A asks for more time, puts the job back for later, and B does it',
    tries: (3, 3),
    play: (s) async {
      s.a.work(
        Ending.wait,
        tries: 3,
        backoff: const Duration(milliseconds: 200),
      );
      await s.a.extended;
      s.a.end(Ending.throws);
      await s.a.ended;
      s.b.work(Ending.done, tries: 3);
      await s.b.ended;
    },
    steps: ['pop A 1 ok', 'touch A 1 1', 'release A 1 delayed 1', 'pop B 2 ok'],
  ),
  'lost-pop': _Story(
    'Redis gives A the job, the answer is lost, and A gets it once more',
    tries: (2, 2),
    play: (s) async {
      s.a.proxy.loseReply('pop');
      s.a.work(Ending.done, tries: 2);
      await s.a.ended;
    },
    steps: ['pop A 1 lost', 'pop A 2 ok', 'delete A 2 1', 'announce A 2 ok'],
  ),
  'handback': _Story(
    'A dies at work, the master hands the job back, and B does it',
    tries: (2, 2),
    play: (s) async {
      s.a.work(Ending.wait, tries: 2);
      final reserved = await s.a.reserved;
      await s.crash(s.a);
      expect(await s.reclaim(reserved), isTrue);
      s.b.work(Ending.done, tries: 2);
      await s.b.ended;
    },
    steps: ['pop A 1 ok', 'crash A 1', 'reclaim 1 1', 'pop B 2 ok'],
  ),
  'lost-push': _Story(
    'a retry pushes the failed job, the answer is lost, and B does the job '
    'though its record is there still',
    tries: (1, 2),
    play: (s) async {
      s.a.work(Ending.givesUp, tries: 1);
      await s.a.ended;
      await expectLater(
        s.retry(answered: false),
        throwsA(isA<RedisConnectionException>()),
      );
      s.b.work(Ending.done, tries: 2);
      await s.b.ended;
    },
    steps: ['log A 1', 'delete A 1 1', 'push 1', 'abort', 'pop B 1 ok'],
    recorded: 1,
  ),
  'retry-fence': _Story(
    'A is held up until B has failed the job, a retry has queued it and B has '
    'it again, with as many attempts as A had',
    tries: (3, 2),
    play: (s) async {
      final touch = s.a.proxy.hold('touch');
      s.a.work(Ending.wait, tries: 3);
      await touch.there;
      await _queuedAgain(s);
      touch.go();
      s.a.end(Ending.done);
      await s.a.ended;
      s.b.end(Ending.done);
      await s.b.ended;
    },
    steps: [
      'pop A 1 ok', 'pop B 2 ok', 'push 1', 'commit', 'pop B 1 ok', //
      'touch A 1 0', 'delete A 1 0', 'state A 1 lost', 'delete B 1 1',
    ],
  ),
  'late-release': _Story(
    'the same, and A puts back what it had',
    tries: (3, 2),
    play: (s) async {
      final release = s.a.proxy.hold('release');
      s.a.work(Ending.throws, tries: 3);
      await release.there;
      await _queuedAgain(s);
      release.go();
      await s.a.ended;
      s.b.end(Ending.done);
      await s.b.ended;
    },
    steps: ['pop A 1 ok', 'pop B 1 ok', 'release A 1 ready 0', 'delete B 1 1'],
  ),
  'late-report': _Story(
    'the same, but A is dead, and the master hears of it late',
    tries: (3, 2),
    play: (s) async {
      s.a.work(Ending.wait, tries: 3);
      final reserved = await s.a.reserved;
      await s.crash(s.a);
      await _queuedAgain(s);
      expect(await s.reclaim(reserved), isFalse);
      s.b.end(Ending.done);
      await s.b.ended;
    },
    steps: ['crash A 1', 'pop B 1 ok', 'reclaim 1 0', 'delete B 1 1'],
  ),
  'done-twice': _Story(
    'A is held up until B has done the job, and is through with it then',
    tries: (3, 3),
    play: (s) async {
      final touch = s.a.proxy.hold('touch');
      s.a.work(Ending.wait, tries: 3);
      await touch.there;
      s.b.work(Ending.done, tries: 3);
      await s.b.ended;
      touch.go();
      s.a.end(Ending.done);
      await s.a.ended;
    },
    steps: [
      'pop A 1 ok', 'pop B 2 ok', 'announce B 2 ok', 'touch A 1 0', //
      'delete A 1 0', 'state A 1 gone', 'announce A 1 ok',
    ],
  ),
  'replace': _Story(
    'A dies between its record and the removal, B writes one in the place of '
    'it, and a retry before the removal of B is refused',
    tries: (2, 2),
    play: (s) async {
      final removal = s.a.proxy.hold('delete');
      s.a.work(Ending.givesUp, tries: 2);
      final reserved = await s.a.reserved;
      await removal.there;
      await s.crash(s.a);
      expect(await s.reclaim(reserved), isTrue);
      final second = s.b.proxy.hold('delete');
      s.b.work(Ending.givesUp, tries: 2);
      await second.there;
      await expectLater(s.retry(), throwsA(isA<JobStillQueuedException>()));
      second.go();
      await s.b.ended;
    },
    steps: [
      'log A 1', 'crash A 1', 'log B 2 0', 'earlier B 2', 'owns B 2 1', //
      'replace B 2', 'push -1', 'delete B 2 1', 'announce B 2 failed',
    ],
    recorded: 1,
  ),
  'takeback': _Story(
    'B takes the job between the question of A and its record: A takes the '
    'record back',
    tries: (3, 3),
    play: (s) async {
      expect(await s.retry(), isFalse);
      final owns = s.a.proxy.hold('owns', reply: true);
      s.a.work(Ending.givesUp, tries: 3);
      await owns.there;
      s.b.work(Ending.wait, tries: 3);
      await s.b.reserved;
      owns.go();
      await s.a.ended;
      expect(await s.retry(), isFalse);
      s.b.end(Ending.throws);
      await s.b.ended;
    },
    steps: [
      'find 0', 'owns A 1 1', 'pop B 2 ok', 'log A 1', 'delete A 1 0', //
      'takeBack A 1 1', 'find 0', 'release B 2 ready 1',
    ],
    queued: 1,
  ),
  'lost-refusal': _Story(
    'the same, and the refusal of the removal is lost: A asks again',
    tries: (3, 3),
    play: (s) async {
      final removal = s.a.proxy.hold('delete');
      s.a.proxy.loseReply('delete');
      s.a.work(Ending.givesUp, tries: 3);
      await removal.there;
      s.b.work(Ending.wait, tries: 3);
      await s.b.reserved;
      removal.go();
      await s.a.ended;
      s.b.end(Ending.done);
      await s.b.ended;
    },
    steps: [
      'log A 1', 'pop B 2 ok', 'lostDelete A 1 0', 'delete A 1 0', //
      'state A 1 lost', 'takeBack A 1 1', 'announce B 2 ok',
    ],
  ),
  'lost-removal': _Story(
    'A removes the job it failed, and the reply is lost',
    tries: (1, 1),
    play: (s) async {
      s.a.proxy.loseReply('delete');
      s.a.work(Ending.givesUp, tries: 1);
      await s.a.ended;
    },
    steps: [
      'lostDelete A 1 1', 'delete A 1 0', 'state A 1 gone', //
      'announce A 1 failed',
    ],
    recorded: 1,
  ),
  'outage': _Story(
    'neither removal of A reaches Redis: the failure is told, a retry finds '
    'the job in the queue, and B fails it once more',
    tries: (1, 1),
    play: (s) async {
      s.a.proxy
        ..loseReply('delete', ran: false)
        ..loseReply('delete', ran: false);
      s.a.work(Ending.givesUp, tries: 1);
      await s.a.ended;
      await expectLater(s.retry(), throwsA(isA<JobStillQueuedException>()));
      s.b.work(Ending.done, tries: 1);
      await s.b.ended;
    },
    steps: [
      'lostDelete A 1 -1', 'lostDelete A 1 -1', 'announce A 1 failed', //
      'push -1', 'pop B 2 ok', 'replace B 2', 'delete B 2 1',
      'announce B 2 failed',
    ],
    recorded: 1,
  ),
};

/// The words of [step] without its reservation and rows, which differ from
/// run to run.
String _words(List<Object?> step) => [
  for (final (at, word) in step.indexed)
    if (!(word is String && RegExp(r'^\d+$|-').hasMatch(word)) || at == 0) word,
].join(' ');

/// Plays [story] on [engine] and gives its history. With a [fault] in a script
/// the story may go another way: it is over when nothing happens any more.
Future<List<List<Object?>>> _record(
  String url,
  RedisQueueEngine engine,
  _Story story, {
  Fault? fault,
}) async {
  final dir = Directory.systemTemp.createTempSync('queue_traces_');
  final prefix = 'trace_${Random().nextInt(1 << 32)}_';
  final log = '${prefix}log';
  final direct = RedisClient(RedisConnectionConfig.fromUrl(url));
  final ends = <Future<void> Function()>[];
  try {
    final proxies = [
      for (final who in ['R', 'A', 'B'])
        await TracingProxy.start(url, who, log, fault: fault),
    ];
    final [way, ...ofWorkers] = proxies;
    ends.add(way.close);
    Place place(TracingProxy proxy) => (
      who: proxy.who,
      redis: proxy.url,
      direct: url,
      log: log,
      prefix: prefix,
      engine: engine,
      retryAfter: _retryAfter,
      dir: dir.path,
    );
    final (app, close) = await bootTraced(place(way));
    ends.add(close);
    late final Object job;
    await app.run(() async {
      await const CreateJobsTable().up(await Schema.builder());
      job = (await Queue.push(tracedJob))!;
    });
    final workers = <TracedWorker>[];
    for (final proxy in ofWorkers) {
      final worker = await TracedWorker.start(proxy, place(proxy));
      ends.add(worker.stop);
      workers.add(worker);
    }
    final stage = _Stage(
      workers[0],
      workers[1],
      app,
      way,
      (who, step) => direct.command([
        'RPUSH',
        log,
        jsonEncode({'who': who, 'step': step}),
      ]),
      job,
    );
    if (fault == null) {
      await story.play(stage).timeout(const Duration(seconds: 30));
    } else {
      try {
        await story.play(stage).timeout(const Duration(seconds: 10));
      } on Object {
        // Its history says where it went another way.
      }
    }
    await [for (final proxy in proxies) proxy.stop()].wait;
    final entries = ((await direct.command(['LRANGE', log, 0, -1]))! as List)
        .cast<String>();
    final trace = projected(
      entries,
      proxies,
      tries: {'A': story.tries.$1, 'B': story.tries.$2},
    );
    if (fault == null) {
      printOnFailure(trace.map(jsonEncode).join('\n'));
      final words = trace.map(_words).iterator;
      for (final step in story.steps) {
        var found = false;
        while (!found && words.moveNext()) {
          found = words.current == step;
        }
        expect(found, isTrue, reason: '$step, after those before it');
      }
      final own = RedisQueue(
        direct,
        prefix: prefix,
        retryAfter: _retryAfter,
        engine: engine,
      );
      expect(await own.size('default'), story.queued);
      await app.run(() async {
        final records = await Queue.manager.processor.failedJobs.all();
        expect(records, hasLength(story.recorded));
      });
    }
    return trace;
  } finally {
    for (final end in ends.reversed) {
      await end();
    }
    final keys = await direct.scan(match: '$prefix*').toList();
    await direct.del(keys);
    await direct.close();
    dir.deleteSync(recursive: true);
  }
}

/// A guard less in one of the scripts, and the story that comes to it.
final Map<String, (String, Fault)> _faults = {
  // The identity of the reservation. The attempts beside it are for workers
  // of 1.32, which are not here (queue_reservation_test.dart).
  for (final (script, reservation, story) in [
    ('touch', 6, 'retry-fence'),
    ('release', 7, 'late-release'),
    ('delete', 3, 'retry-fence'),
    ('reclaim', 5, 'late-report'),
  ])
    'a $script for whoever had as many attempts': (
      story,
      (
        script: script,
        from: " or ARGV[$reservation] ~= '' and mine[2] ~= ARGV[$reservation]",
        to: '',
      ),
    ),
  'a job of another worker that counts as held': (
    'retry-fence',
    (script: 'state', from: " or ARGV[5] ~= '' and job[2] ~= ARGV[5]", to: ''),
  ),
  'a job that is gone and counts as lost': (
    'done-twice',
    (script: 'state', from: 'attempts < tonumber(ARGV[2])', to: 'false'),
  ),
  'a push over a job that is there': (
    'replace',
    (script: 'push', from: "redis.call('EXISTS', KEYS[4]) == 1", to: 'false'),
  ),
  'a push of an attempted job that counts as queued': (
    'replace',
    (script: 'push', from: ' and 0 or -1', to: ' and 0 or 0'),
  ),
};

/// Real runs of the queue, on a real Redis (`DARAVEL_TEST_REDIS`) with
/// `failed_jobs` in SQLite: is each one that the model in `test_models/queue`
/// has, too? TLC says so, which needs Java and `tla2tools.jar`.
void main() {
  String? missing;
  final model = QueueModel.find(missing: (what) => missing = what);

  group('a history that cannot be is refused where it goes wrong:', () {
    for (final (what, at, trace) in <(String, int, List<List<Object?>>)>[
      (
        'a worker removes the job of another one',
        3,
        [
          ['run', 3, 3, const <String>[]],
          ['pop', 'A', 1, 'ra', 'ok'],
          ['pop', 'B', 2, 'rb', 'ok'],
          ['delete', 'A', 1, 'ra', 1],
        ],
      ),
      (
        'a worker tells of a failure after a lost reply, and has not asked who '
            'has the job',
        6,
        [
          ['run', 3, 3, const <String>[]],
          ['pop', 'A', 1, 'ra', 'ok'],
          ['owns', 'A', 1, 'ra', 1],
          ['log', 'A', 1, 'ra', '7'],
          ['pop', 'B', 2, 'rb', 'ok'],
          ['lostDelete', 'A', 1, 'ra', 0],
          ['announce', 'A', 1, 'ra', 'failed'],
        ],
      ),
      (
        'a job that failed for good runs again, and nobody has queued it',
        6,
        [
          ['run', 1, 2, const <String>[]],
          ['pop', 'A', 1, 'ra', 'ok'],
          ['owns', 'A', 1, 'ra', 1],
          ['log', 'A', 1, 'ra', '7'],
          ['delete', 'A', 1, 'ra', 1],
          ['announce', 'A', 1, 'ra', 'failed'],
          ['pop', 'B', 1, 'rb', 'ok'],
        ],
      ),
    ]) {
      test(what, () async {
        expect(await model!.refuses(trace), at);
        expect(await model.refuses(trace.sublist(0, at)), isNull);
      });
    }
  }, skip: missing);

  final url = Platform.environment['DARAVEL_TEST_REDIS'];
  if (url == null || url.isEmpty) {
    test('queue traces (skipped: DARAVEL_TEST_REDIS not set)', () {
      markTestSkipped('DARAVEL_TEST_REDIS not set');
    });
    return;
  }
  for (final engine in RedisQueueEngine.values) {
    group('${engine.name}:', () {
      for (final MapEntry(key: name, value: story) in _stories.entries) {
        test('$name: ${story.what}', () async {
          final trace = await _record(url, engine, story);
          expect(await model!.refuses(trace), isNull);
        });
      }
      for (final MapEntry(key: name, value: (story, fault))
          in _faults.entries) {
        test('a queue with $name is found out: $story', () async {
          final trace = await _record(
            url,
            engine,
            _stories[story]!,
            fault: fault,
          );
          printOnFailure(trace.map(jsonEncode).join('\n'));
          final at = await model!.refuses(trace);
          expect(at, isNotNull);
          expect(trace[at!].first, fault.script);
        });
      }
    }, skip: missing);
  }
}
