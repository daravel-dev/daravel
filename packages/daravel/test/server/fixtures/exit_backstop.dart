import 'dart:async';
import 'dart:io';

import 'package:daravel/src/server/exit_backstop.dart';

/// A program whose server has stopped, for exit_backstop_test.dart: it stays,
/// or serves again (`serve`) while the report of its end is being written,
/// which fails then with `serve-failing`.
Future<void> main(List<String> arguments) async {
  final what = arguments.single;
  // What holds the process after the stop.
  final holding = Timer.periodic(const Duration(seconds: 1), (_) {});
  final reporting = Completer<void>();
  final written = Completer<void>();
  await ExitBackstop.arm(const Duration(milliseconds: 50), 7, () async {
    stdout.writeln('reporting');
    await stdout.flush();
    reporting.complete();
    if (what != 'stay') {
      await written.future;
    }
    if (what == 'serve-failing') {
      throw StateError('the log is closed');
    }
  });
  await reporting.future;
  if (what != 'stay') {
    ExitBackstop.disarm();
    written.complete();
  }
  // Longer than the countdown waits for the report.
  await Future<void>.delayed(const Duration(seconds: 3));
  holding.cancel();
  stdout.writeln('went on');
}
