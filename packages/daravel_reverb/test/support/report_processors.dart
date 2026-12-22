import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_reverb/daravel_reverb.dart';

/// Prints how many isolates `reverb:start` uses by default.
void main() {
  stdout.write(ReverbConfig.fromEnv(Env.fromMap(const {})).isolates);
}
