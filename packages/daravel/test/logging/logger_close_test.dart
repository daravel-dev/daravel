import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _Handler implements LogHandler {
  _Handler({this.fails});

  final String? fails;
  bool closed = false;

  @override
  void handle(LogRecord record) {}

  @override
  Future<void> close() async {
    closed = true;
    if (fails case final why?) {
      throw StateError(why);
    }
  }
}

void main() {
  test('every handler is closed although one throws, those of the channels '
      'too; the first error is thrown', () async {
    final first = _Handler(fails: 'first');
    final second = _Handler(fails: 'second');
    final channel = _Handler();
    final logger = Logger(handlers: [first, second])
      ..registerChannel('audit', Logger(handlers: [channel]));
    await expectLater(
      logger.close(),
      throwsA(isA<StateError>().having((e) => e.message, 'message', 'first')),
    );
    expect([first.closed, second.closed, channel.closed], everyElement(isTrue));
  });
}
