@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Two or three requests at once in one isolate, each with a user, a
/// tenant, a locale, a session, a log context and a database of its own, and
/// each leaving work behind that goes on after its answer, while the others
/// run. A seed decides what each leaves and in which order everything goes
/// on: whatever that is, nothing of one request reaches another one.
///
/// `LEFTOVER_SEED=n` runs that seed only, `LEFTOVER_SEEDS=n` the first n.
void main() {
  final only = int.tryParse(Platform.environment['LEFTOVER_SEED'] ?? '');
  final count = int.tryParse(Platform.environment['LEFTOVER_SEEDS'] ?? '');

  late Directory base;
  late Application app;
  late _Run run;

  setUpAll(() async {
    base = Directory.systemTemp.createTempSync('daravel_leftovers');
    var builder = Application.configure(basePath: base.path)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          // The error page keeps the queries of each request.
          'APP_DEBUG': 'true',
          'APP_LOCALE': 'en',
          'AUTH_GUARD': 'header',
          'CACHE_STORE': 'memory',
          'QUEUE_CONNECTION': 'sync',
          'SESSION_DRIVER': 'array',
          'SESSION_COOKIE': 'sid',
          'DB_DATABASE': p.join(base.path, 'shared.sqlite'),
        })
        .withLogLevel(LogLevel.emergency)
        .withSession(cookiesExcept: const ['mine'])
        .withBindings(
          (c) => c
            ..scoped((_) => Tenant(Request.current!.header('x-user')!))
            // Asks when it is used; whichever request makes it first.
            ..singleton(TenantName.new),
        )
        .withAuth(
          (auth) => auth.viaRequest<User>('header', (request) async {
            await run.step();
            return User(request.header('x-user')!);
          }),
        )
        .withJobs([
          JobDefinition('probe', (json) => ProbeJob(json['who']! as String)),
        ])
        .withEvents(
          (events) => events.listen<Asked>((event) async {
            await run.step();
            await run.look(event.who, 'event', during: event.during);
          }),
        )
        .withRouting(
          web: (router) => router.group((r) {
            r.get('/work', (request) => run.work(request));
            r.get(
              '/who',
              (request) => {'who': request.session.get<String>('who')},
            );
          }, middleware: const ['web']),
        );
    for (final who in people) {
      builder = builder.withDatabaseConnection(
        'tenant_$who',
        (_) => ConnectionConfig(
          driver: 'sqlite',
          database: p.join(base.path, '$who.sqlite'),
        ),
      );
    }
    app = builder.create();
    await app.boot();
    await app.run(() async {
      await DB.statement('create table notes (who text, run integer)');
      for (final who in people) {
        final own = await DB.connection('tenant_$who');
        await own.execute('create table me (who text)');
        await DB.table('me', connection: 'tenant_$who').insert({'who': who});
      }
    });
  });

  tearDownAll(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });

  test('nothing of one request reaches another, in any order', () async {
    final kinds = <String>{};
    var after = 0;
    for (final seed
        in only != null ? [only] : List.generate(count ?? 400, (i) => i)) {
      run = _Run(app, seed);
      await run.go().timeout(
        const Duration(seconds: 10),
        onTimeout: () => fail('seed $seed: stuck after ${run.trace}'),
      );
      expect(run.wrong, isEmpty, reason: 'seed $seed: ${run.trace}');
      kinds.addAll(run.kinds);
      after += run.lookedAfter;
    }
    if (only == null && count == null) {
      // The seeds do what they are for.
      expect(kinds, leftovers.toSet());
      expect(after, greaterThan(400));
    }
  });
}

const List<String> people = ['ani', 'budi', 'citra'];

const Map<String, String> locales = {'ani': 'id', 'budi': 'fr', 'citra': 'de'};

/// What a request may leave behind.
const List<String> leftovers = [
  'future', 'timer', 'stream', 'defer', 'detached', 'event', 'job', //
  'remember', 'transaction', 'dispose', 'mutate',
];

final class Tenant {
  Tenant(this.name);
  final String name;
}

final class TenantName {
  TenantName(this._container);
  final Container _container;
  String get now => _container.make<Tenant>().name;
}

final class User implements Authenticatable {
  const User(this.authIdentifier);
  @override
  final String authIdentifier;
  @override
  String get authIdentifierName => 'id';
  @override
  String? get authPassword => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class Asked {
  const Asked(this.who, {required this.during});
  final String who;
  final bool Function() during;
}

final class ProbeJob extends Job {
  const ProbeJob(this.who);
  final String who;
  @override
  String get jobName => 'probe';
  @override
  Map<String, Object?> toJson() => {'who': who};
  @override
  Future<void> handle(JobContext ctx) => _Run.current.look(who, 'job');
}

final class _Run {
  _Run(this.app, this.seed) : random = Random(seed) {
    current = this;
  }

