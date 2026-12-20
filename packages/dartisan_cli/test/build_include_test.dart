import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartisan_cli/src/bundle_include.dart';
import 'package:dartisan_cli/src/project_commands.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late String bundle;

  setUp(() {
    root = Directory.systemTemp.createTempSync('dartisan_include');
    bundle = p.join(root.path, 'build', 'server', 'bundle');
  });
  tearDown(() => root.deleteSync(recursive: true));

  void write(String path, String content) {
    final file = File(p.join(root.path, path));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
  }

  bool inBundle(String path) => File(p.join(bundle, path)).existsSync();

  /// The top-level names in the bundle: a staging directory left behind
  /// would show here.
  List<String> bundleTopLevel() =>
      [for (final entry in Directory(bundle).listSync()) p.basename(entry.path)]
        ..sort();

  BundleIncludeCopy copy(
    List<String> includes, {
    SameEntity same = sameEntity,
    void Function(String directory)? beforeListing,
  }) => copyBundleIncludes(
    root.path,
    bundle,
    includes,
    same: same,
    beforeListing: beforeListing,
  );

  /// A file system that folds names as NTFS does with its uppercase table
  /// (`ı` and `i` are both `I`), for the paths [where] says: a name exists
  /// when its directory holds one that folds the same.
  SameEntity foldingFileSystem([bool Function(String path)? where]) {
    bool exists(String path) {
      final directory = Directory(p.dirname(path));
      final name = p.basename(path).toUpperCase();
      return directory.existsSync() &&
          directory.listSync().any(
            (entry) => p.basename(entry.path).toUpperCase() == name,
          );
    }

    return (a, b) =>
        (where == null || where(a)) &&
        exists(a) &&
        exists(b) &&
        a.toUpperCase() == b.toUpperCase();
  }

  test('directories and files are copied at the same relative path', () {
    write('public/css/app.css', 'body{}');
    write('public/index.html', '<p>');
    write('redis/lua/score.lua', 'return 1');
    write('database/schema.sql', 'select 1;');
    Directory(p.join(root.path, 'public', 'uploads')).createSync();

    final includes = ['public', 'redis/lua', 'database/schema.sql'];
    expect(bundleIncludeErrors(root.path, includes), isEmpty);
    final result = copy(includes);
    expect(result.errors, isEmpty);
    expect(result.files, 4);
    expect(inBundle('public/css/app.css'), isTrue);
    expect(inBundle('public/index.html'), isTrue);
    expect(inBundle('redis/lua/score.lua'), isTrue);
    expect(inBundle('database/schema.sql'), isTrue);
    expect(
      Directory(p.join(bundle, 'public', 'uploads')).existsSync(),
      isTrue,
      reason: 'an empty directory is kept',
    );
    expect(bundleTopLevel(), ['database', 'public', 'redis']);
  });

  test('a directory replaces the copy of an earlier build', () {
    write('public/old.js', 'old');
    copy(['public']);
    File(p.join(root.path, 'public', 'old.js')).deleteSync();
    write('public/new.js', 'new');

    expect(copy(['public']).errors, isEmpty);
    expect(inBundle('public/old.js'), isFalse);
    expect(inBundle('public/new.js'), isTrue);
  });

  test(
    'a file replaces a directory of the same name from an earlier build',
    () {
      write('database/seed/a.sql', 'select 1;');
      copy(['database/seed']);
      Directory(p.join(root.path, 'database', 'seed'))
          .deleteSync(recursive: true);
      write('database/seed', 'a file now');

      expect(copy(['database/seed']).files, 1);
      expect(
        File(p.join(bundle, 'database', 'seed')).readAsStringSync(),
        'a file now',
      );
    },
  );

  test('a failed copy keeps the earlier copy and leaves no staging', () {
    write('public/old.js', 'old');
    copy(['public']);
    write('public/new.js', 'new');

    final result = copy(
      ['public'],
      beforeListing: (_) =>
          throw const FileSystemException('No space left on device'),
    );
    expect(result.errors.single, contains('--include public: copy failed'));
    expect(result.errors.single, contains('keeps its earlier copy'));
    expect(inBundle('public/old.js'), isTrue);
    expect(inBundle('public/new.js'), isFalse);
    expect(bundleTopLevel(), ['public']);
  });

  test('a failed swap puts the earlier copy back', () {
    write('public/old.js', 'old');
    copy(['public']);
    write('public/new.js', 'new');

    final result = copyBundleIncludes(
      root.path,
      bundle,
      ['public'],
      // The new copy vanishes between the two renames.
      beforeSwap: (fresh) => Directory(fresh).deleteSync(recursive: true),
    );
    expect(result.errors.single, contains('--include public: copy failed'));
    expect(result.files, 0);
    expect(inBundle('public/old.js'), isTrue);
    expect(inBundle('public/new.js'), isFalse);
    expect(bundleTopLevel(), ['public']);
  });

  test('.env files inside an included directory are skipped', () {
    write('config/app.json', '{}');
    write('config/.env', 'APP_KEY=secret');
    write('config/.env.production', 'APP_KEY=secret');
    write('config/.envrc.sample', 'kept: not an .env file');
    write('config/nested/.ENV', 'APP_KEY=secret');
    write('config/nested/.env.', 'APP_KEY=secret');

    expect(copy(['config']).files, 2);
    expect(inBundle('config/app.json'), isTrue);
    expect(inBundle('config/.envrc.sample'), isTrue);
    expect(inBundle('config/.env'), isFalse);
    expect(inBundle('config/.env.production'), isFalse);
    expect(inBundle('config/nested/.ENV'), isFalse);
    expect(inBundle('config/nested/.env.'), isFalse);
  });

  test('paths outside the project, secrets and the bundle own are refused', () {
    write('.env', 'APP_KEY=secret');
    write('.env.production', 'APP_KEY=secret');
    final absolute = p.join(root.path, 'public');
    final errors = bundleIncludeErrors(root.path, [
      absolute,
      '../elsewhere',
      'public/../..',
      '.',
      '.env',
      '.env.production',
      'lib',
      'bin/server',
      'missing',
    ]);
    expect(errors, hasLength(9));
    expect(errors[0], contains('relative to the project'));
    expect(errors[1], contains('inside the project'));
    expect(errors[2], contains('inside the project'));
    expect(errors[3], contains('inside the project'));
    expect(errors[4], contains('secrets'));
    expect(errors[5], contains('secrets'));
    expect(errors[6], contains('belong to the built bundle'));
    expect(errors[7], contains('belong to the built bundle'));
    expect(errors[8], contains('not found'));
  });

  test('drive letters, other cases and trailing dots are refused too', () {
    // ASCII case and trailing dots: the cheap pass before the identity
    // checks. C:public is relative to the current directory of drive C.
    final errors = bundleIncludeErrors(root.path, [
      'C:public',
      'c:/public',
      'LIB',
      'Bin/server',
      'lib.',
      'bin ',
      '.ENV',
      '.env.',
      'config/.Env.local',
    ]);
    expect(errors, hasLength(9));
    expect(errors[0], contains('relative to the project'));
    expect(errors[1], contains('relative to the project'));
    for (final error in errors.sublist(2, 6)) {
      expect(error, contains('belong to the built bundle'));
    }
    for (final error in errors.sublist(6)) {
      expect(error, contains('secrets'));
    }
  });

  test('paths are checked after normalizing, as Windows and POSIX paths', () {
    // On Windows these normalize to C:\src\app\public and C:\src\app\lib:
    // absolute, so joining them to the bundle would drop the bundle.
    expect(p.windows.normalize('./C:/src/app/public'), r'C:\src\app\public');
    expect(p.windows.normalize('dummy/../C:/src/app/lib'), r'C:\src\app\lib');
    final errors = bundleIncludeErrors(root.path, [
      './C:/src/app/public',
      'dummy/../C:/src/app/lib',
      r'.\C:\src',
      r'\\server\share\public',
      r'\Windows',
      r'public::$DATA',
      r'public\..\..\elsewhere',
      r'..\elsewhere',
      r'x\..\LIB',
      r'config\.env',
    ]);
    expect(errors, hasLength(10));
    for (final error in errors.sublist(0, 6)) {
      expect(error, contains('relative to the project'));
    }
    expect(errors[6], contains('only paths inside the project'));
    expect(errors[7], contains('only paths inside the project'));
    expect(errors[8], contains('belong to the built bundle'));
    expect(errors[9], contains('secrets'));
  });

  test('a name the file system opens as bin/ or lib/ is refused (lıb)', () {
    // Simulated: on NTFS lıb (dotless ı) is lib, on Linux it is another
    // directory. The identity check asks the file system, not a case fold.
    write('lib/main.dart', 'void main() {}');
    write('bin/server.dart', 'void main() {}');
    write('lıb/x.dart', '');
    write('bın/x', '');
    expect(bundleIncludeErrors(root.path, ['lıb', 'bın']), isEmpty);
    final errors = bundleIncludeErrors(root.path, [
      'lıb',
      'bın',
    ], same: foldingFileSystem());
    expect(errors, hasLength(2));
    for (final error in errors) {
      expect(error, contains('belong to the built bundle'));
    }
  });

  test('a top-level name the OS opens as the bundle own is refused', () {
    // Here the project's lıb is not its lib (the source check passes); in
    // the built bundle the file system opens lıb as lib.
    write('lıb/x.dart', 'source');
    File(p.join(bundle, 'lib', 'libsqlite3.so'))
      ..createSync(recursive: true)
      ..writeAsStringSync('library');
    File(p.join(bundle, 'bin', 'server'))
      ..createSync(recursive: true)
      ..writeAsStringSync('launcher');
    final inBundleOnly = foldingFileSystem((path) => p.isWithin(bundle, path));
    expect(
      bundleIncludeErrors(root.path, ['lıb'], same: inBundleOnly),
      isEmpty,
      reason: 'before the build there is no bundle to compare with',
    );
    final result = copy(['lıb'], same: inBundleOnly);
    expect(result.errors.single, contains("would replace the bundle's own"));
    expect(result.files, 0);
    expect(
      File(p.join(bundle, 'lib', 'libsqlite3.so')).readAsStringSync(),
      'library',
    );
    expect(bundleTopLevel(), ['bin', 'lib']);
  });

  test('a path that holds or lies in the build output is refused', () {
    write('build/web/app.js', 'js');
    write('assets/app.css', 'css');
    final outputs = [p.join('build', 'server'), p.join('build', 'dartisan')];
    expect(
      bundleIncludeErrors(root.path, ['build/web', 'assets'], outputs: outputs),
      isEmpty,
    );
    write('build/server/bundle/bin/server', 'launcher');
    write('build/dartisan/bundle/bin/dartisan', 'launcher');
    final errors = bundleIncludeErrors(root.path, [
      'build',
      'build/server/bundle/bin',
      'build/dartisan',
    ], outputs: outputs);
    expect(errors, hasLength(3));
    for (final error in errors) {
      expect(error, contains('build output'));
    }
    // An absolute --output is compared as it is.
    expect(
      bundleIncludeErrors(
        root.path,
        ['assets'],
        outputs: [p.join(root.path, 'assets', 'out')],
      ).single,
      contains('build output'),
    );
  });

  test('a project with public/ is reminded when it is left out', () {
    expect(bundleIncludeHint(root.path, const []), isNull);
    write('public/index.html', '<p>');
    expect(
      bundleIncludeHint(root.path, const []),
      contains('--include public'),
    );
    expect(bundleIncludeHint(root.path, const ['database']), isNotNull);
    expect(bundleIncludeHint(root.path, const ['public']), isNull);
    expect(bundleIncludeHint(root.path, const ['public/css']), isNull);
    // Public is public/ where the file system says so (Windows, macOS).
    write('Public/x', '');
    expect(bundleIncludeHint(root.path, const ['Public']), isNotNull);
    expect(
      bundleIncludeHint(root.path, const ['Public'], same: foldingFileSystem()),
      isNull,
    );
  });

  group('symbolic links', () {
    late Directory outside;
    setUp(() => outside = Directory.systemTemp.createTempSync('outside'));
    tearDown(() => outside.deleteSync(recursive: true));

    void link(String path, String target) =>
        Link(p.join(root.path, path)).createSync(target, recursive: true);

    test('an include that leads outside the project is refused', () {
      File(p.join(outside.path, 'id_rsa')).writeAsStringSync('key');
      Directory(p.join(outside.path, 'css')).createSync();
      write('.env', 'APP_KEY=secret');
      write('public/index.html', '<p>');
      link('assets', outside.path);
      link('keys', p.join(outside.path, 'id_rsa'));
      link('config', root.path);
      link('settings', p.join(root.path, '.env'));
      link('web', p.join(root.path, 'public'));

      final errors = bundleIncludeErrors(root.path, [
        'assets',
        'keys',
        'config',
        'settings',
        'web',
        'assets/css',
      ]);
      expect(errors, hasLength(5));
      expect(errors[0], contains('assets: a symbolic link leads outside'));
      expect(errors[1], contains('keys: a symbolic link leads outside'));
      expect(errors[2], contains('config: only paths inside the project'));
      expect(errors[3], contains('settings: .env files hold secrets'));
      expect(errors[4], contains('assets/css: a symbolic link leads'));

      // A link inside the project is followed: web/ holds public/'s files.
      expect(copy(['web']).files, 1);
      expect(inBundle('web/index.html'), isTrue);
    });

    test("a link to the project's bin/, lib/ or .env is refused", () {
      write('lib/src/app.dart', 'source');
      write('bin/server.dart', 'void main() {}');
      write('.env.production', 'APP_KEY=secret');
      link('code', p.join(root.path, 'lib'));
      link('sources', p.join(root.path, 'lib', 'src'));
      link('tools', p.join(root.path, 'bin'));
      link('prod', p.join(root.path, '.env.production'));

      final errors = bundleIncludeErrors(root.path, [
        'code',
        'sources',
        'tools',
        'prod',
      ]);
      expect(errors, hasLength(4));
      expect(errors[0], contains('code: bin/ and lib/ belong'));
      expect(errors[1], contains('sources: bin/ and lib/ belong'));
      expect(errors[2], contains('tools: bin/ and lib/ belong'));
      expect(errors[3], contains('prod: .env files hold secrets'));
    });

    test('a link in the bundle to its bin/ or lib/ is not replaced', () {
      write('code/app.js', 'js');
      File(p.join(bundle, 'lib', 'libsqlite3.so'))
        ..createSync(recursive: true)
        ..writeAsStringSync('library');
      Link(p.join(bundle, 'code')).createSync(p.join(bundle, 'lib'));

      final result = copy(['code']);
      expect(result.errors.single, contains("would replace the bundle's own"));
      expect(
        File(p.join(bundle, 'lib', 'libsqlite3.so')).readAsStringSync(),
        'library',
      );
    });

    test('a bundle directory that is a link out of it is not written', () {
      write('public/css/app.css', 'body{}');
      Directory(bundle).createSync(recursive: true);
      Link(p.join(bundle, 'public')).createSync(outside.path);

      final result = copy(['public/css']);
      expect(result.errors.single, contains('outside the bundle'));
      expect(outside.listSync(), isEmpty);
    });

    test('the checks run again before the copy', () {
      File(p.join(outside.path, 'id_rsa')).writeAsStringSync('key');
      write('public/index.html', '<p>');
      expect(bundleIncludeErrors(root.path, ['public']), isEmpty);
      // During the compile public/ becomes a link out of the project.
      Directory(p.join(root.path, 'public')).deleteSync(recursive: true);
      link('public', outside.path);

      final result = copy(['public']);
      expect(result.errors.single, contains('leads outside the project'));
      expect(inBundle('public/id_rsa'), isFalse);
    });

    test('a directory swapped for a link while copying is skipped', () {
      File(p.join(outside.path, 'id_rsa')).writeAsStringSync('key');
      write('public/a/index.html', '<p>');
      write('public/b.css', 'css');
      final swapped = p.join(root.path, 'public', 'a');

      final result = copy(
        ['public'],
        beforeListing: (directory) {
          if (p.basename(directory) == 'a') {
            Directory(swapped).deleteSync(recursive: true);
            Link(swapped).createSync(outside.path);
          }
        },
      );
      expect(result.errors, isEmpty);
      expect(result.skipped, [p.join('public', 'a', 'id_rsa')]);
      expect(inBundle('public/a/id_rsa'), isFalse);
      expect(inBundle('public/b.css'), isTrue);
    });

    test('a link to the build output is refused before the first build', () {
      // The project is reached through a link (on macOS the temporary
      // directory is), and build/server does not exist yet.
      Directory(p.join(root.path, 'build')).createSync();
      link('out', p.join(root.path, 'build'));
      final project = p.join(outside.path, 'project');
      Link(project).createSync(root.path);

      expect(
        bundleIncludeErrors(project, ['out'], outputs: ['build/server']).single,
        contains('--include out: holds or lies in the build output'),
      );
    });

    test('links inside an included directory are not copied', () {
      File(p.join(outside.path, 'id_rsa')).writeAsStringSync('key');
      write('storage/app/public/avatar.png', 'png');
      write('public/index.html', '<p>');
      // What storage:link creates, and links that lead out of the project.
      link('public/storage', p.join(root.path, 'storage', 'app', 'public'));
      link('public/keys', outside.path);
      link('public/id_rsa', p.join(outside.path, 'id_rsa'));
      // Not copied either, though it stays inside public/.
      link('public/home.html', p.join(root.path, 'public', 'index.html'));

      expect(bundleIncludeErrors(root.path, ['public']), isEmpty);
      final result = copy(['public']);
      expect(result.files, 1);
      expect(result.skipped..sort(), [
        p.join('public', 'home.html'),
        p.join('public', 'id_rsa'),
        p.join('public', 'keys'),
        p.join('public', 'storage'),
      ]);
      expect(inBundle('public/index.html'), isTrue);
      expect(
        FileSystemEntity.typeSync(
          p.join(bundle, 'public', 'storage'),
          followLinks: false,
        ),
        FileSystemEntityType.notFound,
        reason: 'storage:link on the server creates the link',
      );
      expect(inBundle('public/id_rsa'), isFalse);
      expect(Directory(p.join(bundle, 'public', 'keys')).existsSync(), isFalse);
    });
  }, skip: Platform.isWindows ? 'symbolic links need Developer Mode' : false);

  test('a .env the file system opens under another name is refused', () {
    // The name check sees "settings"; the identity check sees .env.
    write('.env', 'APP_KEY=secret');
    write('settings', 'not a link here');
    expect(bundleIncludeErrors(root.path, ['settings']), isEmpty);
    final errors = bundleIncludeErrors(root.path, [
      'settings',
    ], same: (a, b) => p.basename(a) == 'settings' && p.basename(b) == '.env');
    expect(errors.single, contains('settings: .env files hold secrets'));
  });

  test('dartisan build refuses a wrong --include before the compile', () async {
    write('pubspec.yaml', 'name: app\n');
    Directory(p.join(root.path, 'bootstrap')).createSync();
    write('build/server/bundle/bin/server', 'launcher of an earlier build');
    // ignore: close_sinks (stdout of the zone, never opened)
    final out = _Capture();
    // ignore: close_sinks (stderr of the zone, never opened)
    final err = _Capture();
    final runner = CommandRunner<int>('dartisan', 'test')
      ..addCommand(BuildCommand());
    final code = await IOOverrides.runZoned(
      () => runner.run([
        'build',
        '--include',
        '../elsewhere',
        '--include',
        'build',
      ]),
      // The project is the cwd of this zone only: the process cwd is
      // shared with the other test files, which run at the same time.
      getCurrentDirectory: () => root,
      stdout: () => out,
      stderr: () => err,
    );
    expect(code, 1);
    expect('${err.buffer}', contains('--include ../elsewhere: only paths'));
    expect('${err.buffer}', contains('--include build: holds or lies in'));
    expect('${out.buffer}', isNot(contains('dart build')));
    expect(
      File(p.join(root.path, 'build/server/bundle/bin/server'))
          .readAsStringSync(),
      'launcher of an earlier build',
    );
  });
}

final class _Capture implements Stdout {
  final StringBuffer buffer = StringBuffer();

  @override
  void write(Object? object) => buffer.write(object);

  @override
  void writeln([Object? object = '']) => buffer.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
