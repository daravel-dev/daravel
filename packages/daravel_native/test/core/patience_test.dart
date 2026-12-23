import 'package:daravel_native/src/core/patience.dart';
import 'package:test/test.dart';

/// How many times in a row [patience] does without.
int _without(Patience patience) {
  var turns = 0;
  while (!patience.mayWait()) {
    turns++;
  }
  return turns;
}

void main() {
  test('waits as long as something comes', () {
    final patience = Patience();
    for (var i = 0; i < 100; i++) {
      expect(patience.mayWait(), isTrue);
      patience.ended(came: true);
    }
  });

  test('does without for longer after each wait for nothing, up to 64', () {
    final patience = Patience();
    final pauses = [
      for (var i = 0; i < 9; i++)
        () {
          patience.ended(came: false);
          return _without(patience);
        }(),
    ];
    expect(pauses, [1, 2, 4, 8, 16, 32, 64, 64, 64]);
  });

  test('starts afresh once something came', () {
    final patience = Patience();
    for (var i = 0; i < 5; i++) {
      patience.ended(came: false);
      _without(patience);
    }
    patience.ended(came: true);
    expect(patience.mayWait(), isTrue);
    patience.ended(came: false);
    expect(_without(patience), 1);
  });
}
