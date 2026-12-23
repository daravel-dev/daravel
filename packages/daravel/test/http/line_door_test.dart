import 'package:daravel/src/http/line_door.dart';
import 'package:test/test.dart';

/// A worker that answers [perSecond] requests a second, one after the other,
/// and whose door is read every 5 ms.
final class _Worker {
  _Worker(this.perSecond, {int limitMs = 500})
    : door = LineDoor(limitMs * 1000);

  final int perSecond;
  final LineDoor door;
  int us = 0;
  int refused = 0;

  /// Who waits, by the time they arrived.
  final List<int> line = [];
  int _freed = 0;
  double _room = 0;

  /// The longest wait of a request that was let in, in milliseconds, since a
  /// test last set it to 0.
  int longestMs = 0;

  bool _refuses(int before) =>
      before > 0 && door.isClosed && door.waitUs(before) > door.limitUs;

  /// Since when nobody is in line.
  int? _emptyUs = 0;

  void _tellEmpty() {
    if (_emptyUs case final since?) {
      door.wasEmpty(forUs: us - since, nowUs: us);
      _emptyUs = us;
    }
  }

  void arrive(int count) {
    for (var n = 0; n < count; n++) {
      if (_refuses(line.length)) {
        refused++;
        door.refused(forLine: true);
      } else {
        if (line.isEmpty) {
          _tellEmpty();
          _emptyUs = null;
        }
        line.add(us);
      }
    }
  }

  /// Lets [ms] pass, with [arrivals] a second.
  void run(int ms, {int arrivals = 0}) {
    final end = us + ms * 1000;
    var due = 0.0;
    while (us < end) {
      us += 1000;
      due += arrivals / 1000;
      arrive(due.floor());
      due -= due.floor();
      _room += perSecond / 1000;
      while (_room >= 1 && line.isNotEmpty) {
        _room--;
        _freed++;
        final waited = (us - line.removeAt(0)) ~/ 1000;
        longestMs = waited > longestMs ? waited : longestMs;
      }
      if (line.isEmpty) {
        _room = 0; // what it could have done while idle is gone
        _emptyUs ??= us;
      }
      if (us % 5000 == 0) {
        _tellEmpty();
        door.sample(
          nowUs: us,
          line: line.length,
          freed: _freed,
          refused: refused,
          atWork: 1,
        );
      }
    }
  }
}

