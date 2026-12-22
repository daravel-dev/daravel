import 'dart:io';

import 'package:daravel/daravel.dart';

/// Prints whether a supervisor started like this takes its stdin for a
/// terminal, for supervisor_stdin_test.dart.
void main() => stdout.writeln(ProcessSupervisor.stdinIsTerminal());
