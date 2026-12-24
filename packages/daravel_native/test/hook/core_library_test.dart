// What the build hook bundles, and that a library with another SHA-256 than
// the pinned one stops the build and is never written to a file.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:daravel_native/src/hook/core_library.dart';
import 'package:daravel_native/src/hook/core_pins.dart';
import 'package:daravel_native/src/hook/core_release.dart';
import 'package:hooks/hooks.dart';
import 'package:test/test.dart';

void main() {
  final library = utf8.encode('the library of linux-x64');
  final sum = sha256.convert(library).toString();
  final pins = CorePins(version: '9.9.9', sums: {'linux-x64': sum});

  /// What the release answers, and what was asked of it.
  late List<int> body;
  late List<int> statuses;
  late List<String> asked;
  late Uri source;

  /// How often the server goes silent in the middle of the file.
  late int stalls;

  /// Called with every request, before it is answered.
  late void Function() onAsked;

  setUp(() async {
    body = library;
    statuses = [];
    asked = [];
    stalls = 0;
    onAsked = () {};
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    source = Uri.parse('http://127.0.0.1:${server.port}/release/');
    server.listen((request) async {
      asked.add(request.uri.path);
      onAsked();
      // As GitHub does: the file is behind a redirect.
      if (request.uri.path.startsWith('/release/')) {
        request.response.headers.set('location', '/assets/file');
        request.response.statusCode = HttpStatus.found;
      } else if (statuses.isNotEmpty) {
        request.response.statusCode = statuses.removeAt(0);
      } else if (stalls > 0) {
        stalls--;
        request.response
          ..contentLength = body.length
          ..add(body.sublist(0, 5));
        return request.response.flush();
      } else {
        request.response.add(body);
      }
      await request.response.close();
    });
  });

  /// Runs the hook as a build for [os] and [architecture] with [defines]
  /// in the pubspec, [times] times with one shared directory.
  Future<List<CodeAsset>> bundled(
    Map<String, Object?> defines, {
    OS os = OS.linux,
    Architecture architecture = Architecture.x64,
    CorePins? withPins,
    int times = 1,
    void Function(File library)? between,
  }) async {
    late List<CodeAsset> assets;
    await testCodeBuildHook(
      mainMethod: (args) async {
        for (var i = 0; i < times; i++) {
          await build(args, (input, output) async {
            await buildCore(
              input,
              output,
              pins: withPins ?? pins,
              source: source,
            );
          });
          if (i + 1 < times && between != null) {
            final config = args.single.substring('--config='.length);
            final shared = Directory(
              '${File(config).parent.path}/output_shared',
            );
            between(shared.listSync(recursive: true).whereType<File>().single);
          }
        }
      },
      check: (input, output) {
        assets = output.assets.code;
        // Read here: the directory goes when the check is over.
        for (final asset in assets) {
          if (defines['core_lib'] == null) {
            expect(File.fromUri(asset.file!).readAsBytesSync(), library);
            // A dependency that is newer than the start of the hook makes
            // `dart build` say "Build must be rerun", and run it again.
            expect(output.dependencies, isNot(contains(asset.file)));
          } else {
            expect(output.dependencies, contains(asset.file));
          }
        }
      },
      targetOS: os,
      targetArchitecture: architecture,
      userDefines: PackageUserDefines(
        workspacePubspec: PackageUserDefinesSource(
          defines: defines,
          basePath: Directory.current.uri.resolve('pubspec.yaml'),
        ),
      ),
    );
    return assets;
  }

  test('core: false: nothing is fetched or bundled', () async {
    expect(await bundled({'core': false}), isEmpty);
    expect(asked, isEmpty);
  });

  test('no release yet: nothing', () async {
    expect(
      await bundled(
        {},
        withPins: const CorePins(version: '', sums: {}),
      ),
      isEmpty,
    );
    expect(asked, isEmpty);
  });

  for (final (what, defines) in [
    ('nothing said', <String, Object?>{}),
    ('core: true', {'core': true}),
  ]) {
    test('$what: the pinned library, under the name the core has in its '
        'release', () async {
      final asset = (await bundled(defines)).single;
      expect(asset.id, 'package:daravel_native/src/core/bindings.dart');
      expect(asset.linkMode, DynamicLoadingBundled());
      expect(asset.file!.pathSegments.last, 'libdaravel_native-linux-x64.so');
      expect(asked.first, '/release/libdaravel_native-linux-x64.so');
    });

    test('$what: a second build has the library without the network', () async {
      await bundled(defines, times: 2);
      expect(asked, hasLength(2)); // The redirect and the file, once.
    });

    test('$what: a target without a released library: nothing, and no '
        'failure, so that one pubspec serves every machine', () async {
      expect(await bundled(defines, os: OS.windows), isEmpty);
      expect(await bundled(defines, architecture: Architecture.arm64), isEmpty);
      expect(asked, isEmpty);
    });
  }

  test('a kept library that changed is not used: it is fetched and checked '
      'again', () async {
    await bundled(
      {'core': true},
      times: 2,
      between: (library) => library.writeAsStringSync('something else'),
    );
    expect(asked, hasLength(4));
  });

  test('core_lib wins over core, and is not checked', () async {
    final asset = (await bundled({'core': true, 'core_lib': 'pubspec.yaml'}))
        .single;
    expect(asset.file!.pathSegments.last, 'pubspec.yaml');
    expect(asked, isEmpty);
  });

  /// The hook in a process of its own, as a build runs it: its exit code,
  /// what it wrote to stderr, its output and the files it left.
  Future<(int, String, Map<String, Object?>, List<String>)> process({
    Object? core = true,
    String? pinned,
    int timeoutMs = 60000,
    Map<String, String> environment = const {},
    Uri? from,
  }) async {
    final directory = Directory.systemTemp.createTempSync('native_hook_');
    addTearDown(() => directory.deleteSync(recursive: true));
    late String config;
    await testCodeBuildHook(
      mainMethod: (args) async {
        // The input the test harness wrote, with paths that stay.
        final from = File(args.single.substring('--config='.length));
        config = '${directory.path}/input.json';
        File(config).writeAsStringSync(
          from.readAsStringSync().replaceAll(
            RegExp('${RegExp.escape(from.parent.path)}/?'),
            '${directory.path}/',
          ),
        );
        await build(args, (_, _) async {});
      },
      check: (_, _) {},
      targetOS: OS.linux,
      targetArchitecture: Architecture.x64,
      userDefines: PackageUserDefines(
        workspacePubspec: PackageUserDefinesSource(
          defines: {'core': ?core},
          basePath: Directory.current.uri,
        ),
      ),
    );
    Directory('${directory.path}/output_shared').createSync();
    final result = await Process.run(Platform.resolvedExecutable, [
      'test/fixtures/fetching_hook.dart',
      '${from ?? source}',
      pinned ?? sum,
      '$timeoutMs',
      '--config=$config',
    ], environment: environment);
    return (
      result.exitCode,
      '${result.stderr}',
      jsonDecode(File('${directory.path}/output.json').readAsStringSync())
          as Map<String, Object?>,
      [
        for (final file in Directory(
          '${directory.path}/output_shared',
        ).listSync(recursive: true).whereType<File>())
          file.path,
      ],
    );
  }

  test('in a process of its own: the control of the tests below', () async {
    final (code, errors, output, files) = await process();
    expect(code, 0, reason: errors);
    expect(output['status'], 'success');
    expect(jsonEncode(output['assets']), contains('linux-x64.so'));
    expect(files, hasLength(1));
  }, testOn: 'posix');

  for (final (what, core) in [('nothing said', null), ('core: true', true)]) {
    test('$what: another SHA-256 than the pinned one: the build stops, says '
        'both sums, and no file is left to load', () async {
      body = utf8.encode('the library of somebody else');
      final (code, errors, output, files) = await process(core: core);
      expect(code, isNot(0));
      expect(output['status'], 'failure');
      expect(output['assets'], anyOf(isNull, isEmpty));
      expect(errors, contains('refused the library'));
      expect(errors, contains('`core: false`'));
      expect(errors, contains(sum));
      expect(errors, contains('${sha256.convert(body)}'));
      expect(files, isEmpty);
      expect(
        asked,
        hasLength(2),
        reason: 'a wrong file is not asked for again',
      );
    }, testOn: 'posix');
  }

  test('nothing said, and the fetch fails: a warning with the way out, a '
      'build without the library, and the next one tries again', () async {
    Future<void> goesOn(String why, {int timeoutMs = 60000, Uri? from}) async {
      final (code, errors, output, files) = await process(
        core: null,
        timeoutMs: timeoutMs,
        from: from,
      );
      expect(code, 0, reason: errors);
      expect(output['status'], 'success');
      expect(output['assets'], anyOf(isNull, isEmpty));
      expect(errors, startsWith('WARNING: '));
      expect(errors, contains(why));
      expect(errors, contains('set `core: false`'));
      expect(errors, contains('`core_lib: <path>`'));
      expect(errors, contains('`core: true` in the same place stops'));
      expect(errors, contains('"Build must be rerun"'));
      expect(errors, isNot(contains('#0 ')), reason: 'no stack trace');
      expect(files, isEmpty);
      // A dependency that is not there: the hook is run again.
      final dependency = (output['dependencies']! as List).single as String;
      expect(File(dependency).existsSync(), isFalse);
    }

    statuses = [404];
    await goesOn('status 404');
    expect(asked, hasLength(2));

    asked.clear();
    stalls = 3;
    await goesOn('TimeoutException', timeoutMs: 500);
    expect(asked, hasLength(2), reason: 'each build would wait for it again');

    final gone = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = gone.port;
    await gone.close();
    await goesOn('refused', from: Uri.parse('http://127.0.0.1:$port/'));
  }, testOn: 'posix');

  test('nothing said: a server that fails once is asked again', () async {
    statuses = [503];
    expect(await bundled({}), hasLength(1));
    expect(asked, hasLength(4));
  });

  test('a file cut short is another file', () async {
    body = library.sublist(0, 5);
    final (code, _, _, files) = await process();
    expect(code, isNot(0));
    expect(files, isEmpty);
  }, testOn: 'posix');

  test('a server that fails is asked again; one that has no such file is '
      'not, and the build stops', () async {
    statuses = [503];
    expect((await bundled({'core': true})), hasLength(1));
    expect(asked, hasLength(4));

    asked.clear();
    statuses = [404];
    final (code, errors, output, files) = await process();
    expect(code, isNot(0));
    expect(output['failure_details'], {'type': 'infra'});
    expect(errors, contains('could not fetch its library'));
    expect(errors, contains('set `core: false`'), reason: 'the way back');
    expect(files, isEmpty);
    expect(asked, hasLength(2));
  }, testOn: 'posix');

  test('a server that goes silent in the middle: the attempt ends and is '
      'closed, and the next one has the library', () async {
    stalls = 1;
    // The server never ends that answer: a socket left open would keep the
    // process of the hook, and the build, from ending.
    final (code, errors, _, files) = await process(timeoutMs: 500);
    expect(code, 0, reason: errors);
    expect(files, hasLength(1));
    expect(asked, hasLength(4));
  }, testOn: 'posix');

  test('one that is silent every time stops the build, with the way '
      'back', () async {
    stalls = 3;
    final (code, errors, _, files) = await process(timeoutMs: 500);
    expect(code, isNot(0));
    expect(errors, contains('TimeoutException'));
    expect(errors, contains('set `core: false`'));
    expect(files, isEmpty);
    expect(asked, hasLength(6), reason: 'three attempts');
  }, testOn: 'posix');

  test('the proxy of the environment is used', () async {
    final proxied = <Uri>[];
    final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => proxy.close(force: true));
    proxy.listen((request) async {
      proxied.add(request.requestedUri);
      request.response.add(library);
      await request.response.close();
    });
    // A name that only the proxy could find.
    final (code, errors, _, files) = await process(
      from: Uri.parse('http://release.invalid/'),
      environment: {
        'http_proxy': 'http://127.0.0.1:${proxy.port}',
        'no_proxy': '',
      },
    );
    expect(code, 0, reason: errors);
    expect(files, hasLength(1));
    expect(proxied.single.host, 'release.invalid');
  }, testOn: 'posix');

  group('a proxy setting is never shown:', () {
    /// All that a build prints of the error of a fetch in [environment].
    Future<String> shown(Map<String, String> environment, {Uri? from}) async {
      final shared = Directory.systemTemp.createTempSync('native_proxy_');
      addTearDown(() => shared.deleteSync(recursive: true));
      try {
        await releasedLibrary(
          (from ?? source).resolve(CorePins.fileName('linux-x64')),
          sum,
          shared.uri,
          environment: environment,
        );
      } on InfraError catch (error) {
        expect(shared.listSync(), isEmpty);
        expect(error.message, contains('set `core: false`'));
        return '${error.message}\n${error.wrappedException}\n'
            '${error.wrappedTrace}';
      }
      fail('It was fetched');
    }

    void hides(String text, List<String> settings) {
      for (final setting in settings) {
        expect(text, isNot(contains(setting)));
      }
    }

    // Dart quotes each of these in its error, or takes a part for a host.
    for (final (what, value) in const [
      ('a user without a password', 'http://sesame@localhost:3128'),
      ('a slash in the password', 'http://alibaba:se/same@localhost:3128'),
      ('a slash after digits', 'http://alibaba:12/sesame@localhost:3128'),
      ('a semicolon in the password', 'http://alibaba:se;same@localhost:3128'),
      ('an empty password', 'http://alibaba: @localhost:3128'),
      ('no port behind a password', 'http://alibaba:sesame@localhost'),
      ('no host', 'http://alibaba:sesame@'),
      ('a port that is no number', 'localhost:sesame'),
      ('a port that is none', 'localhost:312800'),
    ]) {
      test('$what: the variable is named', () async {
        for (final name in ['http_proxy', 'HTTP_PROXY']) {
          final text = await shown({name: value});
          expect(text, contains('$name is not usable'));
          hides(text, ['alibaba', 'sesame', 'same@', 'localhost', '3128']);
        }
        expect(asked, isEmpty);
      });
    }

    test('nothing listens there: named, with what the system said', () async {
      final gone = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = gone.port;
      await gone.close();
      final text = await shown({
        'http_proxy': 'http://alibaba:sesame@localhost:$port',
      });
      expect(text, contains('the connection to the proxy of http_proxy'));
      expect(text, contains('refused'));
      hides(text, ['alibaba', 'sesame', 'localhost', '$port']);
    });

    test('it refuses: its status', () async {
      statuses = [407];
      final text = await shown({
        'http_proxy': 'http://alibaba:sesame@localhost:${source.port}',
      }, from: Uri.parse('http://release.invalid/assets/'));
      expect(text, contains('status 407'));
      hides(text, ['alibaba', 'sesame', 'localhost', '${source.port}']);
    });

    test('nor by the process of the hook', () async {
      for (final core in [true, null]) {
        final (code, errors, output, files) = await process(
          core: core,
          environment: {
            'http_proxy': 'http://sesame@localhost:3128',
            'no_proxy': '',
          },
        );
        expect(code, core == null ? 0 : isNot(0));
        expect(
          output['failure_details'],
          core == null ? isNull : {'type': 'infra'},
        );
        expect(errors, contains('http_proxy is not usable'));
        hides(errors, ['sesame', 'localhost', '3128']);
        expect(files, isEmpty);
      }
    }, testOn: 'posix');

    test('one with a password works, also without a port', () async {
      final shared = Directory.systemTemp.createTempSync('native_proxy_');
      addTearDown(() => shared.deleteSync(recursive: true));
      await releasedLibrary(
        Uri.parse('http://release.invalid/assets/library'),
        sum,
        shared.uri,
        environment: {
          'http_proxy': 'http://ali:s@sa:me@127.0.0.1:${source.port}/',
        },
      );
      expect(asked, ['/assets/library']);
      // Not a setting that is refused: Dart's own port for a proxy.
      final text = await shown({'http_proxy': 'http://[::1]'});
      expect(text, contains('the connection to the proxy of http_proxy'));
    });
  });

  /// A build in a process of its own that gets the library into [shared]:
  /// test/fixtures/library_build.dart says what [how] is.
  Future<Process> getsInto(Directory shared, String how) =>
      Process.start(Platform.resolvedExecutable, [
        'test/fixtures/library_build.dart',
        '${source.resolve(CorePins.fileName('linux-x64'))}',
        sum,
        shared.path,
        how,
      ]);

  /// The shared directory of two builds, with a kept library that is damaged.
  (Directory, File) damaged() {
    final shared = Directory.systemTemp.createTempSync('native_shared_');
    addTearDown(() => shared.deleteSync(recursive: true));
    final kept = File(
      '${shared.path}/core-$sum/${CorePins.fileName('linux-x64')}',
    );
    kept.parent.createSync();
    kept.writeAsStringSync('damaged');
    return (shared, kept);
  }

  test('two builds at once: the library that one of them has is never gone '
      'while the other one fetches', () async {
    final (shared, kept) = damaged();
    // The first one has read the damaged file, and does nothing yet.
    final first = await getsInto(shared, 'wait');
    final said = StreamIterator(
      first.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    final errors = first.stderr.transform(utf8.decoder).join();
    expect(await said.moveNext(), isTrue, reason: 'it did not start');
    expect(said.current, 'read');

    final second = await getsInto(shared, 'run');
    expect(await second.exitCode, 0);
    expect(kept.readAsBytesSync(), library);

    // Now the first one goes on, with what it read before.
    final seen = <Object>[];
    onAsked = () =>
        seen.add(kept.existsSync() ? kept.readAsBytesSync() : 'no file');
    first.stdin.writeln();
    expect(await first.exitCode, 0, reason: await errors);
    expect(seen, isNotEmpty, reason: 'it fetched');
    expect(seen, everyElement(library));
    expect(await said.moveNext(), isTrue);
    expect(said.current, kept.path);
    expect(kept.readAsBytesSync(), library);
    expect(kept.parent.listSync().map((entry) => entry.path), [kept.path]);
  }, testOn: 'posix');

  test('a build that is stopped while it writes leaves the kept file as it '
      'was, and the next one has the library', () async {
    final (shared, kept) = damaged();
    final stopped = await getsInto(shared, 'stop');
    expect(await stopped.exitCode, 9, reason: 'it was to stop halfway');
    expect(kept.existsSync(), isTrue);
    expect(kept.readAsStringSync(), 'damaged');

    // The same where no library was kept.
    kept.deleteSync();
    expect(await (await getsInto(shared, 'stop')).exitCode, 9);
    expect(kept.existsSync(), isFalse);

    expect(await (await getsInto(shared, 'run')).exitCode, 0);
    expect(kept.readAsBytesSync(), library);
  }, testOn: 'posix');

  test('core: something else than true or false stops the build', () async {
    final (code, errors, _, _) = await process(core: 'yes');
    expect(code, isNot(0));
    expect(errors, contains('core is "yes": use true or false'));
    expect(asked, isEmpty);
  }, testOn: 'posix');

  test('the files of a release have the names build.sh gives them', () {
    final script = File('native/release/build.sh').readAsStringSync();
    expect(CorePins.fileName('linux-x64'), 'libdaravel_native-linux-x64.so');
    expect(
      CorePins.fileName('macos-arm64'),
      'libdaravel_native-macos-arm64.dylib',
    );
    expect(script, contains(r'libdaravel_native-$target.so'));
    expect(script, contains(r'libdaravel_native-$target.dylib'));
    expect(
      '${pins.source}',
      'https://github.com/daravel-dev/daravel/releases/download/'
          'native-core-v9.9.9/',
    );
  });

  test('the pins of this package are whole SHA-256 sums of targets that are '
      'released', () {
    for (final MapEntry(key: target, value: sum)
        in (corePins?.sums ?? const <String, String>{}).entries) {
      expect(target, isIn(CorePins.targets));
      expect(sum, matches(RegExp(r'^[0-9a-f]{64}$')));
    }
  });
}
