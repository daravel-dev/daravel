import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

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
}
