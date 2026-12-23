/// What `hook/build.dart` does: which library of the native core a build
/// gets, and that a fetched one is the one this package was published with.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:hooks/hooks.dart';
import 'package:meta/meta.dart';

import 'core_pins.dart';

/// The binaries of one release of the core.
final class CorePins {
  const CorePins({required this.version, required this.sums});

  /// That of `native/Cargo.toml`; the release is `native-core-v<version>`.
  final String version;

  /// The SHA-256 of each file, by its target (`linux-x64`). A target that
  /// is not here has no released library.
  final Map<String, String> sums;

  /// The targets of a release: those whose library was loaded from Dart on
  /// a machine of their kind (`native/release/collect.sh` has the same).
  static const List<String> targets = [
    'linux-x64',
    'linux-arm64',
    'macos-arm64',
    'macos-x64',
  ];

  /// The name of the file of [target] in the release.
  static String fileName(String target) =>
      'libdaravel_native-$target.${target.startsWith('macos') ? 'dylib' : 'so'}';

  /// Where the files of the release are.
  Uri get source => Uri.parse(
    'https://github.com/daravel-dev/daravel/releases/download/'
    'native-core-v$version/',
  );
}

/// The most a library may weigh; it is under 1 MB.
const int _mostBytes = 32 << 20;

/// How often a file is asked for.
const int _attempts = 3;

/// The hook, with [pins], their [source] and the [timeout] of a fetch (for
/// tests, others):
///
/// - `core_lib: <path>` bundles that library, which the application built
///   or fetched itself; nothing is checked.
/// - `core: true` bundles the released library of the target, fetched once
///   and refused unless its SHA-256 is the one in [pins]. Where there is
///   none for the target, nothing is bundled and the server says so at its
///   start, so that one pubspec.yaml serves every developer's machine.
/// - without either nothing is bundled.
Future<void> buildCore(
  BuildInput input,
  BuildOutputBuilder output, {
  CorePins? pins = corePins,
  Uri? source,
  Duration timeout = const Duration(minutes: 2),
}) async {
  if (!input.config.buildCodeAssets) return;
  final wanted = input.userDefines['core'];
  if (wanted is! bool?) {
    throw BuildError(
      message:
          'hooks.user_defines.daravel_native.core is "$wanted": use true or '
          'false.',
    );
  }
  var library = input.userDefines.path('core_lib');
  // Another file there runs the hook again. Not said of the fetched one: it
  // is newer than this run of the hook, for which `dart build` would say
  // that the build must be rerun; and it looks after what is bundled itself.
  if (library != null) output.dependencies.add(library);
  if (library == null && (wanted ?? false) && pins != null) {
    final code = input.config.code;
    final target = '${code.targetOS.name}-${code.targetArchitecture.name}';
    if (pins.sums[target] case final sum?) {
      library = await releasedLibrary(
        (source ?? pins.source).resolve(CorePins.fileName(target)),
        sum,
        input.outputDirectoryShared,
        timeout: timeout,
      );
    }
  }
  if (library == null) return;
  output.assets.code.add(
    CodeAsset(
      package: input.packageName,
      name: 'src/core/bindings.dart',
      linkMode: DynamicLoadingBundled(),
      file: library,
    ),
  );
}

/// The file at [url] with the SHA-256 [sum], from [directory] when a build
/// before kept it there. Bytes with another sum are never written to a
/// file, so nothing can load them. [environment] (for tests) is where the
/// proxy is looked for.
@visibleForTesting
Future<Uri> releasedLibrary(
  Uri url,
  String sum,
  Uri directory, {
  Duration timeout = const Duration(minutes: 2),
  Map<String, String>? environment,
}) async {
  final kept = File.fromUri(
    directory.resolve('core-$sum/${url.pathSegments.last}'),
  );
  try {
    if (sha256.convert(kept.readAsBytesSync()).toString() == sum) {
      return kept.uri;
    }
    // Damaged since: fetched and checked again, and then replaced.
  } on PathNotFoundException {
    // The first build.
  }
  final bytes = await _fetch(url, timeout, environment ?? Platform.environment);
  final got = sha256.convert(bytes).toString();
  if (got != sum) {
    throw BuildError(
      message:
          'daravel_native refused the library it fetched, and the build '
          'stops: $url has the SHA-256\n  $got\nand this version of the '
          'package was published with\n  $sum\nSomething between here and '
          'the release changed the file (a proxy, a mirror), or the release '
          'was tampered with. Do not use the file. If a fetch from another '
          'network is refused too, please report it as SECURITY.md of '
          'https://github.com/daravel-dev/daravel says. With `core: false` '
          'in pubspec.yaml the server is built without the library.',
    );
  }
  kept.parent.createSync(recursive: true);
  // Whole or not there, also when the build is stopped meanwhile; and in a
  // directory of its own, since another build may be at the same place.
  final own = kept.parent.createTempSync('part-');
  try {
    File('${own.path}/library')
      ..writeAsBytesSync(bytes, flush: true)
      ..renameSync(kept.path);
  } finally {
    own.deleteSync(recursive: true);
  }
  return kept.uri;
}