void main() {
  group('a storm', () {
    for (final times in [2, 5, 10, 50]) {
      test('of $times times what the worker can do: who is let in waits '
          'about the limit, and the worker never runs dry', () {
        final worker = _Worker(2000)..run(1000, arrivals: 1000);
        expect(worker.refused, 0);
        worker.run(1000, arrivals: 2000 * times);
        expect(worker.refused, greaterThan(0));
        worker.longestMs = 0;
        // The line of the first moments has gone: from here on.
        worker.run(6000 + 200 * times, arrivals: 2000 * times);
        worker.longestMs = 0;
        for (var n = 0; n < 200; n++) {
          worker.run(10, arrivals: 2000 * times);
          expect(worker.line, isNotEmpty);
        }
        expect(worker.longestMs, inInclusiveRange(400, 600));
      });
    }

    test('that has gone: the door opens as the line has, and nobody was '
        'refused meanwhile', () {
      final worker = _Worker(2000)..run(3000, arrivals: 10000);
      final refused = worker.refused;
      expect(worker.door.isClosed, isTrue);
      worker.run(400, arrivals: 200);
      expect(worker.line, isNotEmpty);
      expect(worker.door.isClosed, isTrue);
      expect(worker.door.isStorm, isFalse);
      worker.run(400, arrivals: 200);
      expect(worker.door.isClosed, isFalse);
      expect(worker.door.knowsPace, isFalse);
      expect(worker.refused, refused);
    });

    test('that has gone with a line left: the door opens a second after the '
        'last refusal, however often it is asked meanwhile', () {
      final worker = _Worker(2000)..run(3000, arrivals: 10000);
      worker.run(900, arrivals: 1950);
      for (var n = 0; n < 1000; n++) {
        expect(worker.door.waitUs(5000), greaterThan(worker.door.limitUs));
      }
      expect(worker.door.isClosed, isTrue);
      worker.run(200, arrivals: 1950);
      expect(worker.line, isNotEmpty);
      expect(worker.door.isClosed, isFalse);
    });

    test('also of heavy pages, which wait for longer than any query of '
        'theirs: 400 a second where 250 are answered', () {
      final worker = _Worker(250)..run(20000, arrivals: 400);
      expect(worker.refused, greaterThan(1000));
      expect(worker.longestMs, lessThan(1000));
    });
  });

  group('refuses nobody', () {
    test('of a burst that arrives at once on a quiet worker, whose last '
        'request waits longer than the limit', () {
      final worker = _Worker(260);
      worker
        ..run(1000, arrivals: 100)
        ..arrive(300)
        ..run(3000, arrivals: 100);
      expect(worker.longestMs, greaterThan(1000));
      expect(worker.refused, 0);
    });

    test('of a burst that arrives within 50 ms, whenever it does', () {
      for (var ms = 1000; ms < 1055; ms++) {
        final worker = _Worker(1000)
          ..run(ms, arrivals: 100)
          ..run(50, arrivals: 30000)
          ..run(4000, arrivals: 100);
        expect(worker.longestMs, greaterThan(1000));
        expect(worker.refused, 0, reason: 'after $ms ms');
      }
    });

    test('of a fixed number of clients that never pause, however long '
        'their line: 400 of them on a page of 250 a second', () {
      final worker = _Worker(250)..arrive(400);
      for (var ms = 0; ms < 10000; ms++) {
        worker
          ..run(1)
          ..arrive(400 - worker.line.length);
      }
      expect(worker.longestMs, greaterThan(1500));
      expect(worker.refused, 0);
    });

    test('while the worker keeps up', () {
      final worker = _Worker(2000)..run(10000, arrivals: 1900);
      expect(worker.refused, 0);
    });

    test('while no handler has made room: nobody knows the wait', () {
      final door = LineDoor(500000);
      for (var ms = 0; ms < 5000; ms += 5) {
        door.sample(
          nowUs: ms * 1000,
          line: ms,
          freed: 0,
          refused: 0,
          atWork: 1,
        );
      }
      expect(door.isClosed, isFalse);
      expect(door.knowsPace, isFalse);
      expect(door.waitUs(5000), 0);
    });
  });

  test('closed by somebody else, it judges by the line as well', () {
    final worker = _Worker(1000)
      ..run(1000, arrivals: 900)
      ..arrive(400)
      ..run(200, arrivals: 900);
    worker.door.close();
    expect(worker.door.waitUs(100), inInclusiveRange(90000, 110000));
    expect(worker.door.waitUs(600), greaterThan(worker.door.limitUs));
  });

  group('a storm is known', () {
    test('by a line that keeps growing, until the door opens', () {
      final worker = _Worker(2000)..run(1000, arrivals: 1900);
      expect(worker.door.isStorm, isFalse);
      worker.run(1000, arrivals: 10000);
      expect(worker.door.isStorm, isTrue);
      worker.run(3000, arrivals: 1000);
      expect(worker.door.isClosed, isFalse);
      expect(worker.door.isStorm, isFalse);
    });

    test('also when the line has become shorter since, because the others '
        'are refused', () {
      final worker = _Worker(1000)
        ..run(1000, arrivals: 100)
        ..arrive(3000)
        ..run(150);
      worker.door.close();
      worker.run(300, arrivals: 5000);
      expect(worker.line.length, lessThan(3000));
      expect(worker.door.isStorm, isTrue);
    });

    test('not by a door that somebody else closed behind a burst', () {
      final worker = _Worker(1000)
        ..run(1000, arrivals: 100)
        ..arrive(1500)
        ..run(150);
      worker.door.close();
      for (var ms = 0; ms < 2000; ms += 5) {
        worker.run(5, arrivals: 100);
        expect(worker.door.isStorm, isFalse, reason: 'after $ms ms');
      }
    });
  });

  test('reset opens the door and forgets the pace', () {
    final worker = _Worker(1000)..run(3000, arrivals: 5000);
    expect(worker.door.isClosed, isTrue);
    expect(worker.door.isStorm, isTrue);
    worker.door.reset();
    expect(worker.door.isStorm, isFalse);
    expect(worker.door.isClosed, isFalse);
    expect(worker.door.waitUs(5000), 0);
  });
}
