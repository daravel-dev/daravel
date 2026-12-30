import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'file_owner.dart';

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
    for (var attempt = 1; ; attempt++) {
      try {
        final decoded = jsonDecode(File(path).readAsStringSync());
        return decoded is Map<String, Object?> ? decoded : <String, Object?>{};
      } on PathNotFoundException {
        return null;
      } on FormatException {
        return <String, Object?>{};
      } on FileSystemException catch (error) {
        // Windows lets nobody open a file at the moment [_write] replaces it.
        if (!Platform.isWindows ||
            error.osError?.errorCode != _sharingViolation ||
            attempt == _attempts) {
          rethrow;
        }
        sleep(const Duration(milliseconds: 1));
      }
    }
  }

  static const int _attempts = 50;

  /// `ERROR_SHARING_VIOLATION`. A file without the permission to read it
  /// answers another one (5), and will the next time.
  static const int _sharingViolation = 32;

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

  /// Beside the file, and then in its place: a server reads it meanwhile, and
  /// one that is cut off would say that nobody has a secret and no path stays
  /// up. One that cannot be replaced stays as it is, and this throws.
  ///
  /// The folder in which it is written is of this user alone, for the secret;
  /// the file then has the owner and the permissions of the one it replaces, or
  /// those of any new file. On Windows both have the permissions that they
  /// inherit from the folder of the file.
  ///
  /// Where this user cannot give the file to the owner of the one before, who
  /// could then not read it, it is written in place, as Laravel does.
  void _write(Map<String, Object?> payload) {
    final options = jsonEncode(payload);
    final folder = (File(
      path,
    ).parent..createSync(recursive: true)).createTempSync('down.');
    try {
      final whole = File(p.join(folder.path, 'down'))
        ..writeAsStringSync(options, flush: true);
      if (!_keepPermissions(whole)) {
        File(path).writeAsStringSync(options, flush: true);
        return;
      }
      for (var attempt = 1; ; attempt++) {
        try {
          whole.renameSync(path);
          return;
        } on FileSystemException catch (error) {
          // Windows replaces no file that somebody has open.
          if (!Platform.isWindows || attempt == _attempts) {
            throw FileSystemException(
              'The maintenance file could not be replaced and is as it was',
              path,
              error.osError,
            );
          }
          sleep(const Duration(milliseconds: 1));
        }
      }
    } finally {
      folder.deleteSync(recursive: true);
    }
  }

  /// Whether [whole] can take the place of the file: false when that would
  /// take it from an owner who alone may read it.
  bool _keepPermissions(File whole) {
    if (Platform.isWindows) {
      return true;
    }
    final before = File(path).statSync();
    if (before.type == FileSystemEntityType.notFound) {
      return true;
    }
    final mode = before.mode & 0x1ff;
    final name = whole.path.toNativeUtf8();
    try {
      final owner = fileOwner(path);
      if (owner != null &&
          owner != fileOwner(whole.path) &&
          !giveFile(whole.path, owner) &&
          mode & _othersRead == 0) {
        return false;
      }
      if (whole.statSync().mode & 0x1ff != mode && _chmod(name, mode) != 0) {
        throw FileSystemException(
          'The maintenance file could not be given its permissions',
          path,
        );
      }
      return true;
    } finally {
      malloc.free(name);
    }
  }

  static const int _othersRead = 0x4;

  static final int Function(Pointer<Utf8>, int) _chmod =
      DynamicLibrary.process().lookupFunction<
        Int Function(Pointer<Utf8>, Uint32),
        int Function(Pointer<Utf8>, int)
      >('chmod');

  /// Returns whether the application was down.
  bool deactivate() {
    try {
      File(path).deleteSync();
      return true;
    } on PathNotFoundException {
      return false;
    }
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
