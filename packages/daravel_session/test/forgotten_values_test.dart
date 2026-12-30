import 'package:daravel_session/daravel_session.dart';
import 'package:test/test.dart';

/// What a request puts into the session and forgets again is nobody's.
void main() {
  test('a forgotten value of a dotted key is not kept', () async {
    final session = Session(
      name: 's',
      handler: ArraySessionHandler(lifetime: const Duration(hours: 1)),
    );
    await session.start();
    WeakReference<Object> forgotten() {
      final value = List<Object?>.filled(1000, 0);
      session
        ..put('temp.data', value)
        ..forget('temp');
      return WeakReference(value);
    }

    final values = [for (var i = 0; i < 20; i++) forgotten()];
    // Until the collector has been by.
    final garbage = <Object>[];
    for (var i = 0; i < 4000; i++) {
      garbage.add(List<int>.filled(20000, i));
      if (garbage.length > 50) {
        garbage.clear();
        await Future<void>.delayed(Duration.zero);
      }
      if (values.every((value) => value.target == null)) {
        break;
      }
    }

    expect(values.where((value) => value.target != null), isEmpty);
    expect(session.exists('temp'), isFalse);
  });
}
