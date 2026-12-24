import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_session/src/session.dart' show SessionOutage;
import 'package:test/test.dart';

/// Requests of one session that give it a new id, or end it: every order
/// their reads and writes of the store can come in.
void main() {
  final login = 'login_web_${'a' * 40}';
  final admin = 'login_admin_${'a' * 40}';
  const lifetime = Duration(minutes: 1);

  bool holds(ArraySessionHandler store, [String? id]) => id == null
      ? store.payloads.keys.any((id) => holds(store, id))
      : [login, admin].any(store.payloads[id]?.contains ?? (_) => false);

  Future<(ArraySessionHandler, String)> loggedIn({bool both = false}) async {
    final store = ArraySessionHandler(lifetime: lifetime);
    final made = Session(name: 's', handler: store);
    await made.start();
    made.put(login, 1);
    if (both) {
      made.put(admin, 2);
    }
    await made.save();
    return (store, made.id);
  }

  /// Runs [bodies], each with its own [Session] of one login, in every order,
  /// after [before], and [check] after each, with the requests as they ended;
  /// returns how many there were. Longer ones have millions of them: with
  /// [interruptions] only those where that many times at most a request has to
  /// wait for another between two of its own accesses. With [both] a user of
  /// a second guard is logged in too.
  Future<int> inEveryOrder(
    List<Future<void> Function(Session session)> bodies,
    void Function(ArraySessionHandler store, List<_Request> ended) check, {
    Future<void> Function(Session session)? before,
    int? interruptions,
    bool both = false,
  }) async {
    // At every step: which of how many went on.
    final choices = <(int, int)>[];
    var orders = 0;
    while (true) {
      final (store, id) = await loggedIn(both: both);
      final first = Session(name: 's', handler: store, id: id);
      final requests = [for (final body in bodies) _Request(store, id, body)];
      for (final session in [first, for (final r in requests) r.session]) {
        await session.start();
      }
      await before?.call(first);
      final ended = <_Request>[];
      for (final request in requests) {
        request.run(() => ended.add(request));
      }
      _Request? last;
      var left = interruptions ?? -1;
      for (var step = 0; ; step++) {
        for (final request in requests) {
          await request.settled;
        }
        final open = [
          for (final request in requests)
            if (!ended.contains(request)) request,
        ];
        if (open.isEmpty) {
          break;
        }
        final goesOn = open.contains(last);
        if (goesOn && left == 0) {
          open.removeWhere((request) => request != last);
        }
        if (step == choices.length) {
          choices.add((0, open.length));
        }
        final next = open[choices[step].$1];
        if (goesOn && next != last) {
          left--;
        }
        (last = next).step();
      }
      orders++;
      check(store, ended);
      while (choices.isNotEmpty && choices.last.$1 == choices.last.$2 - 1) {
        choices.removeLast();
      }
      if (choices.isEmpty) {
        return orders;
      }
      final (choice, of) = choices.removeLast();
      choices.add((choice + 1, of));
    }
  }

  Future<void> move(Session session) async {
    await session.regenerate(destroy: true);
    await session.save();
  }

  Future<void> copy(Session session) async {
    await session.regenerate();
    await session.save();
  }

  Future<void> logout(Session session) async {
    await session.invalidate();
    await session.save();
  }

  /// `guard.logout()` of one guard, and what a route does after it.
  Future<void> Function(Session) leave(
    String guard,
    Future<void> Function(Session session) then,
  ) => (session) async {
    session.forget(guard);
    await session.migrate(destroy: true);
    await then(session);
  };
  final logoutOfTwo = leave(login, logout);
  final logoutOneByOne = leave(
    login,
    leave(admin, (session) => session.save()),
  );

  /// A request that ends after the logout does not bring the user back.
  void endedByLogout(ArraySessionHandler store, List<_Request> ended) {
    final at = ended.indexWhere(
      (request) => [logout, logoutOfTwo, logoutOneByOne].contains(request.body),
    );
    for (final request in ended.skip(at)) {
      expect(holds(store, request.session.id), isFalse);
    }
  }

  test('a logout ends a session that moves, whenever it comes', () async {
    final orders = await inEveryOrder([
      move,
      logout,
    ], (store, _) => expect(holds(store), isFalse));
    expect(orders, greaterThan(50));
  });

  test('also with two guards, logged out one after the other', () async {
    for (final body in [logoutOfTwo, logoutOneByOne]) {
      for (final other in [
        move,
        leave(admin, (session) => session.save()),
        (Session session) => session.save(),
      ]) {
        await inEveryOrder(
          [other, body],
          endedByLogout,
          both: true,
          interruptions: 4,
        );
      }
      await inEveryOrder(
        [move, move, body],
        endedByLogout,
        both: true,
        interruptions: 2,
      );
    }
  });

  test('a session with an old password ends, and not where it moved', () async {
    Future<void> stale(Session session) async {
      await session.endHere();
      await session.save();
    }

    var stayed = 0;
    await inEveryOrder([move, stale], (store, ended) {
      for (final request in ended) {
        if (request.body == stale) {
          expect(holds(store, request.session.id), isFalse);
        } else if (!request.session.isGone) {
          // The request that changed the password: its session goes on.
          expect(holds(store, request.session.id), isTrue);
          stayed++;
        }
      }
    });
    expect(stayed, isPositive);
    for (final other in [logout, (Session session) => session.save()]) {
      await inEveryOrder([
        other,
        stale,
      ], (store, _) => expect(holds(store), isFalse));
    }
  });

  test('also when the id changes twice in one request', () async {
    await inEveryOrder(
      [
        (session) async {
          await session.regenerate(destroy: true);
          await move(session);
        },
        logout,
      ],
      (store, _) => expect(holds(store), isFalse),
      interruptions: 5,
    );
  });

  test('and beside a request that only saves', () async {
    await inEveryOrder([
      (session) => session.save(),
      logout,
    ], (store, _) => expect(holds(store), isFalse));
  });

  test('a new id beside the old one does not outlive a logout', () async {
    await inEveryOrder([copy, logout], endedByLogout);
  });

  test('two slow requests after a logout stay without the user', () async {
    for (final bodies in [
      [move, move],
      [move, copy],
    ]) {
      await inEveryOrder(
        bodies,
        (store, _) => expect(holds(store), isFalse),
        before: logout,
        interruptions: 3,
      );
    }
  });

  test('nor do they beside it', () async {
    for (final other in [move, copy]) {
      await inEveryOrder(
        [move, other, logout],
        endedByLogout,
        interruptions: 3,
      );
    }
  });

  test('of two new ids one always keeps the user', () async {
    await inEveryOrder([move, move], (store, ended) {
      final kept = [
        for (final request in ended)
          if (holds(store, request.session.id)) request,
      ];
      expect(kept, isNotEmpty);
      for (final request in ended) {
        expect(request.session.isGone, !kept.contains(request));
      }
    });
  });

  test('a store that fails during a move brings nobody back', () async {
    for (var works = 0; ; works++) {
      final (store, id) = await loggedIn();
      var left = 1 << 30;
      final moving = Session(
        name: 's',
        handler: _Steps(store, () async {
          if (left-- <= 0) {
            throw StateError('down');
          }
        }),
        id: id,
      );
      final [leaving, late] = [
        for (var i = 0; i < 2; i++) Session(name: 's', handler: store, id: id),
      ];
      for (final session in [moving, leaving, late]) {
        await session.start();
      }
      left = works;
      var failed = false;
      try {
        await move(moving);
      } on StateError {
        failed = true;
      }
      await logout(leaving);
      await move(late);
      expect(holds(store), isFalse, reason: 'failed after $works');
      if (!failed) {
        expect(works, greaterThan(3));
        break;
      }
    }
  });

  Future<String> loggedInAt(SessionHandler handler) async {
    final made = Session(name: 's', handler: handler);
    await made.start();
    made.put(login, 1);
    await made.save();
    return made.id;
  }

  for (final (name, make) in <(String, SessionHandler Function(String))>[
    (
      'cache store',
      (path) => CacheSessionHandler(
        CacheRepository(FileStore(path)),
        lifetime: lifetime,
      ),
    ),
    ('driver', (path) => FileSessionHandler(path, lifetime: lifetime)),
  ]) {
    test('the file $name has one winner too', () async {
      final base = Directory.systemTemp.createTempSync('daravel_order');
      addTearDown(() => base.deleteSync(recursive: true));
      final handler = make(base.path);
      for (var i = 0; i < 200; i++) {
        final id = await loggedInAt(handler);
        final [moving, leaving] = [
          for (var i = 0; i < 2; i++)
            Session(name: 's', handler: handler, id: id),
        ];
        await moving.start();
        await leaving.start();
        // Not the save: there this store looks and writes in two steps.
        await Future.wait([moving.regenerate(destroy: true), logout(leaving)]);
        final kept = await handler.read(moving.id) ?? '';
        expect(kept, isNot(contains(login)), reason: 'round $i');
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }

  test('a mark that cannot be read is not a missing one', () async {
    final store = _Dropping(MemoryStore());
    final handler = CacheSessionHandler(
      CacheRepository(store),
      lifetime: lifetime,
    );
    final id = await loggedInAt(handler);
    final [moving, leaving] = [
      for (var i = 0; i < 2; i++) Session(name: 's', handler: handler, id: id),
    ];
    await moving.start();
    await leaving.start();
    store.afterForget = () async {
      await logout(leaving);
      store.unreadable = '${sha1.convert(utf8.encode('ended:$id'))}';
    };
    await expectLater(moving.regenerate(destroy: true), throwsA(anything));
    store.unreadable = null;
    await moving.save();
    expect(moving.isGone, isTrue);
  });
}

final class _Request {
  _Request(this._store, String id, this.body) {
    session = Session(name: 's', handler: _Steps(_store, _wait), id: id);
  }

  final ArraySessionHandler _store;
  final Future<void> Function(Session session) body;
  late final Session session;
  bool _stepping = false;
  Completer<void> _gate = Completer();
  Completer<void> _settled = Completer();

  /// Completes when the request waits for its next [step], or has ended.
  Future<void> get settled => _settled.future;

  void run(void Function() ended) {
    _stepping = true;
    unawaited(
      body(session).then((_) {
        ended();
        _settled.complete();
      }, onError: _settled.completeError),
    );
  }

  /// Lets the request make its next access to the store.
  void step() {
    final gate = _gate;
    _gate = Completer();
    _settled = Completer();
    gate.complete();
  }

  Future<void> _wait() async {
    if (_stepping) {
      _settled.complete();
      await _gate.future;
    }
  }
}

/// [_store], with a wait before each access.
final class _Steps implements RenewingSessionHandler {
  _Steps(this._store, this._wait);

  final ArraySessionHandler _store;
  final Future<void> Function() _wait;

  @override
  Future<String?> read(String id) async {
    await _wait();
    return _store.read(id);
  }

  @override
  Future<void> write(String id, String payload, {Request? request}) async {
    await _wait();
    return _store.write(id, payload);
  }

  @override
  Future<bool> renew(String id) async {
    await _wait();
    return _store.renew(id);
  }

  @override
  Future<bool> replace(String id, String payload, {Request? request}) async {
    await _wait();
    return _store.replace(id, payload);
  }

  @override
  Future<void> destroy(String id) async {
    await remove(id);
  }

  @override
  Future<bool> remove(String id) async {
    await _wait();
    return _store.remove(id);
  }

  @override
  Future<void> gc(Duration lifetime) async {}
}

/// [_store] as Redis when the connection drops: a plain read is a miss, a
/// strict one throws.
final class _Dropping implements StrictReadCacheStore {
  _Dropping(this._store);

  final MemoryStore _store;
  String? unreadable;
  Future<void> Function()? afterForget;

  @override
  Future<Object?> get(String key) async =>
      key == unreadable ? null : _store.get(key);

  @override
  Future<Object?> getStrict(String key) async =>
      key == unreadable ? throw StateError('dropped') : _store.get(key);

  @override
  Future<void> put(String key, Object? value, {Duration? ttl}) =>
      _store.put(key, value, ttl: ttl);

  @override
  Future<bool> forget(String key) async {
    final held = await _store.forget(key);
    final after = afterForget;
    afterForget = null;
    await after?.call();
    return held;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
