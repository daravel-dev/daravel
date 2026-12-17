import 'dart:io';

import 'package:daravel/daravel.dart';

/// Prints what a process derives from its processors: the hashing isolates,
/// the `Concurrency` workers, and whether one HTTP isolate is called few.
void main() {
  final hashing = HashConfig.fromEnv(Env.fromMap(const {}));
  final advice = isolateSizingAdvice(production: true, isolates: 1);
  stdout.write(
    '${hashing.effectiveConcurrency} ${Concurrency.maxWorkers} '
    '${advice == null ? 'enough' : 'few'}',
  );
}
