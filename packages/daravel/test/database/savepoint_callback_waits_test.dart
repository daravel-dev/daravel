import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/savepoint_callback_waits.dart';

void main() {
  final dir = Directory.systemTemp.createTempSync('callback_waits_');
  tearDownAll(() {
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file.
    }
  });
  var file = 0;

  savepointCallbackWaits(
    // A file for each: one that a failed test left locked fails that test
    // only.
    () => DatabaseManager(
      DatabaseConfig(
        defaultConnection: 'main',
        connections: {
          'main': ConnectionConfig(
            driver: 'sqlite',
            database: p.join(dir.path, '${file++}.sqlite'),
          ),
        },
      ),
    ),
  );
}
