import 'package:daravel/daravel.dart';

// <dartisan:names>
/// The named routes, as URL builders (written by `dartisan names:sync`).
abstract final class Routes {
  /// `GET|HEAD /api/v1/chirps` (`chirps.index`).
  static String chirpsIndex({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl('chirps.index', params: {}, query: query, absolute: absolute);

  /// `GET|HEAD /api/v1/chirps/{chirp}` (`chirps.show`).
  static String chirpsShow({
    required Object chirp,
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl(
    'chirps.show',
    params: {'chirp': chirp},
    query: query,
    absolute: absolute,
  );

  /// `GET|HEAD /docs/api` (`daravel.api-docs`).
  static String daravelApiDocs({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl(
    'daravel.api-docs',
    params: {},
    query: query,
    absolute: absolute,
  );

  /// `GET|HEAD /docs/api.json` (`daravel.api-docs.json`).
  static String daravelApiDocsJson({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl(
    'daravel.api-docs.json',
    params: {},
    query: query,
    absolute: absolute,
  );

  /// `GET|HEAD /api/v1/ping` (`ping`).
  static String ping({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl('ping', params: {}, query: query, absolute: absolute);

  /// `GET|HEAD /` (`welcome`).
  static String welcome({
    Map<String, Object?> query = const {},
    bool absolute = false,
  }) => routeUrl('welcome', params: {}, query: query, absolute: absolute);
}

/// The route names, for APIs that take a name (written by `dartisan names:sync`).
abstract final class RouteNames {
  static const chirpsIndex = 'chirps.index';
  static const chirpsShow = 'chirps.show';
  static const daravelApiDocs = 'daravel.api-docs';
  static const daravelApiDocsJson = 'daravel.api-docs.json';
  static const ping = 'ping';
  static const welcome = 'welcome';
}

/// The abilities: `Gate.define` names, then the policy abilities (written by `dartisan names:sync`).
abstract final class Abilities {}

/// The named rate limiters, for `Mw.throttle(...)` (written by `dartisan names:sync`).
abstract final class RateLimiters {}

/// The configured auth guards (written by `dartisan names:sync`).
abstract final class Guards {}

/// The configured storage disks (written by `dartisan names:sync`).
abstract final class Disks {
  static const local = 'local';
  static const public = 'public';
}

/// The configured database connections (written by `dartisan names:sync`).
abstract final class Connections {
  static const mariadb = 'mariadb';
  static const mysql = 'mysql';
  static const pgsql = 'pgsql';
  static const sqlite = 'sqlite';
}
// </dartisan:names>
