import 'dart:async';

import 'package:daravel_native/native_core.dart';

/// Fails over and over; the process is to end by itself.
Future<void> main() async {
  final core = NativeCore.instance!;
  for (;;) {
    core.fail();
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}