  static late _Run current;

  final Application app;
  final int seed;
  final Random random;
  final List<String> trace = [];
  final List<String> wrong = [];
  final Set<String> kinds = {};
  int lookedAfter = 0;

  /// Every request hears it: a callback runs in the zone that listened.
  final StreamController<String> bus = StreamController.broadcast();
  final List<Completer<void>> _waiting = [];
  final List<Future<void>> _left = [];
  final List<StreamSubscription<String>> _heard = [];
  final Set<String> _answered = {};

  /// Waits until the seed lets this place go on.
  Future<void> step() {
    final turn = Completer<void>();
    _waiting.add(turn);
    return turn.future;
  }

  Future<void> go() async {
    final who = [...people]..shuffle(random);
    final requests = [
      for (final name in who.take(2 + random.nextInt(2))) _request(name),
    ];
    var open = true;
    final all = Future.wait(requests).then((_) => open = false);
    while (open || _waiting.isNotEmpty) {
      await Future<void>.delayed(Duration.zero);
      if (_waiting.isNotEmpty) {
        _waiting.removeAt(random.nextInt(_waiting.length)).complete();
      }
    }
    await all;
    // What waits on a database or a timer, and what that starts.
    var left = true;
    final ending = Future(() async {
      for (var i = 0; i < _left.length; i++) {
        await _left[i];
      }
    }).then((_) => left = false);
    while (left || _waiting.isNotEmpty) {
      await Future<void>.delayed(Duration.zero);
      if (_waiting.isNotEmpty) {
        _waiting.removeAt(random.nextInt(_waiting.length)).complete();
      }
    }
    await ending;
    for (final heard in _heard) {
      await heard.cancel();
    }
    await bus.close();
    if (currentLocale() != 'en') {
      wrong.add('the application has the locale ${currentLocale()}');
    }
    final notes = await app.run(
      () => DB.table('notes').where('run', seed).get(),
    );
    for (final note in notes) {
      if ('${note['who']}'.startsWith('undone')) {
        wrong.add('a row of a transaction taken back: $note');
      }
    }
  }

  /// One request of [who], and what its client has afterwards.
  Future<void> _request(String who) async {
    await step();
    final response = await app.handle(
      Request.fake(path: '/work', headers: {'x-user': who}, id: 'req-$who'),
    );
    _answered.add(who);
    trace.add('$who:answered');
    final cookies = response.headers.all('set-cookie');
    // Without the encrypted ones: a name may stand in a ciphertext by
    // chance. The session is opened below.
    final answer = [
      await _text(response),
      ...cookies.where((line) => line.startsWith('mine=')),
    ];
    if (response.status != 200) {
      wrong.add('$who got ${response.status}');
    }
    for (final other in people) {
      if (other != who && answer.any((line) => line.contains(other))) {
        wrong.add('the answer of $who names $other: $answer');
      }
    }
    if (!cookies.any((line) => line.startsWith('mine=$who;'))) {
      wrong.add('$who has no cookie of its own: $cookies');
    }
    // The session its cookie opens, while the leftovers of all go on.
    await step();
    final sid = cookies.firstWhere((line) => line.startsWith('sid='));
    final next = await app.handle(
      Request.fake(
        path: '/who',
        headers: {'x-user': who, 'cookie': sid.split(';').first},
      ),
    );
    final body = await _text(next);
    if (body != '{"who":"$who"}') {
      wrong.add('the session of $who says $body');
    }
  }

  Future<String> _text(Response response) async =>
      String.fromCharCodes(await response.bodyBytes());

  /// The handler.
  Future<Object> work(Request request) async {
    final who = request.header('x-user')!;
    setCurrentLocale(locales[who]!);
    Log.withContext({'who': who});
    Context.add('tenant', who);
    request.session.put('who', who);
    await step();
    await look(who, 'handler', during: () => true);
    final chosen = [...leftovers]..shuffle(random);
    for (final kind in chosen.take(2 + random.nextInt(5))) {
      kinds.add(kind);
      trace.add('$who:$kind');
      _leave(who, kind, request);
      if (random.nextBool()) {
        await step();
      }
    }
    bus.add(who);
    await look(who, 'handler', during: () => true);
    if (random.nextBool()) {
      await DB.transaction(() async {
        await DB.table('notes').insert({'who': who, 'run': seed});
        await step();
        await look(who, 'transaction', during: () => true, level: 1);
      });
    }
    await step();
    await look(who, 'handler', during: () => true);
    return Response.json({'who': App.make<TenantName>().now})
        .withCookie('mine', who);
  }

  /// Runs [body] unawaited and keeps its errors: what it may do is under test
  /// in [look].
  void _unawaited(FutureOr<void> Function() body) {
    final done = Completer<void>();
    _left.add(done.future);
    unawaited(() async {
      try {
        await body();
      } on Object {
        // Refused: that is an answer, too.
      } finally {
        done.complete();
      }
    }());
  }

