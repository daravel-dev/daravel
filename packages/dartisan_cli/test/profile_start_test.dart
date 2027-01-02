import 'dart:async';
import 'dart:io';

import 'package:dartisan_cli/src/profile_command.dart';
import 'package:test/test.dart';

/// `dartisan profile` connects to the application as soon as it can be, which
/// may be just as that ends and has said why.
void main() {
  const lost = HttpException(
    'Connection closed before full header was received',
  );

  Future<Never> after(Duration time, Object error) =>
      Future<Never>.delayed(time, () => throw error)..ignore();

  test('an application that is gone as it is reached says why', () async {
    await expectLater(
      orWhyItIsGone(
        () => after(Duration.zero, lost),
        after(const Duration(milliseconds: 200), StateError('refused')),
      ),
      throwsStateError,
    );
  });

  test('and leaves nothing that would keep the command from ending', () async {
    final timers = <Timer>[];
    await runZoned(
      () => expectLater(
        orWhyItIsGone(
          () => after(Duration.zero, lost),
          after(const Duration(milliseconds: 20), StateError('refused')),
        ),
        throwsStateError,
      ),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, run) {
          timers.add(parent.createTimer(zone, duration, run));
          return timers.last;
        },
      ),
    );
    expect(timers.where((timer) => timer.isActive), isEmpty);
  });

  test('one that is there and cannot be reached does not', () async {
    await expectLater(
      orWhyItIsGone(
        () => after(Duration.zero, lost),
        Completer<Never>().future,
        within: const Duration(milliseconds: 50),
      ),
      throwsA(same(lost)),
    );
  });

  test('what has been reached is there at once', () async {
    expect(await orWhyItIsGone(() async => 1, Completer<Never>().future), 1);
  });
}
