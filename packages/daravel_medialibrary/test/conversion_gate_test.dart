import 'dart:async';

import 'package:daravel_medialibrary/src/conversion_gate.dart';
import 'package:test/test.dart';

void main() {
  /// Takes a turn of [gate] in [lane] and records [name] in [order] when
  /// it gets it; the turn is given back when the returned completer is
  /// completed.
  Future<Completer<void>> enter(
    ConversionGate gate,
    List<String> order,
    String name, {
    required bool urgent,
    int limit = 1,
    int? maxQueue,
  }) async {
    final done = Completer<void>();
    final started = Completer<void>();
    unawaited(
      gate
          .run<void>(
            () async {
              order.add(name);
              started.complete();
              await done.future;
            },
            urgent: urgent,
            maxConcurrent: limit,
            maxQueue: maxQueue,
          )
          .catchError((Object _) {}),
    );
    return done;
  }

  /// Lets the turns queued so far run their first steps.
  Future<void> settle() => Future<void>.delayed(Duration.zero);

  /// Gives back, one at a time, whichever of [turns] runs, until every
  /// one has run.
  Future<void> drain(
    Map<String, Completer<void>> turns,
    List<String> order,
  ) async {
    for (var i = 0; i < turns.length * 2; i++) {
      await settle();
      final running = turns[order.last]!;
      if (!running.isCompleted) {
        running.complete();
      }
    }
    await settle();
  }

  group('lanes', () {
    test('an urgent turn goes ahead of background turns that waited '
        'longer', () async {
      final gate = ConversionGate();
      final order = <String>[];
      final first = await enter(gate, order, 'running', urgent: false);
      await settle();
      final b1 = await enter(gate, order, 'b1', urgent: false);
      final b2 = await enter(gate, order, 'b2', urgent: false);
      final u1 = await enter(gate, order, 'u1', urgent: true);
      await settle();
      expect(order, ['running']);
      expect(gate.waiting, 3);

      first.complete();
      await settle();
      expect(order, ['running', 'u1']);
      u1.complete();
      await settle();
      b1.complete();
      await settle();
      b2.complete();
      await settle();
      expect(order, ['running', 'u1', 'b1', 'b2']);
      expect(gate.active, 0);
      expect(gate.waiting, 0);
    });

    test('each lane is first come first served', () async {
      final gate = ConversionGate();
      final order = <String>[];
      final first = await enter(gate, order, 'running', urgent: true);
      await settle();
      final turns = [
        for (final name in ['u1', 'u2', 'u3'])
          await enter(gate, order, name, urgent: true),
      ];
      first.complete();
      for (final turn in turns) {
        await settle();
        turn.complete();
      }
      await settle();
      expect(order, ['running', 'u1', 'u2', 'u3']);
    });

    test('a background turn waits behind at most '
        '${ConversionGate.urgentTurnsAhead} urgent turns', () async {
      final gate = ConversionGate();
      final order = <String>[];
      final turns = <String, Completer<void>>{
        'running': await enter(gate, order, 'running', urgent: true),
      };
      await settle();
      turns['b'] = await enter(gate, order, 'b', urgent: false);
      const urgent = ConversionGate.urgentTurnsAhead + 3;
      for (var i = 1; i <= urgent; i++) {
        turns['u$i'] = await enter(gate, order, 'u$i', urgent: true);
      }
      await drain(turns, order);
      expect(order, [
        'running',
        for (var i = 1; i <= ConversionGate.urgentTurnsAhead; i++) 'u$i',
        'b',
        for (var i = ConversionGate.urgentTurnsAhead + 1; i <= urgent; i++)
          'u$i',
      ]);
    });

    test('a background turn that just ran waits again for its '
        'share', () async {
      final gate = ConversionGate();
      final order = <String>[];
      final turns = <String, Completer<void>>{
        'running': await enter(gate, order, 'running', urgent: true),
      };
      await settle();
      for (final name in ['b1', 'b2']) {
        turns[name] = await enter(gate, order, name, urgent: false);
      }
      const ahead = ConversionGate.urgentTurnsAhead;
      for (var i = 1; i <= 2 * ahead; i++) {
        turns['u$i'] = await enter(gate, order, 'u$i', urgent: true);
      }
      await drain(turns, order);
      expect(order, [
        'running',
        for (var i = 1; i <= ahead; i++) 'u$i',
        'b1',
        for (var i = ahead + 1; i <= 2 * ahead; i++) 'u$i',
        'b2',
      ]);
    });

    test('urgent turns keep every slot when no background turn '
        'waits', () async {
      final gate = ConversionGate();
      final order = <String>[];
      final running = [
        for (var i = 1; i <= 2; i++)
          await enter(gate, order, 'u$i', urgent: true, limit: 2),
      ];
      await settle();
      expect(gate.active, 2);
      final third = await enter(gate, order, 'u3', urgent: true, limit: 2);
      await settle();
      expect(order, ['u1', 'u2']);
      running.first.complete();
      await settle();
      expect(order, ['u1', 'u2', 'u3']);
      running.last.complete();
      third.complete();
      await settle();
      expect(gate.active, 0);
    });

    test('at most maxConcurrent turns run at once', () async {
      final gate = ConversionGate();
      final order = <String>[];
      final turns = [
        for (var i = 1; i <= 5; i++)
          await enter(gate, order, 't$i', urgent: i.isEven, limit: 2),
      ];
      await settle();
      expect(gate.active, 2);
      expect(gate.waiting, 3);
      for (final turn in turns) {
        turn.complete();
        await settle();
        expect(gate.active, lessThanOrEqualTo(2));
      }
      await settle();
      expect(order.length, 5);
      expect(gate.active, 0);
    });
  });

  group('queue', () {
    test('a turn past maxQueue waiting turns is refused at once', () async {
      final gate = ConversionGate();
      final order = <String>[];
      final first = await enter(gate, order, 'running', urgent: true);
      final waiting = await enter(
        gate,
        order,
        'waiting',
        urgent: false,
        maxQueue: 1,
      );
      await settle();
      await expectLater(
        gate.run<void>(
          () async {},
          urgent: true,
          maxConcurrent: 1,
          maxQueue: 1,
        ),
        throwsA(
          isA<ConversionQueueFullException>().having(
            (e) => e.toString(),
            'message',
            allOf(contains('MEDIA_CONVERSION_MAX_QUEUE'), contains('1')),
          ),
        ),
      );
      expect(gate.waiting, 1);
      first.complete();
      await settle();
      waiting.complete();
      await settle();
      expect(order, ['running', 'waiting']);
      expect(gate.active, 0);
    });

    test('a maxQueue of 0 refuses as soon as every slot is taken', () async {
      final gate = ConversionGate();
      final order = <String>[];
      final first = await enter(gate, order, 'running', urgent: true);
      await settle();
      await expectLater(
        gate.run<void>(
          () async {},
          urgent: true,
          maxConcurrent: 1,
          maxQueue: 0,
        ),
        throwsA(isA<ConversionQueueFullException>()),
      );
      first.complete();
      await settle();
      await gate.run<void>(
        () async => order.add('next'),
        urgent: true,
        maxConcurrent: 1,
        maxQueue: 0,
      );
      expect(order, ['running', 'next']);
    });

    test('checkRoom refuses only what run would refuse', () async {
      final gate = ConversionGate();
      final order = <String>[];
      // A free turn: nothing waits, even with room for no waiting turn.
      gate.checkRoom(maxConcurrent: 1, maxQueue: 0);
      final first = await enter(gate, order, 'running', urgent: true);
      await settle();
      expect(
        () => gate.checkRoom(maxConcurrent: 1, maxQueue: 0),
        throwsA(isA<ConversionQueueFullException>()),
      );
      gate
        ..checkRoom(maxConcurrent: 1, maxQueue: 1)
        ..checkRoom(maxConcurrent: 2, maxQueue: 0)
        ..checkRoom(maxConcurrent: 1);
      first.complete();
      await settle();
    });

    test('a failing turn gives its slot back', () async {
      final gate = ConversionGate();
      await expectLater(
        gate.run<void>(
          () => throw StateError('boom'),
          urgent: true,
          maxConcurrent: 1,
        ),
        throwsStateError,
      );
      expect(gate.active, 0);
    });
  });
}
