import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Maintenance mode state in `storage/framework/down`, the file and JSON
/// shape Laravel's `php artisan down` writes (`dartisan down` / `up`).
final class MaintenanceMode {
  /// The maintenance state in the file [path].
  MaintenanceMode(this.path);

  /// The `down` file of the application at [basePath].
  factory MaintenanceMode.at(String basePath) =>
      MaintenanceMode(p.join(basePath, 'storage', 'framework', 'down'));

  /// The `down` file.
  final String path;

  /// Whether the application is down.
  bool get active => File(path).existsSync();

  /// The stored options, or `null` when the application is up.
  Map<String, Object?>? read() {
    try {
      final decoded = jsonDecode(File(path).readAsStringSync());
      return decoded is Map<String, Object?> ? decoded : <String, Object?>{};
    } on PathNotFoundException {
      return null;
    } on FormatException {
      return <String, Object?>{};
    }
  }

  /// Takes the application down: [secret] lets visitors through with a
  /// cookie, [retry] sets `Retry-After`, [refresh] the `Refresh` header,
  /// [except] lists paths that stay up.
  void activate({
    String? secret,
    int? retry,
    int? refresh,
    int status = 503,
    List<String> except = const <String>[],
  }) => _write(
    MaintenanceModeDriver.payload(
      secret: secret,
      retry: retry,
      refresh: refresh,
      status: status,
      except: except,
    ),
  );

  void _write(Map<String, Object?> payload) => File(path)
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(jsonEncode(payload));

  /// Returns whether the application was down.
  bool deactivate() {
    final file = File(path);
    if (!file.existsSync()) {
      return false;
    }
    file.deleteSync();
    return true;
  }
}

/// Where maintenance mode is kept: Laravel's
/// `Illuminate\Contracts\Foundation\MaintenanceMode`. The application's
/// driver is `Application.maintenanceMode`, chosen by
/// `APP_MAINTENANCE_DRIVER`: [FileBasedMaintenanceMode] (`file`, the
/// default) or `CacheBasedMaintenanceMode` (`cache`).
abstract interface class MaintenanceModeDriver {
  /// Whether the application is down.
  Future<bool> active();

  /// The payload the application was taken down with, or `null` when it is
  /// up. A stored value that is not a map reads as an empty map: down, with
  /// the defaults.
  Future<Map<String, Object?>?> read();

  /// Takes the application down with [payload] (see [payload]).
  Future<void> activate(Map<String, Object?> payload);

  /// Brings the application up; returns whether it was down.
  Future<bool> deactivate();

  /// The payload Laravel's `php artisan down` stores, with the keys in its
  /// order: [secret] lets visitors through with a cookie, [retry] sets
  /// `Retry-After`, [refresh] the `Refresh` header, [status] the status of
  /// the answer, and [except] lists paths that stay up. `redirect` and
  /// `template` are always `null`.
  static Map<String, Object?> payload({
    String? secret,
    int? retry,
    int? refresh,
    int status = 503,
    List<String> except = const <String>[],
  }) => <String, Object?>{
    'except': except,
    'redirect': null,
    'retry': retry,
    'refresh': refresh,
    'secret': secret,
    'status': status,
    'template': null,
  };
}

/// Maintenance mode in the `down` file of one machine
/// (`APP_MAINTENANCE_DRIVER=file`, the default): Laravel's
/// `FileBasedMaintenanceMode`.
final class FileBasedMaintenanceMode implements MaintenanceModeDriver {
  /// Maintenance mode in [file].
  FileBasedMaintenanceMode(this.file);

  /// The `down` file of the application at [basePath].
  factory FileBasedMaintenanceMode.at(String basePath) =>
      FileBasedMaintenanceMode(MaintenanceMode.at(basePath));

  /// The `down` file.
  final MaintenanceMode file;

  @override
  Future<bool> active() async => file.active;

  @override
  Future<Map<String, Object?>?> read() async => file.read();

  @override
  Future<void> activate(Map<String, Object?> payload) async =>
      file._write(payload);

  @override
  Future<bool> deactivate() async => file.deactivate();
}