  void _leave(String who, String kind, Request request) {
    bool during() => !_answered.contains(who);
    Future<void> later([String? as]) async {
      for (var i = random.nextInt(4); i >= 0; i--) {
        await step();
        await look(who, as ?? kind);
      }
    }

    switch (kind) {
      case 'future':
        _unawaited(later);
      case 'timer':
        final fired = Completer<void>();
        _left.add(fired.future);
        Timer(Duration(milliseconds: random.nextInt(4)), () {
          _unawaited(later);
          fired.complete();
        });
      case 'stream':
        _heard.add(
          bus.stream.listen((_) => _unawaited(() => look(who, 'stream'))),
        );
      case 'defer':
        request.defer(() => _unawaited(later));
      case 'dispose':
        Container.current.currentScope!.onDispose(() => look(who, 'dispose'));
      case 'detached':
        _unawaited(
          () => runDetachedAsync(() => later('detached'), name: 'left').value,
        );
      case 'event':
        _unawaited(() async {
          await step();
          await Event.dispatcher.dispatch(Asked(who, during: during));
        });
      case 'job':
        _unawaited(() async {
          await step();
          await Queue.dispatch(ProbeJob(who));
        });
      case 'remember':
        // One key for all: whoever computes it answers for the others.
        _unawaited(() async {
          final String value;
          try {
            value = await Cache.remember<String>(
              'shared-$seed',
              const Duration(minutes: 1),
              () async {
                await step();
                await look(who, 'remember');
                App.make<Tenant>(); // Fails once its request is over.
                return 'value';
              },
            );
          } on Object catch (error) {
            // Its own end may refuse it; the end of another one may not.
            if (during()) {
              wrong.add('$who gets from what it remembers: $error');
            }
            return;
          }
          if (value != 'value') {
            wrong.add('$who remembers $value');
          }
        });
      case 'transaction':
        _unawaited(
          () => DB.transaction(() async {
            await DB.table('notes').insert({'who': 'undone $who', 'run': seed});
            await step();
            await look(who, 'left transaction', level: 1);
            throw const FormatException('taken back');
          }),
        );
      case 'mutate':
        // Writes its own values where the scope was, again and again.
        _unawaited(() async {
          for (var i = 0; i < 4; i++) {
            await step();
            for (final write in <FutureOr<void> Function()>[
              () => setCurrentLocale(locales[who]!),
              () => Log.withContext({'who': who}),
              () => Context.add('tenant', who),
              () => Session.current?.put('who', who),
              () => Auth.setUser(User(who)),
              () => Container.current.currentScope?.put(Tenant(who)),
            ]) {
              try {
                // Outside a scope they are the application's: not here.
                await write();
              } on Object {
                // Refused.
              }
            }
          }
        });
      default:
        throw StateError(kind);
    }
  }

  /// Reads everything that belongs to a request, in a place that works for
  /// [who]: each value is its own, or none ([during] the request, its own).
  Future<void> look(
    String who,
    String place, {
    bool Function()? during,
    int level = 0,
  }) async {
    final inside = during?.call() ?? false;
    if (_answered.contains(who)) {
      lookedAfter++;
    }
    Future<void> check(
      String what,
      FutureOr<Object?> Function() read, {
      Set<Object?> nothing = const {null},
      Object? own,
    }) async {
      Object? value;
      try {
        value = await read();
      } on Object catch (error) {
        if (inside) {
          wrong.add('$place of $who: $what threw $error');
        }
        return; // Refused.
      }
      if (value == (own ?? who) || !inside && nothing.contains(value)) {
        return;
      }
      wrong.add(
        '$place of $who ${inside ? 'in its request' : ''}: $what is $value',
      );
    }

    await check('request', () => Request.current?.header('x-user'));
    await check('user', () async => (await Auth.user<User>())?.authIdentifier);
    await check('tenant', () => App.make<Tenant>().name);
    await check('tenant of a singleton', () => App.make<TenantName>().now);
    await check('locale', currentLocale, nothing: {'en'}, own: locales[who]);
    final logger = App.make<Logger>();
    await check('log context', () => logger.scopeContext['who']);
    await check(
      'request id',
      () => logger.scopeContext['request_id'],
      own: 'req-$who',
    );
    await check('context', () => Context.get<String>('tenant'));
    await check('session', () => Session.current?.get<String>('who'));
    await check(
      'database of the tenant',
      () => DB
          .table('me', connection: 'tenant_${App.make<Tenant>().name}')
          .value('who'),
    );
    await check(
      'transaction level',
      DB.transactionLevel,
      nothing: {0},
      own: level,
    );
    if (random.nextInt(4) == 0) {
      bus.add(who);
    }
  }
}
