/// Who is refused when their turn on the event loop comes, and who as they
/// come: a burst is served whole, and in a storm nobody waits for longer than
/// one and a half times the limit.
library;

import 'package:daravel/src/http/loop_patience.dart';
import 'package:test/test.dart';

void main() {
  const limit = 100;
  late LoopPatience patience;
  setUp(() => patience = LoopPatience(limit));

  /// Whether one that came at [came] is refused when its turn is at [now].
  bool refuses({required int came, required int now}) {
    final isRefused = patience.refuses(now - came, now);
    patience.hadTurn(now - came, now);
    return isRefused;
  }

  /// Whether the line whose first one came at [first] is known for that of a
  /// storm at [now].
  bool isStorm({required int first, required int now}) =>
      patience.isStorm(now - first, now);

  test('a burst that is over within three times the limit is served '
      'whole', () {
    for (var now = 1000; now <= 1300; now += 10) {
      expect(refuses(came: 1000, now: now), isFalse, reason: 'at $now');
    }
    expect(refuses(came: 1000, now: 1301), isTrue);
  });

  test('once a line has stood for longer, nobody in it is served who has '
      'waited for longer than one and a half times the limit', () {
    // Twice as many come as have their turn.
    for (var now = 10; now <= 300; now += 10) {
      expect(refuses(came: (now - 10) ~/ 2, now: now), isFalse);
    }
    expect(refuses(came: 151, now: 302), isTrue);
    expect(refuses(came: 152, now: 302), isFalse);
    // However long it goes on.
    for (var now = 310; now < 5000; now += 10) {
      expect(refuses(came: now - 151, now: now), isTrue);
      expect(refuses(came: now - 150, now: now), isFalse);
    }
  });

  test('from then on, it is known for the line of a storm', () {
    // Twice as many come as have their turn.
    for (var now = 10; now <= 300; now += 10) {
      expect(refuses(came: (now - 10) ~/ 2, now: now), isFalse);
      expect(isStorm(first: now ~/ 2, now: now), isFalse);
    }
    // One had to wait for longer than the limit when the line had stood for
    // longer than a burst: whether it is served or not.
    expect(refuses(came: 201, now: 302), isFalse);
    expect(isStorm(first: 210, now: 302), isTrue);
    // Also once they wait for less, as fewer are let in.
    for (var now = 310; now < 5000; now += 10) {
      expect(refuses(came: now - 90, now: now), isFalse);
      expect(isStorm(first: now - 89, now: now), isTrue);
    }
  });

  test('it is not while no one in it had to wait for longer than the '
      'limit', () {
    // As many clients as the worker answers within the limit, each of whom
    // comes again at once: for as long as they like.
    for (var now = 100; now < 5000; now += 10) {
      expect(refuses(came: now - 100, now: now), isFalse);
      expect(isStorm(first: now - 99, now: now), isFalse);
    }
  });

  test('nor is the next line, once that of the storm is over', () {
    void storm(int from) {
      for (var now = from; now <= from + 400; now += 10) {
        refuses(came: from, now: now);
      }
    }

    storm(1000);
    expect(isStorm(first: 1399, now: 1410), isTrue);
    // The first of the line came after the last one had their turn.
    expect(isStorm(first: 1400, now: 1700), isFalse);
    expect(refuses(came: 1400, now: 1700), isFalse);
    expect(isStorm(first: 1410, now: 1701), isFalse);
    // Or one in it hardly waited.
    storm(2000);
    expect(isStorm(first: 2390, now: 2401), isTrue);
    expect(isStorm(first: 2392, now: 2401), isFalse);
    expect(refuses(came: 2392, now: 2401), isFalse);
    expect(isStorm(first: 2393, now: 2500), isFalse);
  });

  test('a line is over once somebody comes after the last of it had their '
      'turn', () {
    for (var now = 0; now <= 400; now += 10) {
      refuses(came: 0, now: now);
    }
    // One came before that: it is the same line.
    expect(refuses(came: 399, now: 550), isTrue);
    expect(refuses(came: 550, now: 850), isFalse);
    expect(refuses(came: 551, now: 851), isTrue);
  });

  test('a line in which nobody waits for long is no storm, however long it '
      'goes on', () {
    // Each came before the last one had its turn, as on a busy worker.
    for (var now = 1000; now < 100000; now += 2) {
      expect(refuses(came: now - 9, now: now), isFalse);
    }
    // Then something holds up the loop, once.
    for (var now = 100190; now < 100290; now += 10) {
      expect(refuses(came: 99990, now: now), isFalse, reason: 'at $now');
    }
    expect(refuses(came: 99990, now: 100290), isTrue);
  });

  test('one that has waited for longer than a burst may take is refused, if '
      'nobody had a turn meanwhile', () {
    expect(refuses(came: 1000, now: 1301), isTrue);
    expect(refuses(came: 1150, now: 1301), isTrue);
    expect(refuses(came: 1151, now: 1301), isFalse);
  });

  test('a question before the turn changes nothing', () {
    void ask(int now) {
      for (final waited in [0, 50, 151, 400]) {
        patience
          ..refuses(waited, now)
          ..isStorm(waited, now);
      }
    }

    // Twice as many come as have their turn; each is asked about as it comes.
    for (var now = 10; now <= 300; now += 10) {
      ask(now);
      expect(refuses(came: (now - 10) ~/ 2, now: now), isFalse);
      ask(now);
    }
    expect(patience.refuses(151, 302), isTrue);
    expect(isStorm(first: 151, now: 302), isFalse);
    expect(refuses(came: 151, now: 302), isTrue);
    expect(refuses(came: 152, now: 302), isFalse);
  });

  test('those that do not wait are never refused', () {
    for (var now = 0; now < 1000; now++) {
      expect(refuses(came: now, now: now), isFalse);
    }
    expect(refuses(came: 999, now: 1299), isFalse);
  });
}
