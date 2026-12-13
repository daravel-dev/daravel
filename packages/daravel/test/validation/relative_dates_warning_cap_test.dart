import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A date rule logs an unread date parameter once, and at most 256 of
/// them per isolate (#706), so rules built from input cannot fill the
/// log. Alone in its file: the count is per isolate, and each test file
/// runs in one of its own.
void main() {
  test('256 distinct parameters are logged, then none', () async {
    final log = MemoryHandler();
    final container = Container()..instance<Logger>(Logger(handlers: [log]));
    Future<void> run(String parameter) => Validator(
      {'a': '2026-03-12'},
      {'a': 'after:next monday $parameter'},
      container: container,
    ).run();
    int count() => log.matching(LogLevel.warning).length;

    for (var i = 0; i < 255; i++) {
      await run('$i');
    }
    expect(count(), 255);
    await run('0');
    expect(count(), 255, reason: 'a parameter is logged once');
    await run('255');
    expect(count(), 256);
    expect(
      log.matching(LogLevel.warning).last.message,
      contains('"next monday 255"'),
    );
    await run('256');
    await run('257');
    expect(count(), 256, reason: 'none past 256');
  });
}
