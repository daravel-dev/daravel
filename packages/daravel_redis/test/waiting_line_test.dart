import 'dart:async';
import 'dart:math';

import 'package:daravel_redis/src/waiting_line.dart';
import 'package:test/test.dart';

void main() {
  test('places first, then the line in its order', () async {
    final line = WaitingLine(2);
    final entered = <int>[];
    for (var i = 0; i < 5; i++) {
      unawaited(line.enter(Duration.zero).then((_) => entered.add(i)));
    }
    await pumpEventQueue();
    expect(entered, [0, 1]);
    expect((line.taken, line.waiting), (2, 3));
    line.leave();
    // Who asks now is behind those who wait.
    unawaited(line.enter(Duration.zero).then((_) => entered.add(5)));
    await pumpEventQueue();
    expect(entered, [0, 1, 2]);
    for (var i = 0; i < 3; i++) {
      line.leave();
    }
    await pumpEventQueue();
    expect(entered, [0, 1, 2, 3, 4, 5]);
    line
      ..leave()
      ..leave();
    expect((line.taken, line.waiting), (0, 0));
  });

  test('who has waited long enough goes, and holds nothing', () async {
    final line = WaitingLine(1);
    expect(await line.enter(Duration.zero), isTrue);
    final gives = line.enter(const Duration(milliseconds: 10));
    final stays = line.enter(const Duration(seconds: 10));
    expect(await gives, isFalse);
    expect((line.taken, line.waiting), (1, 1));
    line.leave();
    expect(await stays, isTrue);
    line.leave();
    expect((line.taken, line.waiting), (0, 0));
  });

  test('closed, it has an error for who waits and who comes', () async {
    final line = WaitingLine(1);
    await line.enter(Duration.zero);
    final waits = expectLater(line.enter(Duration.zero), throwsA('closed'));
    line.close('closed');
    await waits;
    await expectLater(line.enter(Duration.zero), throwsA('closed'));
    line.leave();
    expect((line.taken, line.waiting), (0, 0));
  });

  test('no place is lost, whatever comes in whatever order', () async {
    for (var seed = 0; seed < 20; seed++) {
      final random = Random(seed);
      final line = WaitingLine(8);
      var inside = 0;
      Future<void> visit() async {
        final limit = Duration(milliseconds: random.nextInt(6));
        if (!await line.enter(limit)) {
          return;
        }
        inside++;
        expect(inside, lessThanOrEqualTo(8));
        await Future<void>.delayed(Duration(milliseconds: random.nextInt(4)));
        inside--;
        line.leave();
      }

      final visits = <Future<void>>[];
      for (var i = 0; i < 200; i++) {
        visits.add(visit());
        if (random.nextInt(10) == 0) {
          await Future<void>.delayed(Duration(milliseconds: random.nextInt(3)));
        }
      }
      await Future.wait(visits);
      expect((line.taken, line.waiting), (0, 0), reason: 'seed $seed');
    }
  });
}
