import 'dart:async';

import 'package:daravel/daravel.dart';

/// [time] of the frozen [Clock], by which a lock expires, in steps of 50 ms
/// that each take as long on the clock of the machine, or longer.
///
/// The holder of a lock extends it by a timer, on the clock of the machine.
/// What is due first runs first, however late both are: so a machine that
/// halts for longer than the lock lasts does not end it, as it does by the
/// real time. [each] is called after each step with what has passed.
Future<void> lockTime(
  Duration time, {
  Future<void> Function(Duration passed)? each,
}) async {
  const step = Duration(milliseconds: 50);
  for (var passed = step; passed <= time; passed += step) {
    await Future<void>.delayed(step);
    Clock.travel(step);
    await each?.call(passed);
  }
}