/// The body of [url]; tried again when the network or the server fails.
Future<List<int>> _fetch(
  Uri url,
  Duration timeout,
  Map<String, String> environment,
) async {
  final proxy = _Proxy(environment);
  for (var attempt = 1; ; attempt++) {
    // Closed after each attempt, also after one that took too long: what is
    // still open would keep this process alive.
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30)
      ..findProxy = proxy.find;
    try {
      return await _fetchOnce(client, url).timeout(timeout);
    } on Exception catch (caught, stack) {
      final error = proxy.withoutSetting(caught);
      final refused =
          error is _ProxySettingException ||
          error is HttpException && error.message.startsWith('status 4');
      if (attempt == _attempts || refused) {
        throw InfraError(
          message:
              'daravel_native could not fetch its library from $url: $error. '
              'To build without it, set `core: false` under '
              '`hooks: user_defines: daravel_native:` in pubspec.yaml: the '
              'server then runs on another engine. `core_lib: <path>` names a '
              'file of your own instead.',
          wrappedException: error,
          wrappedTrace: stack,
        );
      }
    } finally {
      client.close(force: true);
    }
    await Future<void>.delayed(Duration(seconds: attempt));
  }
}

/// The proxy of the environment, which an [HttpClient] would take by itself.
/// But the errors of `dart:io` quote its setting, which may hold a password,
/// and a build log is read by many: here they name the variable alone.
final class _Proxy {
  _Proxy(this._environment);

  final Map<String, String> _environment;

  /// The variable that names the proxy of the last connection, if it has one.
  String? _variable;

  String find(Uri url) {
    final proxy = HttpClient.findProxyFromEnvironment(
      url,
      environment: _environment,
    );
    if (proxy == 'DIRECT') {
      _variable = null;
      return proxy;
    }
    // In the order of findProxyFromEnvironment.
    var name = '${url.scheme}_proxy';
    if (!_environment.containsKey(name)) name = name.toUpperCase();
    _variable = name;
    // What HttpClient makes no host and port of. It also cuts the setting at
    // the first `/`: with one in the password, half of that is the host.
    final parts = _usable.firstMatch(proxy);
    final port = int.parse(parts?[1] ?? '0');
    if (port < 1 ||
        port > 65535 ||
        '@'.allMatches(proxy).length !=
            '@'.allMatches(_environment[name]!).length) {
      throw _ProxySettingException(
        '$name is not usable: it has to be `http://host:port` or '
        '`http://user:password@host:port`, with no `/`, `;` or space in the '
        'password. (Its value is not shown.)',
      );
    }
    return proxy;
  }

  static final RegExp _usable = RegExp(
    r'^PROXY (?:[^\s:;]+:[^\s;]+@)?(?:\[[^\s;@\]]+\]|[^\s:;@]+):(\d{1,5})$',
  );

  /// [error], or what may be shown of it: a [SocketException] names the host
  /// it was for, which is the proxy.
  Exception withoutSetting(Exception error) {
    if (_variable == null || error is! SocketException) return error;
    final system = error.osError?.message ?? '';
    return _ProxyConnectionException(
      'the connection to the proxy of $_variable failed'
      '${system.isEmpty ? '' : ' ($system)'}',
    );
  }
}

/// A proxy setting that cannot be used: to try again changes nothing.
final class _ProxySettingException extends _ProxyConnectionException {
  const _ProxySettingException(super.message);
}

final class _ProxyConnectionException implements Exception {
  const _ProxyConnectionException(this.message);

  final String message;

  @override
  String toString() => message;
}

Future<List<int>> _fetchOnce(HttpClient client, Uri url) async {
  final response = await (await client.getUrl(url)).close();
  if (response.statusCode != HttpStatus.ok) {
    throw HttpException('status ${response.statusCode}', uri: url);
  }
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in response) {
    bytes.add(chunk);
    if (bytes.length > _mostBytes) {
      throw HttpException('more than $_mostBytes bytes', uri: url);
    }
  }
  return bytes.takeBytes();
}
