// ignore_for_file: experimental_member_use

/// Daravel's own native core, a prototype for 1.33: HTTP, MySQL and
/// PostgreSQL on one event loop per isolate. Not exported by
/// `daravel_native.dart` and not for use yet.
library;

import 'package:daravel/daravel.dart';

import 'src/core/transport.dart';

export 'src/core/core.dart' show CoreDatabaseError, NativeCore;
export 'src/core/driver.dart' show CoreDriver;
export 'src/core/json.dart' show JsonPlan;
export 'src/core/result.dart';
export 'src/core/socket.dart';

/// `withNativeCore()` on the application builder.
extension NativeCoreApplicationBuilder on ApplicationBuilder {
  /// Registers the core as the HTTP engine `core`.
  ApplicationBuilder withNativeCore() =>
      withHttpEngine('core', (_) => CoreTransport());
}
