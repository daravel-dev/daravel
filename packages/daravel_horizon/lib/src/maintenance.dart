import 'dart:async';

import 'package:daravel/daravel.dart';

/// Whether [app] is down, for who only shows it: null when that is not known
/// within a second. The workers ask [QueueManager.isDownForMaintenance],
/// which waits longer and takes a state that it never could read for down;
/// said of workers that read it before, that may be wrong.
Future<bool?> isAppDown(Application app) async {
  try {
    return await app.maintenanceMode.active().timeout(
      const Duration(seconds: 1),
    );
  } on Object {
    return null;
  }
}
