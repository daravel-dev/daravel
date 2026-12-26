import 'dart:io';

import 'package:daravel/daravel.dart';

/// Opens files until the process may open no more, and prints its metrics.
void main() {
  final metrics = AppMetrics(MetricsRegistry());
  metrics.requests.inc({'route': 'kept'});
  final open = <RandomAccessFile>[];
  try {
    while (true) {
      open.add(File(Platform.resolvedExecutable).openSync());
    }
  } on FileSystemException {
    stdout.write(metrics.registry.render());
  }
  exit(0);
}
