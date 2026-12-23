/// What `hook/build.dart` does: which library of the native core a build
/// gets, and that a fetched one is the one this package was published with.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:hooks/hooks.dart';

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

/// The hook, with [pins] and their [source] (for tests, another one):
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
  if (library == null && (wanted ?? false) && pins != null) {
    final code = input.config.code;
    final target = '${code.targetOS.name}-${code.targetArchitecture.name}';
    if (pins.sums[target] case final sum?) {
      library = await _released(
        (source ?? pins.source).resolve(CorePins.fileName(target)),
        sum,
        input.outputDirectoryShared,
      );
    }
  }
  if (library == null) return;
  // A file that changes after this runs the hook, and its check, again.
  output.dependencies.add(library);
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
/// file, so nothing can load them.
Future<Uri> _released(Uri url, String sum, Uri directory) async {
  final kept = File.fromUri(
    directory.resolve('core-$sum/${url.pathSegments.last}'),
  );
  if (kept.existsSync()) {
    if (sha256.convert(kept.readAsBytesSync()).toString() == sum) {
      return kept.uri;
    }
    kept.deleteSync(); // Damaged since: fetched again, and checked again.
  }
  final bytes = await _fetch(url);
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
          'https://github.com/daravel-dev/daravel says. Without `core: true` '
          'in pubspec.yaml the build does not need the library.',
    );
  }
  kept.parent.createSync(recursive: true);
  // Whole or not there, also when the build is stopped meanwhile.
  final part = File('${kept.path}.$pid.part')
    ..writeAsBytesSync(bytes, flush: true);
  part.renameSync(kept.path);
  return kept.uri;
}

/// The body of [url]; tried again when the network or the server fails.
Future<List<int>> _fetch(Uri url) async {
  const attempts = 3;
  for (var attempt = 1; ; attempt++) {
    try {
      return await _fetchOnce(url).timeout(const Duration(minutes: 2));
    } on Exception catch (error, stack) {
      final refused =
          error is HttpException && error.message.startsWith('status 4');
      if (attempt == attempts || refused) {
        throw InfraError(
          message:
              'daravel_native could not fetch its library from $url: $error. '
              'A build without access to it can name a file with '
              '`core_lib:`, or leave out `core: true` in pubspec.yaml.',
          wrappedException: error,
          wrappedTrace: stack,
        );
      }
      await Future<void>.delayed(Duration(seconds: attempt));
    }
  }
}

Future<List<int>> _fetchOnce(Uri url) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
  try {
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
  } finally {
    client.close(force: true);
  }
}
