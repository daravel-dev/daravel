import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/lock_time.dart';

/// `RouteEntry.idempotent()`: what an application sees when a request with
/// an `Idempotency-Key` comes again.

base class _Account implements Authenticatable {
  const _Account(this.authIdentifier);

  @override
  final Object authIdentifier;

  @override
  String get authIdentifierName => 'id';

  @override
  String? get authPassword => null;

  @override
  String get authPasswordName => 'password';

  @override
  String? get rememberToken => null;
}

final class _User extends _Account {
  const _User(super.authIdentifier);
}

final class _Admin extends _Account {
  const _Admin(super.authIdentifier);
}

/// Allows what [allowed] says when it is asked.
final class _ReportForm extends FormRequest {
  _ReportForm(this.allowed);

  final Future<bool> Function(Request request) allowed;

  @override
  Future<bool> authorize(Request request) => allowed(request);

  @override
  Map<String, Object> rules(Request request) => {'item': 'required'};

  @override
  String get forbiddenMessage => 'No reports for you.';
}

/// What a [_BreakableStore] can be asked for.
enum _Op { read, write, lock }

/// A shared store as Redis is one: values and locks are two connections,
/// which fail apart, and `get` takes a failure for a miss where `getStrict`
/// throws it. It says which locks it was asked for.
final class _BreakableStore
    implements LockRefreshingCacheStore, StrictReadCacheStore {
  final MemoryStore _memory = MemoryStore();

  /// The locks asked for.
  final Set<String> locks = {};

  /// What fails until it is taken out.
  final Set<_Op> down = {};

  /// How many values were asked for, and which of them fail (from 1).
  int reads = 0;
  final Set<int> failingReads = {};

  /// What a read (from 1) waits for before it answers.
  final Map<int, Future<void>> slowReads = {};

  /// How many of the next records are refused: the handler has run by then.
  int failingAdds = 0;

  void _check(_Op op) {
    if (down.contains(op)) {
      throw const SocketException('connection refused');
    }
  }

  @override
  StateScope get scope => StateScope.cluster;

  @override
  Future<Object?> getStrict(String key) async {
    _check(_Op.read);
    final read = ++reads;
    if (failingReads.contains(read)) {
      throw const SocketException('connection reset');
    }
    await slowReads[read];
    return _memory.get(key);
  }

  @override
  Future<Object?> get(String key) async {
    try {
      return await getStrict(key);
    } on SocketException {
      return null;
    }
  }

  @override
  Future<bool> add(String key, Object? value, {Duration? ttl}) async {
    _check(_Op.write);
    if (failingAdds-- > 0) {
      throw const SocketException('connection reset');
    }
    return _memory.add(key, value, ttl: ttl);
  }

  @override
  Future<bool> acquireLock(String name, String owner, Duration ttl) async {
    _check(_Op.lock);
    locks.add(name);
    return _memory.acquireLock(name, owner, ttl);
  }

  @override
  Future<bool> refreshLock(String name, String owner, Duration ttl) async {
    _check(_Op.lock);
    return _memory.refreshLock(name, owner, ttl);
  }

  @override
  Future<bool> releaseLock(String name, String owner) async {
    _check(_Op.lock);
    return _memory.releaseLock(name, owner);
  }

  @override
  Future<void> forceReleaseLock(String name) => _memory.forceReleaseLock(name);

  @override
  Future<String?> lockOwner(String name) => _memory.lockOwner(name);

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Application app;
  late _BreakableStore store;

  /// How often the handler ran.
  late int runs;

  /// What reading a user of the guard `users` fails with.
  Object? outage;

  /// What the handler waits for.
  Completer<void>? gate;

  Future<Application> boot(
    void Function(Router r) routes, {
    Map<String, String> env = const {},
  }) async {
    store = _BreakableStore();
    runs = 0;
    outage = null;
    gate = null;
    app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'AUTH_GUARD': 'users',
          'APP_KEY': 'base64:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAE=',
          ...env,
        })
        .withLogLevel(LogLevel.emergency)
        .withCacheStore('breakable', (_) => store)
        .withAuth(
          (auth) => auth
            ..viaRequest<_User>('users', (r) {
              final id = r.header('x-user');
              if (outage case final error? when id != null) {
                throw error;
              }
              // A tenant named by the token, say.
              if (r.header('x-token-tenant') case final tenant?) {
                IdempotentMiddleware.tellApart(r, 'tenant', tenant);
              }
              return id == null ? null : _User(id);
            })
            ..viaRequest<_Admin>('admins', (r) {
              final id = r.header('x-admin');
              return id == null ? null : _Admin(id);
            })
            ..viaRequest<_User>('staff', (r) {
              final id = r.header('x-staff');
              return id == null ? null : _User(id);
            }),
        )
        .withExceptions(
          (e) => e.render<ValidationException>(
            (_, request) async =>
                request.path == '/form' ? Response.redirect('/form') : null,
          ),
        )
        .withRouting(apiPrefix: '', api: routes)
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    return app;
  }

  Future<Response> create(Request request) async {
    final run = ++runs;
    await gate?.future;
    return Response.created({'order': run}, location: '/orders/$run');
  }

  Future<Response> send(
    String path, {
    String? key = 'key-1',
    Object? body = const {'item': 'tea'},
    Map<String, String> headers = const {},
    String method = 'POST',
    String ip = '10.0.0.1',
  }) => app.handle(
    Request.fake(
      method: method,
      path: path,
      json: body,
      ip: ip,
      headers: {
        'accept': 'application/json',
        'idempotency-key': ?key,
        ...headers,
      },
    ),
  );

  Future<Object?> json(Response response) async =>
      jsonDecode(await response.bodyText());

  /// Sends what is at work once more: that is a 409. If the handler ran for it
  /// too, it would not be answered before the first.
  Future<void> expectTaken(
    String path, {
    required String reason,
    String key = 'key-1',
  }) async {
    final before = runs;
    Response? repeat;
    unawaited(send(path, key: key).then((response) => repeat = response));
    while (repeat == null && runs == before) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(runs, before, reason: '$reason: it runs twice');
    expect(repeat!.status, 409, reason: reason);
  }

  group('the key', () {
    setUp(
      () => boot((r) {
        r.post('/orders', create).idempotent();
        r.post('/strict', create).idempotent(required: true);
      }),
    );

    test('a second request answers what the first did, without running it '
        'again', () async {
      final first = await send('/orders');
      expect(first.status, 201);
      expect(first.headers.has('idempotency-replayed'), isFalse);
      final second = await send('/orders');
      expect(second.status, 201);
      expect(second.headers['idempotency-replayed'], 'true');
      expect(second.headers['location'], '/orders/1');
      expect(second.headers.contentType, first.headers.contentType);
      expect(await json(second), {'order': 1});
      expect(runs, 1);
    });

    test('is optional, and without one every request runs', () async {
      await send('/orders', key: null);
      await send('/orders', key: null);
      expect(runs, 2);
    });

    test('required: a request without one is a 400', () async {
      final response = await send('/strict', key: null);
      expect(response.status, 400);
      expect(
        (await json(response))! as Map,
        containsPair('message', isA<String>()),
      );
      expect(runs, 0);
      expect((await send('/strict')).status, 201);
    });

    test('in the quotes of the draft is the same key', () async {
      await send('/orders', key: '"key-1"');
      expect((await send('/orders')).headers['idempotency-replayed'], 'true');
      expect(runs, 1);
    });

    test('malformed is a 400', () async {
      for (final key in ['', '""', 'a b', 'a"b', '"a', 'é', 'a,b', 'x' * 256]) {
        expect((await send('/orders', key: key)).status, 400, reason: key);
      }
      expect(runs, 0);
      expect((await send('/orders', key: 'x' * 255)).status, 201);
    });
  });

  test('the header sent twice is a 400, also with one key', () async {
    await boot((r) => r.post('/orders', create).idempotent());
    for (final second in ['key-1', 'key-2', '']) {
      final request = Request.fake(
        method: 'POST',
        path: '/orders',
        headers: const {'idempotency-key': 'key-1'},
      )..headers.add('idempotency-key', second);
      expect((await app.handle(request)).status, 400, reason: second);
    }
    expect(runs, 0);
  });

  group('who asks', () {
    setUp(
      () => boot((r) {
        // The option named first: it still runs after authentication.
        r.post('/orders', create).idempotent().middleware(const ['auth']);
        r.post('/both', create).idempotent().middleware(const [
          'auth:users,admins',
        ]);
        r.post('/two', create).idempotent().middleware(const [
          'auth:users,staff',
        ]);
        r.post('/open', create).idempotent();
        r.post('/other', create).idempotent();
        r.put('/open', create).idempotent();
        r.post('/on-tenant', create)
          ..domain('{tenant}.example.com')
          ..idempotent();
      }),
    );

    test('another user with the same key and body runs the handler', () async {
      await send('/orders', headers: const {'x-user': '1'});
      final other = await send('/orders', headers: const {'x-user': '2'});
      expect(other.headers.has('idempotency-replayed'), isFalse);
      expect(await json(other), {'order': 2});
      final own = await send('/orders', headers: const {'x-user': '1'});
      expect(await json(own), {'order': 1});
    });

    test('an unauthenticated repeat gets the 401, not the answer', () async {
      await send('/orders', headers: const {'x-user': '1'});
      expect((await send('/orders')).status, 401);
    });

    test('a user and an admin of one id are two', () async {
      await send('/both', headers: const {'x-user': '1'});
      final admin = await send('/both', headers: const {'x-admin': '1'});
      expect(await json(admin), {'order': 2});
    });

    test('two guards whose users are of one class and id are two', () async {
      await send('/two', headers: const {'x-user': '1'});
      final staff = await send('/two', headers: const {'x-staff': '1'});
      expect(staff.headers.has('idempotency-replayed'), isFalse);
      expect(await json(staff), {'order': 2});
      expect(await json(await send('/two', headers: const {'x-staff': '1'})), {
        'order': 2,
      });
    });

    test('a guest is its address', () async {
      await send('/open');
      expect(await json(await send('/open')), {'order': 1});
      expect(await json(await send('/open', ip: '10.0.0.2')), {'order': 2});
    });

    test('a guest and a user are two', () async {
      await send('/open');
      final user = await send('/open', headers: const {'x-user': '10.0.0.1'});
      expect(await json(user), {'order': 2});
    });

    test('a user who cannot be read is not a guest: the error is the '
        'answer', () async {
      await send('/open');
      final user = {'x-user': '1'};
      for (final (error, status) in [
        (const ServiceUnavailableHttpException(), 503),
        (StateError('the pool is closed'), 500),
      ]) {
        outage = error;
        // A key that a guest of this address used, and a new one.
        for (final key in ['key-1', 'key-2']) {
          final answer = await send('/open', headers: user, key: key);
          expect(answer.status, status, reason: key);
          expect(answer.headers.has('idempotency-replayed'), isFalse);
        }
      }
      expect(runs, 1, reason: 'the guest only');

      outage = null;
      expect(await json(await send('/open', headers: user, key: 'key-2')), {
        'order': 2,
      });
      expect(await json(await send('/open')), {'order': 1});
    });

    test('another route, method or tenant is another record', () async {
      await send('/open');
      expect(await json(await send('/other')), {'order': 2});
      expect(await json(await send('/open', method: 'PUT')), {'order': 3});
      for (final (tenant, order) in [('a', 4), ('b', 5), ('a', 4)]) {
        final response = await send(
          '/on-tenant',
          headers: {'host': '$tenant.example.com'},
        );
        expect(await json(response), {'order': order}, reason: tenant);
      }
    });
  });

  test(
    'what a middleware tells apart is another record on every route',
    () async {
      await boot((r) {
        Middleware tenant() => FunctionalMiddleware((request, next) {
          final id = request.header('x-tenant');
          IdempotentMiddleware.tellApart(request, 'tenant', id);
          return next(request);
        });
        r.post('/a', create).middleware([tenant()]).idempotent();
        r
            .post('/scoped', create)
            .middleware([tenant()])
            .idempotent(scope: (request) => request.header('x-shop'));
      });
      Future<Object?> order(
        String path,
        String? tenant, [
        String? shop,
      ]) async => json(
        await send(path, headers: {'x-tenant': ?tenant, 'x-shop': ?shop}),
      );
      expect(await order('/a', '1'), {'order': 1});
      expect(await order('/a', '2'), {'order': 2});
      expect(await order('/a', null), {'order': 3});
      expect(await order('/a', '1'), {'order': 1});
      expect(await order('/scoped', '1', '9'), {'order': 4});
      expect(await order('/scoped', '9', '1'), {'order': 5});
      expect(await order('/scoped', '1', '9'), {'order': 4});
    },
  );

  test('what tells tenants apart is a text or a number, not an object whose '
      'text is the same for all, and scope: may name it too', () async {
    await boot(
      (r) => r
          .post('/orders', create)
          .idempotent(
            scope: (request) {
              final id = request.header('x-tenant');
              IdempotentMiddleware.tellApart(request, 'tenant', id);
              return null;
            },
          ),
    );
    expect(
      () => IdempotentMiddleware.tellApart(
        Request.fake(path: '/'),
        'tenant',
        const _User(1),
      ),
      throwsArgumentError,
    );
    Future<Object?> order(String tenant) async =>
        json(await send('/orders', headers: {'x-tenant': tenant}));
    expect(await order('1'), {'order': 1});
    expect(await order('2'), {'order': 2});
    expect(await order('1'), {'order': 1});
  });

  test('a guard may tell tenants apart, also on a route without auth, and a '
      'tenant may have an unsigned 64-bit key', () async {
    await boot((r) => r.post('/orders', create).idempotent());
    Future<Object?> order(String tenant) async => json(
      await send('/orders', headers: {'x-user': '7', 'x-token-tenant': tenant}),
    );
    expect(await order('1'), {'order': 1});
    expect(await order('2'), {'order': 2});
    expect(await order('1'), {'order': 1});
    IdempotentMiddleware.tellApart(
      Request.fake(path: '/'),
      'tenant',
      BigInt.parse('18446744073709551615'),
    );
  });

  group('a form request that no longer allows it', () {
    late bool allowed;

    setUp(() async {
      allowed = true;
      await boot((r) {
        r
            .post('/reports', create)
            .validates(_ReportForm((request) async => allowed))
            .idempotent(store: 'breakable');
        r
            .post(
              '/stream',
              (_) => Response.stream(
                Stream.value(utf8.encode('${++runs}')),
                contentType: 'text/plain',
              ),
            )
            .validates(_ReportForm((request) async => allowed))
            .idempotent();
      });
    });

    test('a repeat gets its 403, not the stored answer', () async {
      expect((await send('/reports')).status, 201);
      expect((await send('/reports')).headers['idempotency-replayed'], 'true');
      allowed = false;
      final refused = await send('/reports');
      expect(refused.status, 403);
      expect(await json(refused), {'message': 'No reports for you.'});
      expect(refused.headers.has('idempotency-replayed'), isFalse);
      allowed = true;
      expect(await json(await send('/reports')), {'order': 1});
      expect(runs, 1);
    });

    test('nor is it told that its request was completed', () async {
      await send('/stream');
      expect((await send('/stream')).status, 409);
      allowed = false;
      expect((await send('/stream')).status, 403);
      expect(runs, 1);
    });

    test('also when the first finished between the two looks', () async {
      await send('/reports');
      final record = store.locks.single.replaceFirst('lock:', '');
      final answer = await store.getStrict(record);
      expect(answer, isNotNull);
      await store._memory.forget(record);
      final second = Completer<void>();
      store
        ..reads = 0
        ..slowReads[2] = second.future;
      allowed = false;
      final repeat = send('/reports');
      while (store.reads < 2) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      await store._memory.put(record, answer);
      second.complete();
      expect((await repeat).status, 403);
      allowed = true;
      expect((await send('/reports')).headers['idempotency-replayed'], 'true');
      expect(runs, 1);
    });
  });

  group('the tenant', () {
    Future<Object?> order(String host, {String? tenant, String path = '/a'}) =>
        send(
          path,
          headers: {'host': host, 'x-user': '7', 'x-tenant': ?tenant},
        ).then(json);

    setUp(
      () => boot((r) {
        r.post('/a', create).idempotent();
        r
            .post('/scoped', create)
            .idempotent(scope: (request) => request.header('x-tenant'));
      }),
    );

    test('told by the host is another record, on a route without a '
        'domain', () async {
      expect(await order('a.example.com'), {'order': 1});
      expect(await order('b.example.com'), {'order': 2});
      expect(await order('A.Example.com:8080'), {'order': 1});
    });

    test('told by a header is another record with a scope', () async {
      Future<Object?> scoped(String? tenant) =>
          order('api.example.com', tenant: tenant, path: '/scoped');
      expect(await scoped('a'), {'order': 1});
      expect(await scoped('b'), {'order': 2});
      expect(await scoped(null), {'order': 3});
      expect(await scoped('a'), {'order': 1});
    });
  });

  group('the same key with another request is a 422', () {
    setUp(
      () => boot((r) {
        r.post('/orders/{id}', create).idempotent();
        r.post('/upload', (request) async {
          final file = await request.file('photo');
          return Response.json({'size': file!.size, 'run': ++runs});
        }).idempotent();
      }),
    );

    test('another body, query, or path', () async {
      await send('/orders/1');
      for (final other in [
        () => send('/orders/1', body: const {'item': 'coffee'}),
        () => send('/orders/2'),
        () => app.handle(
          Request.fake(
            method: 'POST',
            path: '/orders/1',
            query: const {'draft': '1'},
            json: const {'item': 'tea'},
            ip: '10.0.0.1',
            headers: const {'idempotency-key': 'key-1'},
          ),
        ),
      ]) {
        final response = await other();
        expect(response.status, 422);
        expect(response.headers.has('idempotency-replayed'), isFalse);
      }
      expect(runs, 1);
      expect(await json(await send('/orders/1')), {'order': 1});
    });

    test(
      'a multipart form is compared by its parts, not its boundary',
      () async {
        Future<Response> upload(String boundary, String content) => app.handle(
          Request.fake(
            method: 'POST',
            path: '/upload',
            ip: '10.0.0.1',
            headers: {
              'idempotency-key': 'key-1',
              'content-type': 'multipart/form-data; boundary=$boundary',
            },
            body:
                '--$boundary\r\n'
                'content-disposition: form-data; name="photo"; '
                'filename="a.txt"\r\n'
                'content-type: text/plain\r\n\r\n'
                '$content\r\n--$boundary--\r\n',
          ),
        );
        expect(await json(await upload('one', 'abc')), {'size': 3, 'run': 1});
        expect(await json(await upload('two', 'abc')), {'size': 3, 'run': 1});
        expect((await upload('two', 'abd')).status, 422);
      },
    );
  });

  group('while the first runs', () {
    test('the same key is a 409 with Retry-After, then the answer', () async {
      await boot((r) => r.post('/orders', create).idempotent());
      gate = Completer();
      final first = send('/orders');
      await pumpEventQueue();
      final second = await send('/orders');
      expect(second.status, 409);
      expect(int.parse(second.headers['retry-after']!), greaterThan(0));
      gate!.complete();
      expect((await first).status, 201);
      expect(await json(await send('/orders')), {'order': 1});
      expect(runs, 1);
    });

    test('a handler slower than its lock keeps it', () async {
      await boot(
        (r) => r
            .post('/orders', create)
            .idempotent(lockFor: const Duration(seconds: 2)),
      );
      addTearDown(Clock.restore);
      Clock.freeze();
      gate = Completer();
      final first = send('/orders');
      await pumpEventQueue();
      await lockTime(
        const Duration(seconds: 3),
        each: (passed) => expectTaken('/orders', reason: '$passed'),
      );
      gate!.complete();
      expect((await first).status, 201);
      expect(await json(await send('/orders')), {'order': 1});
      expect(runs, 1);
    });

    test('a second read slower than the lock keeps it, and the handler after '
        'it is guarded too', () async {
      await boot(
        (r) => r
            .post('/orders', create)
            .idempotent(
              store: 'breakable',
              lockFor: const Duration(seconds: 2),
            ),
      );
      addTearDown(Clock.restore);
      Clock.freeze();
      gate = Completer();
      final read = Completer<void>();
      store.slowReads[2] = read.future;
      final first = send('/orders');
      await pumpEventQueue();
      expect(store.reads, 2);
      await lockTime(
        const Duration(milliseconds: 2500),
        each: (passed) => expectTaken('/orders', reason: 'read, $passed'),
      );
      expect(runs, 0);
      read.complete();
      await pumpEventQueue();
      expect(runs, 1);
      await lockTime(
        const Duration(milliseconds: 2500),
        each: (passed) => expectTaken('/orders', reason: 'handler, $passed'),
      );
      gate!.complete();
      expect((await first).status, 201);
      expect(runs, 1);
    });

    test('a lock lost before the handler started: a 503, and it does not '
        'run', () async {
      await boot(
        (r) => r
            .post('/orders', create)
            .idempotent(
              store: 'breakable',
              lockFor: const Duration(seconds: 2),
            ),
      );
      final read = Completer<void>();
      store.slowReads[2] = read.future;
      final first = send('/orders');
      await pumpEventQueue();
      final name = store.locks.single;
      await store.forceReleaseLock(name);
      await store.acquireLock(name, 'other', const Duration(minutes: 1));
      await Future<void>.delayed(const Duration(milliseconds: 800));
      read.complete();
      final refused = await first;
      expect(refused.status, 503);
      expect(refused.headers['retry-after'], isNotNull);
      expect(runs, 0);
      expect(await store.lockOwner(name), 'other');
    });

    test('the shortest lock holds on the database store, which counts in '
        'whole seconds, wherever in a second it starts', () async {
      await boot(
        (r) => r
            .post('/orders', create)
            .idempotent(store: 'database', lockFor: const Duration(seconds: 2)),
      );
      await const CreateCacheTable().up(
        SchemaBuilder(await app.container.make<DatabaseManager>().executor()),
      );
      addTearDown(Clock.restore);
      for (final at in [0, 500, 950]) {
        final second = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        Clock.travelTo(DateTime.fromMillisecondsSinceEpoch(second * 1000 + at));
        runs = 0;
        gate = Completer();
        final first = send('/orders', key: 'from-$at');
        await pumpEventQueue();
        await lockTime(
          const Duration(seconds: 3),
          each: (passed) => expectTaken(
            '/orders',
            key: 'from-$at',
            reason: 'from $at, $passed',
          ),
        );
        gate!.complete();
        expect((await first).status, 201);
        expect(runs, 1);
      }
    });

    test('a request that timed out is still running, and its answer is kept '
        'when it ends', () async {
      await boot(
        (r) => r
            .post('/orders', create)
            .timeout(const Duration(seconds: 2))
            .idempotent(),
      );
      gate = Completer();
      expect((await send('/orders')).status, 503);
      expect((await send('/orders')).status, 409);
      gate!.complete();
      await pumpEventQueue();
      final answer = await send('/orders');
      expect(answer.status, 201);
      expect(await json(answer), {'order': 1});
      expect(runs, 1);
    });

    // The records are queries here, and the request that writes them has been
    // cancelled.
    test('a request cancelled at its timeout, with the database store: the '
        'key stays locked while its handler runs, and its answer is kept '
        'when it ends', () async {
      await boot(
        (r) => r
            .post('/orders', create)
            .timeout(const Duration(seconds: 2))
            .idempotent(store: 'database', lockFor: const Duration(seconds: 2)),
        env: const {'HTTP_CANCEL_ON_TIMEOUT': 'enforce'},
      );
      await const CreateCacheTable().up(
        SchemaBuilder(await app.container.make<DatabaseManager>().executor()),
      );
      addTearDown(Clock.restore);
      Clock.freeze();
      final late_ = gate = Completer();
      expect((await send('/orders')).status, 503);
      // Longer than the lock lasts by itself.
      await lockTime(const Duration(milliseconds: 3200));
      expect((await send('/orders')).status, 409);
      late_.complete();
      await pumpEventQueue();
      final answer = await send('/orders');
      expect(answer.status, 201);
      expect(await json(answer), {'order': 1});
      expect(runs, 1);
    });

    test('a lock another owner took meanwhile is not freed', () async {
      await boot(
        (r) => r.post('/orders', create).idempotent(store: 'breakable'),
      );
      gate = Completer();
      final first = send('/orders');
      await pumpEventQueue();
      final name = store.locks.single;
      await store.forceReleaseLock(name);
      expect(
        await store.acquireLock(name, 'other', const Duration(minutes: 1)),
        isTrue,
      );
      gate!.complete();
      await first;
      expect(await store.lockOwner(name), 'other');
    });
  });

  test('a signed URL made anew is another request, and an expired one gets '
      'the 403 of the signature', () async {
    await boot(
      (r) => r.post('/orders', create).name('orders').middleware(const [
        'signed',
      ]).idempotent(),
    );
    Future<Response> post(String url) => app.handle(
      Request.fake(
        method: 'POST',
        path: '/orders',
        query: Uri.parse(url).queryParameters,
        ip: '10.0.0.1',
        headers: const {'idempotency-key': 'key-1'},
      ),
    );
    String url(Duration expires) =>
        app.router.signedUrl('orders', expires: expires, absolute: false);
    Clock.freeze();
    addTearDown(Clock.restore);
    final first = url(const Duration(minutes: 5));
    expect((await post(first)).status, 201);
    expect((await post(first)).headers['idempotency-replayed'], 'true');
    expect((await post(url(const Duration(minutes: 9)))).status, 422);
    Clock.travel(const Duration(minutes: 6));
    expect((await post(first)).status, 403);
    expect(runs, 1);
  });

  test('other headers are not compared, and a read of the same route ignores '
      'the key', () async {
    await boot((r) {
      Object? handle(Request request) {
        final run = ++runs;
        return Response.json({'run': run}).withHeader('etag', '"$run"');
      }

      r.put('/page', handle).idempotent();
      r.match(['GET', 'HEAD', 'POST'], '/both', handle).idempotent();
    });
    Future<Response> put(String etag) =>
        send('/page', method: 'PUT', headers: {'if-match': etag});
    expect((await put('"0"')).headers['etag'], '"1"');
    final repeat = await put('"1"');
    expect(repeat.headers['etag'], '"1"');
    expect(repeat.headers['idempotency-replayed'], 'true');
    expect(runs, 1);
    await send('/both');
    for (final method in ['GET', 'HEAD', 'GET']) {
      final read = await send('/both', method: method, body: null);
      expect(read.status, 200);
      expect(read.headers.has('idempotency-replayed'), isFalse);
    }
    expect(runs, 5);
  });

  group('what is kept', () {
    test('no cookie and no header of the connection', () async {
      await boot(
        (r) => r
            .post(
              '/orders',
              (_) => Response.json({'run': ++runs})
                  .withCookie('session', 'secret')
                  .withHeaders({
                    'x-order': '7',
                    'connection': 'x-hop',
                    'x-hop': '1',
                    'keep-alive': 'timeout=5',
                  }),
            )
            .idempotent(),
      );
      expect((await send('/orders')).headers.has('set-cookie'), isTrue);
      final second = await send('/orders');
      expect(second.headers['idempotency-replayed'], 'true');
      expect(second.headers['x-order'], '7');
      for (final name in ['set-cookie', 'connection', 'x-hop', 'keep-alive']) {
        expect(second.headers.has(name), isFalse, reason: name);
      }
    });

    test('no refusal: the next request runs', () async {
      late int status;
      await boot((r) {
        r
            .post(
              '/orders',
              (_) => Response.json({'run': ++runs}, status: status),
            )
            .idempotent();
        // Rendered as a redirect, as a browser's validation error is with
        // sessions: a refusal all the same.
        r
            .post(
              '/form',
              (_) => runs++ == 0
                  ? throw ValidationException(const {
                      'item': ['Sold out.'],
                    })
                  : 'saved',
            )
            .idempotent();
      });
      for (status in [400, 404, 408, 409, 422, 429]) {
        final key = 'key-$status';
        final before = runs;
        await send('/orders', key: key);
        final again = await send('/orders', key: key);
        expect(again.headers.has('idempotency-replayed'), isFalse);
        expect(runs, before + 2, reason: '$status');
      }
      runs = 0;
      expect((await send('/form')).status, 302);
      expect(await (await send('/form')).bodyText(), 'saved');
    });

    test('a finished request whose answer is a stream or too large is not run '
        'again: a 409 without Retry-After', () async {
      await boot((r) {
        r
            .post(
              '/stream',
              (_) => Response.stream(
                Stream.value(utf8.encode('${++runs}')),
                contentType: 'text/plain',
              ),
            )
            .idempotent();
        r.post('/large', (_) {
          runs++;
          return 'x' * (IdempotentMiddleware.maxStoredBytes + 1);
        }).idempotent();
      });
      for (final path in ['/stream', '/large']) {
        runs = 0;
        expect((await send(path)).status, 200);
        final again = await send(path);
        expect(again.status, 409, reason: path);
        expect(again.headers.has('retry-after'), isFalse);
        expect(
          again.headers['idempotency-replayed'],
          'true',
          reason: 'the client learns that the key is spent',
        );
        expect(runs, 1);
      }
    });

    test('for ttl', () async {
      await boot(
        (r) => r
            .post('/orders', create)
            .idempotent(ttl: const Duration(minutes: 5)),
      );
      addTearDown(Clock.restore);
      Clock.freeze();
      await send('/orders');
      Clock.travel(const Duration(minutes: 4));
      await send('/orders');
      expect(runs, 1);
      Clock.travel(const Duration(minutes: 2));
      await send('/orders');
      expect(runs, 2);
    });
  });

  group('the store', () {
    setUp(
      () =>
          boot((r) => r.post('/orders', create).idempotent(store: 'breakable')),
    );

    /// A 503 that says when to come back.
    Future<void> refused({String key = 'key-1'}) async {
      final response = await send('/orders', key: key);
      expect(response.status, 503);
      expect(response.headers['retry-after'], isNotNull);
      expect(response.headers.has('idempotency-replayed'), isFalse);
    }

    test('out of reach is a 503 before the handler runs', () async {
      await send('/orders');
      store.down.addAll(_Op.values);
      await refused();
      await refused(key: 'key-2');
      expect(runs, 1);
      store.down.clear();
      expect(await json(await send('/orders')), {'order': 1});
    });

    test('whose values cannot be read while its locks work: a repeat and a '
        'new request are a 503, not a run', () async {
      await send('/orders');
      store.down.add(_Op.read);
      await refused();
      await refused(key: 'key-2');
      expect(runs, 1);
      store.down.clear();
      expect(await json(await send('/orders')), {'order': 1});
      expect(await json(await send('/orders', key: 'key-2')), {'order': 2});
    });

    test('whose first read alone fails: a 503, before a lock is '
        'taken', () async {
      await send('/orders');
      store
        ..locks.clear()
        ..failingReads.add(store.reads + 1);
      await refused();
      expect(store.locks, isEmpty);
      expect(runs, 1);
      expect(await json(await send('/orders')), {'order': 1});
    });

    test('whose second read alone fails, under the lock: a 503, and the lock '
        'is free again', () async {
      store.failingReads.add(2);
      await refused();
      expect(store.locks, hasLength(1));
      expect(runs, 0);
      expect(await json(await send('/orders')), {'order': 1});
    });

    test('whose locks fail while its values can be read: the stored answer, '
        'and a 503 for a new request', () async {
      await send('/orders');
      store.down.add(_Op.lock);
      expect(await json(await send('/orders')), {'order': 1});
      await refused(key: 'key-2');
      expect(runs, 1);
    });

    test('that cannot be written after the handler: the client has its '
        'answer, and a repeat waits for the lock', () async {
      store.down.add(_Op.write);
      expect(await json(await send('/orders')), {'order': 1});
      expect((await send('/orders')).status, 409);
      expect(runs, 1);
    });

    test('that refuses the record once is asked again', () async {
      store.failingAdds = 1;
      expect((await send('/orders')).status, 201);
      expect(await json(await send('/orders')), {'order': 1});
      expect(runs, 1);
    });
  });

  group('the route', () {
    test('a retry after a unique rule took the value gets the answer: before '
        'validation, after bindings', () async {
      final taken = <Object?>{};
      await boot(
        (r) => r
            .post('/orders', (request) {
              taken.add(request.validated().toMap()['number']);
              return create(request);
            })
            .rules({
              'number': [
                Rules.required(),
                ClosureRule(
                  (c) => taken.contains(c.value) ? 'taken' : null,
                  name: 'free',
                ),
              ],
            })
            .idempotent(),
      );
      const body = {'number': 7};
      expect((await send('/orders', body: body)).status, 201);
      expect(await json(await send('/orders', body: body)), {'order': 1});
      expect((await send('/orders', key: 'new', body: body)).status, 422);
    });

    test('whose handler deletes what it binds: a repeat gets the 404 of the '
        'binding and does not run, as the guide says', () async {
      final orders = {'7'};
      await boot((r) {
        Response destroy(Request request, String id) {
          runs++;
          orders.remove(id);
          return Response.noContent();
        }

        r
          ..bind('order', (id, _) => orders.contains(id) ? id : null)
          ..delete(
            '/bound/{order}',
            (q) => destroy(q, q.binding<String>('order')),
          ).idempotent()
          ..delete(
            '/plain/{id}',
            (q) => destroy(q, q.param('id')),
          ).idempotent();
      });
      Future<int> delete(String path) async =>
          (await send(path, method: 'DELETE', body: null)).status;
      expect(await delete('/bound/7'), 204);
      expect(await delete('/bound/7'), 404);
      expect(runs, 1);
      expect(await delete('/plain/7'), 204);
      expect(await delete('/plain/7'), 204);
      expect(runs, 2);
    });

    test('route:explain and the route itself show it last', () async {
      await boot(
        (r) => r.post('/orders', create).idempotent().middleware(const [
          'auth',
          'throttle:60,1',
        ]),
      );
      final explained = app.kernel.explain('POST', '/orders');
      final last = explained.middleware.last;
      expect(last.label, 'IdempotentMiddleware');
      expect(last.origin, MiddlewareOrigin.route);
      expect(last.status, MiddlewareStatus.runs);
      final route = explained.route!;
      expect(route.idempotency, isNotNull);
      expect(route.activeMiddlewareEntries.last, isA<IdempotentMiddleware>());
      expect(route.resolvedMiddleware.last, isA<IdempotentMiddleware>());
    });

    test('OpenAPI documents the header and the answers', () async {
      await boot((r) {
        r.post('/orders/{id}', create).idempotent();
        r.post('/strict', create).idempotent(required: true);
        r.post('/plain', create);
      });
      final document = buildOpenApi(app.router.routes);
      Map<String, Object?> post(String path) =>
          ((document['paths']! as Map)[path] as Map)['post']
              as Map<String, Object?>;
      Map<String, Object?> header(String path) =>
          (post(path)['parameters']! as List<Object?>)
              .cast<Map<String, Object?>>()
              .singleWhere((p) => p['in'] == 'header');
      expect(header('/orders/{id}')['name'], 'Idempotency-Key');
      expect(header('/orders/{id}')['required'], isFalse);
      expect(header('/strict')['required'], isTrue);
      final responses = post('/strict')['responses']! as Map<String, Object?>;
      expect(responses.keys, containsAll(['400', '409', '422', '503']));
      expect(post('/plain').containsKey('parameters'), isFalse);
      expect(
        (post('/plain')['responses']! as Map).keys,
        isNot(contains('409')),
      );
    });

    test('a route of reads, a ttl under one second and a lockFor under two '
        'are refused', () {
      final router = Router();
      expect(
        () => router.get('/orders', create).idempotent(),
        throwsArgumentError,
      );
      expect(
        () => router.post('/a', create).idempotent(ttl: Duration.zero),
        throwsArgumentError,
      );
      expect(
        () => router
            .post('/b', create)
            .idempotent(lockFor: const Duration(milliseconds: 1999)),
        throwsArgumentError,
      );
      router
          .post('/c', create)
          .idempotent(
            ttl: const Duration(seconds: 1),
            lockFor: const Duration(seconds: 2),
          );
    });
  });

  test('a full process store that drops an answer before its time says so '
      'once', () async {
    await boot((r) => r.post('/orders', create).idempotent());
    final warnings = <String>[];
    final process = ProcessStore(
      LocalCoordinatorChannel(
        createStandardCoordinator(
          processCacheMaxEntries: 2,
          onWarning: warnings.add,
        ),
      ),
    );
    app.container.make<CacheManager>().extend('process', () => process);
    Future<void> fill() async {
      for (var i = 0; i < 3; i++) {
        await process.put('page:$i', i, ttl: const Duration(hours: 1));
      }
    }

    await fill();
    expect(warnings, isEmpty, reason: 'only pages were dropped');
    await send('/orders');
    expect(await json(await send('/orders')), {'order': 1});
    expect(warnings, isEmpty);
    await fill();
    expect(warnings.single, contains('CACHE_PROCESS_MAX_ENTRIES'));
    expect(await json(await send('/orders')), {'order': 2});
    await fill();
    expect(warnings, hasLength(1));
  });

  test('a store of its own that the isolates or processes do not share is '
      'named', () async {
    await boot((r) {
      r.post('/a', create).idempotent(store: 'memory');
      r.post('/b', create).idempotent(store: 'memory');
      r.post('/c', create).idempotent(store: 'process');
      r.post('/d', create).idempotent();
      r.post('/e', create).idempotent(store: 'file');
    });
    List<String> named(List<IsolateScopedSetting> kept) => [
      for (final one in kept)
        if (one.setting.startsWith('idempotent')) one.setting,
    ];
    expect(named(app.isolateLocalState(4)), ['idempotent(store: memory)']);
    expect(named(app.isolateLocalState(1)), isEmpty);
    expect(named(app.processLocalState(2)), [
      'idempotent(store: memory)',
      'idempotent(store: process)',
    ]);
  });
}
