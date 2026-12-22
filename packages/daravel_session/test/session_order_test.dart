import 'dart:async';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// Two requests of one session, one of which gives it a new id: every order
/// their reads and writes of the store can come in.
void main() {
  final login = 'login_web_${'a' * 40}';
  const lifetime = Duration(minutes: 1);

  /// Runs [first] and [second], each with its own [Session] of one login, in
  /// every order, and [check] after each; returns how many there were.
  Future<int> inEveryOrder(
    Future<void> Function(Session session) first,
    Future<void> Function(Session session) second,
    Future<void> Function(ArraySessionHandler store, Session a, Session b)
    check,
  ) async {
    final choices = <int>[];
    var orders = 0;
    while (true) {
      final store = ArraySessionHandler(lifetime: lifetime);
      final made = Session(name: 's', handler: store);
      await made.start();
      made.put(login, 1);
      await made.save();
      final requests = [_Request(store, made.id), _Request(store, made.id)];
      for (final request in requests) {
        await request.session.start();
      }
      requests[0].run(first);
      requests[1].run(second);
      for (var step = 0; ; step++) {
        await Future.wait([for (final r in requests) r.settled]);
        final open = [
          for (final request in requests)
            if (!request.done) request,
        ];
        if (open.isEmpty) {
          break;
        }
        if (step == choices.length) {
          choices.add(0);
        }
        open[choices[step]].step();
        // The last choice there was here: nothing left to vary.
        if (open.length == 1) {
          choices[step] = 1;
        }
      }
      orders++;
      final [a, b] = [for (final request in requests) request.session];
      await check(store, a, b);
      while (choices.isNotEmpty && choices.last == 1) {
        choices.removeLast();
      }
      if (choices.isEmpty) {
        return orders;
      }
      choices.last = 1;
    }
  }

  bool holds(ArraySessionHandler store) =>
      store.payloads.values.any((payload) => payload.contains(login));

  Future<void> move(Session session) async {
    await session.regenerate(destroy: true);
    await session.save();
  }

  Future<void> logout(Session session) async {
    await session.invalidate();
    await session.save();
  }

  test('a logout ends the session whenever it comes', () async {
    final orders = await inEveryOrder(move, logout, (store, moved, _) async {
      expect(holds(store), isFalse);
      final later = Session(name: 's', handler: store, id: moved.id);
      await later.start();
      expect(later.get<Object>(login), isNull);
    });
    expect(orders, greaterThan(50));
  });

  test('also when the id changes twice in one request', () async {
    await inEveryOrder(
      (session) async {
        await session.regenerate(destroy: true);
        await move(session);
      },
      logout,
      (store, _, _) async => expect(holds(store), isFalse),
    );
  });

  test('a move that stopped halfway leaves no second session', () async {
    final store = ArraySessionHandler(lifetime: lifetime);
    final made = Session(name: 's', handler: store);
    await made.start();
    made.put(login, 1);
    await made.save();
    final old = store.payloads[made.id]!;
    final stopped = Session(name: 's', handler: store, id: made.id);
    await stopped.start();
    await stopped.regenerate(destroy: true);
    // As the store is when the old id could not be deleted.
    await store.write(made.id, old);
    final again = Session(name: 's', handler: store, id: made.id);
    await again.start();
    await move(again);
    expect(again.isGone, isFalse);
    expect(store.payloads, isNot(contains(made.id)));
  });

  test('and beside a request that only saves', () async {
    await inEveryOrder(
      (session) => session.save(),
      logout,
      (store, _, _) async => expect(holds(store), isFalse),
    );
  });

  test('of two new ids one always keeps the user', () async {
    var both = 0;
    final orders = await inEveryOrder(move, move, (store, a, b) async {
      final kept = [
        for (final session in [a, b])
          if (store.payloads[session.id]?.contains(login) ?? false) session,
      ];
      expect(kept, isNotEmpty);
      both += kept.length == 2 ? 1 : 0;
      for (final session in [a, b]) {
        expect(session.isGone, !kept.contains(session));
      }
    });
    // Only two that read and write the entry of the old id at the same
    // moment do not find each other.
    expect(both, greaterThan(orders ~/ 2));
  });
}

final class _Request {
  _Request(this._store, String id) {
    session = Session(name: 's', handler: _Steps(_store, _wait), id: id);
  }

  final ArraySessionHandler _store;
  late final Session session;
  bool _stepping = false;
  bool done = false;
  Completer<void> _gate = Completer();
  Completer<void> _settled = Completer();

  /// Completes when the request waits for its next [step], or is [done].
  Future<void> get settled => _settled.future;

  void run(Future<void> Function(Session session) body) {
    _stepping = true;
    unawaited(
      body(session).then((_) {
        done = true;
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
final class _Steps implements ReplacingSessionHandler {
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
