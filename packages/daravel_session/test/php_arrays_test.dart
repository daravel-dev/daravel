import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

import '../../daravel/test/support/growth.dart';

/// A PHP array is a list or a map here, whichever its keys make it: the
/// session reads and changes both as Laravel's `Arr` does.
void main() {
  late ArraySessionHandler handler;

  setUp(
    () => handler = ArraySessionHandler(lifetime: const Duration(hours: 1)),
  );

  Future<Session> open(String id) async {
    final session = Session(name: 's', handler: handler, id: id);
    await session.start();
    return session;
  }

  /// The session after a request that did [change].
  Future<Session> after(void Function(Session session) change) async {
    final session = Session(name: 's', handler: handler);
    await session.start();
    change(session);
    await session.save();
    return open(session.id);
  }

  group('a number in a dotted key is a place in a list', () {
    Future<Session> cart() => after(
      (session) => session.put('cart', [
        {'sku': 'a', 'qty': 1},
        {'sku': 'b', 'qty': 1},
      ]),
    );

    test('get, has and exists', () async {
      final session = await cart();
      expect(session.get<String>('cart.1.sku'), 'b');
      expect(session.has('cart.0'), isTrue);
      expect(session.exists('cart.2'), isFalse);
      expect(session.exists('cart.-1'), isFalse);
      expect(session.exists('cart.01'), isFalse);
    });

    test('put changes that item and keeps the others', () async {
      final session = await cart();
      session.put('cart.1.qty', 3);
      expect(session.all['cart'], [
        {'sku': 'a', 'qty': 1},
        {'sku': 'b', 'qty': 3},
      ]);
    });

    test('put behind the last one appends, further on it leaves a gap, and a '
        'name goes beside the numbers', () async {
      final session = await after((session) => session.put('n', ['a', 'b']));
      session.put('n.2', 'c');
      expect(session.all['n'], ['a', 'b', 'c']);
      session.put('n.7', 'd');
      expect(session.all['n'], {'0': 'a', '1': 'b', '2': 'c', '7': 'd'});
      session
        ..put('m', ['a'])
        ..put('m.x', 'b');
      expect(session.all['m'], {'0': 'a', 'x': 'b'});
    });

    test('forget takes that item out, and the others keep their '
        'numbers', () async {
      final session = await cart();
      session.forget('cart.0');
      expect(session.all['cart'], {
        '1': {'sku': 'b', 'qty': 1},
      });
      session.forget('cart.1.qty');
      expect(session.all['cart'], {
        '1': {'sku': 'b'},
      });
    });

    test('put and forget change the session, not the maps in what the '
        'application gave it', () async {
      final session = await after((_) {});
      final cart = [
        {'sku': 'a', 'qty': 1},
      ];
      final user = {
        'address': {'city': 'Denpasar'},
      };
      session
        ..put('cart', cart)
        ..put('cart.0.qty', 2)
        ..forget('cart.0.sku')
        ..put('user', user)
        ..put('user.address.city', 'Ubud')
        ..put('const', const [
          {'qty': 1, 'sku': 'a'},
        ])
        ..put('const.0.qty', 2)
        ..forget('const.0.sku');
      expect(session.all['cart'], [
        {'qty': 2},
      ]);
      expect(session.get<String>('user.address.city'), 'Ubud');
      expect(session.all['const'], [
        {'qty': 2},
      ]);
      expect(cart, [
        {'sku': 'a', 'qty': 1},
      ]);
      expect(user, {
        'address': {'city': 'Denpasar'},
      });
    });

    // Each way in which the application gets a map or a list of the session.
    for (final (name, read) in <(String, Object? Function(Session))>[
      ('get', (session) => session.get<Object>('user.address')),
      (
        'get of what is around it',
        (session) => (session.get<Map<String, Object?>>('user')!)['address'],
      ),
      (
        'all',
        (session) => (session.all['user']! as Map<String, Object?>)['address'],
      ),
      (
        'old',
        (session) {
          session.put('_old_input', <String, Object?>{});
          for (final MapEntry(:key, :value) in const {
            'city': 'Ubud',
            'tags': ['a', 'b'],
          }.entries) {
            session.put('_old_input.address.$key', value);
          }
          return session.old<Object>('address');
        },
      ),
    ]) {
      test('what $name gave does not change with a later put, forget or '
          'push', () async {
        final session = await after((_) {});
        session
          ..put('user.address.city', 'Ubud')
          ..put('user.address.tags', ['a'])
          ..put('user.address.tags.1', 'b');
        final given = read(session);
        final at = name == 'old' ? '_old_input.address' : 'user.address';
        session
          ..put('$at.city', 'Kuta')
          ..put('$at.zip', '80571')
          ..put('$at.tags.0', 'x')
          ..forget('$at.tags.1')
          ..push('$at.tags', 'y')
          ..put('$at.tags.0', 'z')
          ..forget('$at.city');
        expect(given, {
          'city': 'Ubud',
          'tags': ['a', 'b'],
        });
        expect(session.get<Object>(at), {
          'zip': '80571',
          'tags': ['z', 'y'],
        });
      });
    }

    // A cart that is filled item by item: each put copied all that was there.
    for (final (name, run) in <(String, void Function(Session, int))>[
      (
        'puts into a map',
        (session, n) {
          for (var i = 0; i < n; i++) {
            session.put('cart.p$i', i);
          }
        },
      ),
      (
        'puts into the maps of a list, with reads of what is in them',
        (session, n) {
          for (var i = 0; i < n; i++) {
            session.put('cart.$i.qty', i);
            session.get<int>('cart.$i.qty');
          }
        },
      ),
      (
        'puts and forgets',
        (session, n) {
          for (var i = 0; i < n; i++) {
            session.put('cart.p$i', i);
          }
          for (var i = 0; i < n; i++) {
            session.forget('cart.p$i');
          }
        },
      ),
    ]) {
      test('many $name are linear work', () async {
        await expectLinear(
          8000,
          (n) => () {
            final session = Session(name: 's', handler: handler);
            run(session..put('cart', const <Object?>[]), n);
            return session;
          },
        );
      });
    }

    test('a list that takes no change is left as it is', () async {
      final session = await after((_) {});
      final given = List<Object?>.unmodifiable(['a', 'b']);
      final numbers = <int>[1, 2];
      session
        ..put('given', given)
        ..put('given.0', 'x')
        ..put('numbers', numbers)
        ..put('numbers.0', 'x');
      expect(session.all['given'], ['x', 'b']);
      expect(session.all['numbers'], ['x', 2]);
      expect(given, ['a', 'b']);
      expect(numbers, [1, 2]);
    });
  });

  group('a list that Laravel left with a gap', () {
    // unset($list[0]) in PHP, or array_unique() over a flash key kept twice
    // (Store::mergeNewFlashes): the keys are not 0, 1, 2, ... any more.
    const id = 'SessionWrittenByLaravelOfFortyCharacters';

    Future<Session> stored(String payload) async {
      await handler.write(id, payload);
      return open(id);
    }

    test('push adds to it, behind the highest number', () async {
      final session = await stored(
        'a:2:{s:6:"_token";s:1:"t";s:4:"cart";a:2:{i:1;s:1:"b";i:4;s:1:"e";}}',
      );
      session.push('cart', 'f');
      expect(session.all['cart'], {'1': 'b', '4': 'e', '5': 'f'});
    });

    test('push goes on behind a number of ten digits and more', () async {
      // The ids of rows, say: $cart[$product->id] = ...
      for (final (last, next, after) in const [
        (999999999, '1000000000', '1000000001'),
        (198001012005011001, '198001012005011002', '198001012005011003'),
      ]) {
        final session = await stored(
          'a:2:{s:6:"_token";s:1:"t";s:4:"cart";a:1:{i:$last;s:1:"a";}}',
        );
        session
          ..push('cart', 'b')
          ..push('cart', 'c');
        expect(session.all['cart'], {'$last': 'a', next: 'b', after: 'c'});
      }
    });

    test('push behind the largest number there is refuses, as PHP '
        'does', () async {
      final session = await stored(
        'a:2:{s:6:"_token";s:1:"t";s:4:"cart";'
        'a:1:{i:9223372036854775806;s:1:"a";}}',
      );
      session.push('cart', 'b');
      expect(
        () => session.push('cart', 'c'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('next element is already occupied'),
          ),
        ),
      );
      expect(session.all['cart'], {
        '9223372036854775806': 'a',
        '9223372036854775807': 'b',
      });
    });

    test('push looks at every number, whatever their order', () async {
      final session = await stored(
        'a:2:{s:6:"_token";s:1:"t";s:4:"cart";a:3:{i:1000000000;s:1:"b";'
        'i:999999999;s:1:"a";s:4:"note";s:1:"n";}}',
      );
      session.push('cart', 'c');
      expect(session.all['cart'], {
        '1000000000': 'b',
        '999999999': 'a',
        'note': 'n',
        '1000000001': 'c',
      });
    });

    test('flash data in it is shown once and then forgotten', () async {
      final session = await stored(
        'a:4:{s:6:"_token";s:1:"t";s:6:"status";s:5:"Saved";s:4:"note";'
        's:2:"Hi";s:6:"_flash";a:2:{s:3:"old";a:0:{}s:3:"new";'
        'a:2:{i:0;s:6:"status";i:2;s:4:"note";}}}',
      );
      expect(session.get<String>('status'), 'Saved');
      await session.save();

      final next = await open(id);
      expect(next.get<String>('note'), 'Hi', reason: 'the page after it');
      await next.save();

      final last = await open(id);
      expect(last.has('status'), isFalse);
      expect(last.has('note'), isFalse);
    });

    test('flash data in it can be kept, beside what this request '
        'flashes', () async {
      final session = await stored(
        'a:4:{s:6:"_token";s:1:"t";s:6:"status";s:5:"Saved";s:4:"note";'
        's:2:"Hi";s:6:"_flash";a:2:{s:3:"new";a:0:{}s:3:"old";'
        'a:2:{i:0;s:6:"status";i:2;s:4:"note";}}}',
      );
      session
        ..flash('more', 1)
        ..reflash();
      await session.save();
      final next = await open(id);
      expect(next.get<String>('status'), 'Saved');
      expect(next.get<String>('note'), 'Hi');
      expect(next.get<int>('more'), 1);
      await next.save();
      expect((await open(id)).has('note'), isFalse);
    });
  });

  test('old() takes a dotted key into the input', () async {
    final session = await after(
      (session) => session.flash('_old_input', {
        'user': {'name': 'Jo'},
        'items': [
          {'qty': '2'},
        ],
        'a.b': 'its own name',
      }),
    );
    expect(session.old<String>('user.name'), 'Jo');
    expect(session.old<String>('items.0.qty'), '2');
    expect(session.old<String>('a.b'), 'its own name');
    expect(session.old<String>('user.mail', 'none'), 'none');
  });

  test('remember() takes a null for nothing', () async {
    final session = await after((session) => session.put('visits', null));
    expect(session.remember<int>('visits', () => 1), 1);
    expect(session.get<int>('visits'), 1);
  });

  test('a session in which Laravel keeps an enum is read, and written back '
      'as it was', () async {
    // The same case twice: PHP writes the second as the first one again.
    const id = 'SessionWrittenByLaravelOfFortyCharacters';
    const locales = r's:7:"locales";a:2:{i:0;E:13:"App\Locale:En";i:1;r:4;}';
    await handler.write(
      id,
      'a:4:{s:6:"_token";s:1:"t";$locales'
      's:50:"login_web_59ba36addc2b2f9401580f014c7f58ea4e30989d";i:7;'
      's:6:"_flash";a:2:{s:3:"old";a:0:{}s:3:"new";a:0:{}}}',
    );
    final session = await open(id);
    expect(
      session.get<int>('login_web_59ba36addc2b2f9401580f014c7f58ea4e30989d'),
      7,
    );
    session.put('seen', true);
    await session.save();
    expect(
      handler.payloads[id],
      contains(r'E:13:"App\Locale:En";i:1;E:13:"App\Locale:En";'),
    );
  });
}
