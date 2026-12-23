import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// A request that changes nothing renews its session in the store and does
/// not write it ([RenewingSessionHandler]).
void main() {
  const id = 'ASessionThatIsReadByOneRequestAfterOther';
  const token = '1234567890123456789012345678901234567890';

  /// As Laravel leaves a session after a page.
  Map<String, Object?> page([Map<String, Object?> more = const {}]) => {
    '_token': token,
    '_previous': {'url': 'https://shop.test/a'},
    '_flash': {'old': <Object?>[], 'new': <Object?>[]},
    ...more,
  };

  late _Told store;

  Session session({Encrypter? encrypter}) =>
      Session(name: 's', handler: store, id: id, encrypter: encrypter);

  Future<Session> started(Map<String, Object?> attributes) async {
    store = _Told()..held = phpSerialize(attributes);
    final made = session();
    await made.start();
    return made;
  }

  /// What each of [bodies] makes the store do on its own.
  void expects(
    String how,
    List<String> told,
    Map<String, void Function(Session session)> bodies, [
    Map<String, Object?> more = const {},
  ]) => group(how, () {
    for (final MapEntry(key: name, value: body) in bodies.entries) {
      test(name, () async {
        final request = await started(page(more));
        final before = store.held;
        body(request);
        await request.save();
        expect(store.told, told);
        // Whichever it was, the store holds what 1.32 wrote.
        expect(store.held, phpSerialize(request.all));
        expect(store.held == before, told.single == 'renew');
        expect(request.isGone, isFalse);
      });
    }
  });

  expects(
    'is renewed',
    ['renew'],
    {
      'when nothing was asked of it': (_) {},
      'when it was only read': (s) {
        expect(s.token, token);
        expect(s.has('cart'), isTrue);
        expect(s.exists('gone'), isFalse);
        expect(s.get<int>('cart.items'), 2);
        expect(s.previousUrl, 'https://shop.test/a');
        expect(s.errors, isEmpty);
        expect(s.old<String>('name'), isNull);
      },
      'when a list in it was read and left': (s) =>
          expect(s.get<List<Object?>>('list'), [1]),
      'when all of it was read': (s) => expect(s.all, isNotEmpty),
      'by the page it was at': (s) => s.previousUrl = 'https://shop.test/a',
      'when a value was put that it had': (s) => s
        ..put('cart.items', 2)
        ..put('nothing', null),
      'when a value was changed and changed back': (s) => s
        ..put('cart.items', 3)
        ..put('cart.items', 2),
      'when what it lacks was forgotten': (s) => s.forget('cart.none'),
    },
    {
      'cart': {'items': 2},
      'list': [1],
      'nothing': null,
    },
  );

  expects(
    'is written',
    ['replace'],
    {
      'by another page': (s) => s.previousUrl = 'https://shop.test/b',
      'when a value was put': (s) => s.put('cart.items', 3),
      'when a null was put': (s) => s.put('seen', null),
      'when 2 became 2.5': (s) => s.put('cart.items', 2.5),
      'when a value was forgotten': (s) => s.forget('cart.items'),
      'when a list in it was changed in place': (s) =>
          s.get<List<Object?>>('list')!.add(2),
      'when a map in it was changed in place': (s) =>
          s.get<Map<Object?, Object?>>('cart')!['items'] = 3,
      'when a map was changed through all': (s) =>
          (s.all['cart']! as Map)['items'] = 3,
      'when something was flashed': (s) => s.flash('status', 'saved'),
      'when an empty map was put': (s) => s.put('cart', <String, Object?>{}),
      'when it got a new token': (s) => s.regenerateToken(),
    },
    {
      'cart': {'items': 2},
      'list': [1],
    },
  );

  test('flash data ages: written until it is gone', () async {
    final first = await started(page());
    first.flash('status', 'saved');
    await first.save();
    for (final (told, status) in [
      ('replace', 'saved'), // Shown, and marked as old.
      ('renew', null),
      ('renew', null),
    ]) {
      store.told.clear();
      final next = session();
      await next.start();
      expect(next.get<String>('status'), status);
      await next.save();
      expect(store.told, [told]);
    }
  });

  test('2 and 2.0 are not the same in the store', () async {
    final request = await started(page({'n': 2}));
    request.put('n', 2.0);
    expect(request.all['n'], isA<double>());
  });

  test('one that ended before it was renewed is gone', () async {
    final request = await started(page());
    store.held = null;
    await request.save();
    expect(store.told, ['renew']);
    expect(request.isGone, isTrue);
    expect(store.held, isNull);
  });

  test('what another request wrote meanwhile stays', () async {
    final request = await started(page());
    final written = store.held = phpSerialize(page({'cart': 1}));
    await request.save();
    expect(store.held, written);
  });

  test('a store that cannot renew it gets it written', () async {
    final request = await started(page());
    store.renews = false;
    await request.save();
    expect(store.told, ['renew', 'replace']);
    expect(store.held, phpSerialize(page()));
  });

  test('a session that is new, or has a new id, is written', () async {
    store = _Told();
    final made = session();
    await made.start();
    await made.save();
    expect(store.told, ['write']);
    final moved = await started(page());
    await moved.migrate();
    await moved.save();
    expect(store.told, ['write']);
  });

  test('saved twice, it is compared with what was written last', () async {
    final request = await started(page({'n': 1}));
    request.put('n', 2);
    await request.save();
    request.put('n', 1);
    await request.save();
    expect(store.told, ['replace', 'replace']);
    expect(store.held, phpSerialize(page({'n': 1})));
  });

  test('a store that is gone: no change is lost, and that is said', () async {
    for (final (changes, lost) in [(false, false), (true, true)]) {
      final request = await started(page());
      if (changes) {
        request.put('n', 1);
      }
      store.gone = true;
      await expectLater(
        request.save(),
        throwsA(isA<ServiceUnavailableHttpException>()),
      );
      expect(store.told, hasLength(1));
      expect(request.lostChanges(), lost);
    }
  });

  test('an encrypted one is renewed, and written again while an older key '
      'is still taken', () async {
    List<int> key(int byte) => List.filled(32, byte);
    final old = Encrypter(key(1));
    for (final (encrypter, told) in [
      (old, 'renew'),
      (Encrypter(key(2), previousKeys: [key(1)]), 'replace'),
    ]) {
      store = _Told()..held = await old.encrypt(phpSerialize(page()));
      final request = session(encrypter: encrypter);
      await request.start();
      expect(request.token, token);
      await request.save();
      expect(store.told, [told]);
      expect(
        await Encrypter(encrypter.key).decrypt<String>(store.held!),
        phpSerialize(page()),
      );
    }
  });

  test('a JSON session is renewed as it is', () async {
    final text = jsonEncode(page());
    store = _Told()..held = text;
    final request = session();
    await request.start();
    expect(request.all['_token'], token);
    await request.save();
    expect(store.told, ['renew']);
    expect(store.held, text);
  });
}

/// One session, and what was asked of the store after it was read.
final class _Told implements RenewingSessionHandler {
  String? held;
  bool renews = true;
  bool gone = false;
  final List<String> told = [];

  void _tell(String what) {
    told.add(what);
    if (gone) {
      throw ServiceUnavailableHttpException('Service Unavailable', 'gone');
    }
  }

  @override
  Future<String?> read(String id) async => held;

  @override
  Future<bool?> renew(String id) async {
    _tell('renew');
    return renews ? held != null : null;
  }

  @override
  Future<bool> replace(String id, String payload, {Request? request}) async {
    _tell('replace');
    if (held == null) {
      return false;
    }
    held = payload;
    return true;
  }

  @override
  Future<void> write(String id, String payload, {Request? request}) async {
    _tell('write');
    held = payload;
  }

  @override
  Future<bool> remove(String id) async => true;

  @override
  Future<void> destroy(String id) async {}

  @override
  Future<void> gc(Duration lifetime) async {}
}
