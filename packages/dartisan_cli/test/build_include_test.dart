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
    void Function(String entry)? beforeEntry,
    void Function(String fresh)? beforeSwap,
  }) => copyBundleIncludes(
    root.path,
    bundle,
    includes,
    same: same,
    beforeListing: beforeListing,
    beforeEntry: beforeEntry,
    beforeSwap: beforeSwap,
  );

  /// The paths of [copy]'s skipped entries left out for [why], sorted.
  List<String> skippedFor(BundleIncludeCopy copy, IncludeSkip why) =>
      [...?copy.skipped[why]?.first]..sort();

  /// A file system that opens each name of [aliases] as the name it maps
  /// to (as Windows opens `LIB` as `lib`), for the paths [where] says. The
  /// operating system decides identity; this stands in for one whose rule
  /// the host does not have.
  SameEntity aliasFileSystem(
    Map<String, String> aliases, [
    bool Function(String path)? where,
  ]) {
    String opened(String path) =>
        p.join(p.dirname(path), aliases[p.basename(path)] ?? p.basename(path));
    return (a, b) =>
        (where == null || where(a)) &&
        p.equals(opened(a), opened(b)) &&
        FileSystemEntity.typeSync(opened(a)) != FileSystemEntityType.notFound;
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

  test('a failed copy leaves no partial copy and no staging', () {
    write('public/old.js', 'old');
    copy(['public']);
    write('public/new.js', 'new');

    final result = copy(
      ['public'],
      beforeListing: (_) =>
          throw const FileSystemException('No space left on device'),
    );
    expect(result.errors.single, contains('--include public: copy failed'));
    expect(
      result.errors.single,
      contains('no partial copy is left at public in the bundle'),
    );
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

  test('a failed swap whose restore fails too keeps the earlier copy', () {
    write('public/old.js', 'old');
    copy(['public']);
    write('public/new.js', 'new');

    final result = copy(
      ['public'],
      beforeSwap: (fresh) {
        // The new copy vanishes, and a file takes the target's place.
        Directory(fresh).deleteSync(recursive: true);
        File(p.join(bundle, 'public')).writeAsStringSync('in the way');
      },
    );
    final error = result.errors.single;
    expect(error, contains('could not be put back: it is in '));
    final old = error
        .substring(error.indexOf('it is in ') + 9)
        .replaceFirst(RegExp(r'\.$'), '');
    expect(File(p.join(old, 'old.js')).readAsStringSync(), 'old');
  });

  test('a failure to create the staging directory is an error', () {
    write('public/index.html', '<p>');
    File(bundle)
      ..createSync(recursive: true)
      ..writeAsStringSync('a file where the bundle should be');

    final result = copy(['public']);
    expect(result.errors.single, contains('--include public: copy failed'));
  });

  test('each include is checked again right before its own copy', () {
    write('public/index.html', '<p>');
    write('data/rows.csv', 'a,b');
    write('notes.txt', 'notes');

    final result = copy(
      ['public', 'data', 'notes.txt'],
      // While public/ is copied, data/ and notes.txt go away.
      beforeListing: (directory) {
        if (p.basename(directory) == 'public') {
          Directory(p.join(root.path, 'data')).deleteSync(recursive: true);
          File(p.join(root.path, 'notes.txt')).deleteSync();
        }
      },
    );
    expect(result.errors, [
      '--include data: not found in the project.',
      '--include notes.txt: not found in the project.',
    ]);
    expect(inBundle('public/index.html'), isTrue);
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

  test('the OS decides which names are bin/ and lib/', () {
    // A file system that opens sources as lib and tools as bin; on Linux
    // they are other directories.
    write('lib/main.dart', 'void main() {}');
    write('bin/server.dart', 'void main() {}');
    write('sources/x.dart', '');
    write('tools/x', '');
    expect(bundleIncludeErrors(root.path, ['sources', 'tools']), isEmpty);
    final errors = bundleIncludeErrors(root.path, [
      'sources',
      'tools',
    ], same: aliasFileSystem({'sources': 'lib', 'tools': 'bin'}));
    expect(errors, hasLength(2));
    for (final error in errors) {
      expect(error, contains('belong to the built bundle'));
    }
  });

  test('a top-level name the OS opens as the bundle own is refused', () {
    // The project's code/ is not its lib/ (the source check passes); in the
    // built bundle the file system opens code as lib.
    write('code/x.dart', 'source');
    write('public/index.html', '<p>');
    File(p.join(bundle, 'lib', 'libsqlite3.so'))
      ..createSync(recursive: true)
      ..writeAsStringSync('library');
    File(p.join(bundle, 'bin', 'server'))
      ..createSync(recursive: true)
      ..writeAsStringSync('launcher');
    final inBundleOnly = aliasFileSystem({
      'code': 'lib',
    }, (path) => p.isWithin(bundle, path));
    expect(
      bundleIncludeErrors(root.path, ['code'], same: inBundleOnly),
      isEmpty,
      reason: 'before the build there is no bundle to compare with',
    );
    // One refusal: nothing is copied, public/ neither.
    final result = copy(['public', 'code'], same: inBundleOnly);
    expect(result.errors.single, contains("the bundle's own bin/ or lib/"));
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
    // Public is public/ where the file system says so: on Windows and
    // macOS by default, not on Linux.
    final folds = File(p.join(root.path, 'PUBLIC', 'index.html')).existsSync();
    if (folds) {
      expect(bundleIncludeHint(root.path, const ['Public']), isNull);
    } else {
      write('Public/x', '');
      expect(bundleIncludeHint(root.path, const ['Public']), isNotNull);
    }
    expect(
      bundleIncludeHint(root.path, const [
        'Assets',
      ], same: aliasFileSystem({'Assets': 'public'})),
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
      expect(result.errors.single, contains("the bundle's own bin/ or lib/"));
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

    test('a directory swapped for a link while copying fails the include', () {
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
      expect(result.errors.single, contains('Changed while copying'));
      expect(result.errors.single, contains('no partial copy is left'));
      expect(result.files, 0);
      expect(Directory(bundle).listSync(), isEmpty);
    });

    test('a later include swapped for a link is checked before its copy', () {
      File(p.join(outside.path, 'id_rsa')).writeAsStringSync('key');
      write('.env', 'APP_KEY=secret');
      write('public/index.html', '<p>');
      write('data/rows.csv', 'a,b');
      write('notes.txt', 'notes');

      final result = copy(
        ['public', 'data', 'notes.txt'],
        // While public/ is copied, data/ becomes a link out of the project
        // and notes.txt a link to .env.
        beforeListing: (directory) {
          if (p.basename(directory) == 'public') {
            Directory(p.join(root.path, 'data')).deleteSync(recursive: true);
            link('data', outside.path);
            File(p.join(root.path, 'notes.txt')).deleteSync();
            link('notes.txt', p.join(root.path, '.env'));
          }
        },
      );
      expect(result.errors, hasLength(2));
      expect(result.errors[0], contains('data: a symbolic link leads outside'));
      expect(result.errors[1], contains('notes.txt: .env files hold secrets'));
      expect(inBundle('data/id_rsa'), isFalse);
      expect(inBundle('notes.txt'), isFalse);
      expect(bundleTopLevel(), ['public']);
    });

    test('an entry swapped for a link after the listing fails the include', () {
      write('config/.env', 'APP_KEY=secret');
      write('config/app.json', '{}');
      final entry = p.join(root.path, 'config', 'app.json');

      final result = copy(
        ['config'],
        beforeEntry: (path) {
          if (p.basename(path) == 'app.json') {
            File(entry).deleteSync();
            Link(entry).createSync(p.join(root.path, 'config', '.env'));
          }
        },
      );
      expect(result.errors.single, contains('--include config: copy failed'));
      expect(result.errors.single, contains('Changed while copying'));
      expect(Directory(bundle).listSync(), isEmpty);
    });

    test('a bundle directory turned into a link during the copy is not '
        'written through', () {
      write('public/css/app.css', 'body{}');
      File(p.join(outside.path, 'css', 'victim.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('theirs');
      Directory(p.join(bundle, 'lib')).createSync(recursive: true);
      write('assets/css/app.css', 'body{}');
      write('media/new/css/app.css', 'body{}');

      final result = copy(
        ['public/css', 'assets/css', 'media/new/css'],
        // While each include is copied, its parent in the bundle becomes
        // a link: out of the bundle, and into its lib/.
        beforeListing: (directory) {
          if (directory.endsWith(p.join('public', 'css'))) {
            Link(p.join(bundle, 'public')).createSync(outside.path);
          } else if (directory.endsWith(p.join('assets', 'css'))) {
            Link(p.join(bundle, 'assets')).createSync(p.join(bundle, 'lib'));
          } else if (directory.endsWith(p.join('new', 'css'))) {
            // media/new does not exist yet: it would be created through
            // the link.
            Link(p.join(bundle, 'media')).createSync(outside.path);
          }
        },
      );
      expect(result.errors, hasLength(3));
      for (final error in result.errors) {
        expect(error, contains('The bundle changed during the copy'));
        expect(error, contains('no partial copy is left'));
      }
      expect(
        File(p.join(outside.path, 'css', 'victim.txt')).readAsStringSync(),
        'theirs',
      );
      expect(
        File(p.join(outside.path, 'css', 'app.css')).existsSync(),
        isFalse,
      );
      expect(Directory(p.join(outside.path, 'new')).existsSync(), isFalse);
      expect(Directory(p.join(bundle, 'lib')).listSync(), isEmpty);
      expect(bundleTopLevel(), ['assets', 'lib', 'media', 'public']);
    });

    test('a link below the top level into the bundle own is refused', () {
      write('a/code/libsqlite3.so', 'not the library');
      write('b/code/libsqlite3.so', 'not the library');
      write('c/code/plugin.so', 'not the plugin');
      File(p.join(bundle, 'lib', 'libsqlite3.so'))
        ..createSync(recursive: true)
        ..writeAsStringSync('library');
      Directory(p.join(bundle, 'a')).createSync();
      Link(p.join(bundle, 'a', 'code')).createSync(p.join(bundle, 'lib'));
      Directory(p.join(bundle, 'b')).createSync();
      Link(p.join(bundle, 'b', 'code')).createSync(p.join(bundle, 'lib'));
      Directory(p.join(bundle, 'c')).createSync();
      Link(p.join(bundle, 'c', 'code')).createSync(p.join(bundle, 'lib'));
      // A link in lib/ whose target lies elsewhere: renaming it would
      // still write into lib/.
      Link(p.join(bundle, 'lib', 'plugin.so')).createSync(outside.path);

      // A file in the linked directory, the linked directory itself, and
      // a link in it.
      final result = copy([
        'a/code/libsqlite3.so',
        'b/code',
        'c/code/plugin.so',
      ]);
      expect(result.errors, hasLength(3));
      for (final error in result.errors) {
        expect(error, contains("the bundle's own bin/ or lib/"));
      }
      expect(
        File(p.join(bundle, 'lib', 'libsqlite3.so')).readAsStringSync(),
        'library',
      );
    });

    test('the skipped entries are counted; ten are named', () {
      write('public/index.html', '<p>');
      for (var i = 1; i <= 12; i++) {
        link('public/link$i', p.join(root.path, 'public', 'index.html'));
      }
      final entries = copy(['public']).skipped[IncludeSkip.link]!;
      expect(entries.count, 12);
      expect(entries.first, hasLength(SkippedEntries.kept));
      expect('$entries', endsWith(' and 2 more'));
    });

    test('a bundle that is a symbolic link is refused, once', () {
      write('public/index.html', '<p>');
      write('data/rows.csv', 'a,b');
      write('notes.txt', 'notes');
      File(p.join(outside.path, 'public', 'keep.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('theirs');
      Directory(p.dirname(bundle)).createSync(recursive: true);
      Link(bundle).createSync(outside.path);

      final result = copy(['public', 'data', 'notes.txt']);
      expect(result.errors, [
        '--include: the bundle $bundle is a symbolic link; nothing is copied.',
      ]);
      expect(
        File(p.join(outside.path, 'public', 'keep.txt')).readAsStringSync(),
        'theirs',
      );
      expect(
        File(p.join(outside.path, 'public', 'index.html')).existsSync(),
        isFalse,
      );
    });

    test('a link between bundle directories is not written through', () {
      write('assets/css/app.css', 'body{}');
      Directory(p.join(bundle, 'other')).createSync(recursive: true);

      final result = copy(
        ['assets/css'],
        // While the include is copied, its parent in the bundle becomes a
        // link to another directory of the bundle.
        beforeListing: (directory) {
          if (directory.endsWith(p.join('assets', 'css'))) {
            Link(p.join(bundle, 'assets')).createSync(p.join(bundle, 'other'));
          }
        },
      );
      expect(result.errors.single, contains('is a symbolic link'));
      expect(Directory(p.join(bundle, 'other')).listSync(), isEmpty);
    });

    test('a link loop is told apart from a missing path', () {
      link('loop', p.join(root.path, 'loop2'));
      link('loop2', p.join(root.path, 'loop'));
      write('public/a.txt', 'a');
      expect(bundleIncludeErrors(root.path, ['loop', 'missing']), [
        contains('loop: cannot be resolved ('),
        '--include missing: not found in the project.',
      ]);

      final entry = p.join(root.path, 'public', 'a.txt');
      final result = copy(
        ['public'],
        beforeEntry: (path) {
          if (p.basename(path) == 'a.txt') {
            File(entry).deleteSync();
            Link(entry).createSync(entry);
          }
        },
      );
      expect(
        result.errors.single,
        contains('Cannot be resolved while copying'),
      );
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
      expect(skippedFor(result, IncludeSkip.link), [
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

  test('an entry gone during the copy fails the include', () {
    write('data/a.csv', 'a');
    write('data/b.csv', 'b');

    final result = copy(
      ['data'],
      beforeEntry: (path) {
        final other = p.join(root.path, 'data', 'b.csv');
        if (p.basename(path) == 'a.csv' && File(other).existsSync()) {
          File(other).deleteSync();
        } else if (p.basename(path) == 'b.csv' &&
            File(p.join(root.path, 'data', 'a.csv')).existsSync()) {
          File(p.join(root.path, 'data', 'a.csv')).deleteSync();
        }
      },
    );
    expect(result.errors.single, contains('Gone while copying'));
    expect(result.errors.single, contains('no partial copy is left'));
    expect(Directory(bundle).listSync(), isEmpty);
  });

  test('a file system error while checking is a refusal', () {
    write('public/index.html', '<p>');
    final errors = bundleIncludeErrors(root.path, [
      'public',
    ], same: (a, b) => throw FileSystemException('Input/output error', a));
    expect(
      errors.single,
      contains('--include public: could not be checked (Input/output error'),
    );
  });

  test('SkippedEntries counts every entry and keeps ten names', () {
    final entries = SkippedEntries();
    for (var i = 1; i <= 12; i++) {
      entries.add('public/link$i');
    }
    expect(entries.count, 12);
    expect(entries.first, [for (var i = 1; i <= 10; i++) 'public/link$i']);
    final more = SkippedEntries()
      ..add('assets/a')
      ..addAll(entries);
    expect(more.count, 13);
    expect(more.first, hasLength(SkippedEntries.kept));
    expect('$more', endsWith(' and 3 more'));
  });

  test('two spellings of one parent share it where the OS folds case', () {
    write('public/js/app.js', 'js');
    write('public/css/app.css', 'css');
    if (!File(p.join(root.path, 'PUBLIC', 'js', 'app.js')).existsSync()) {
      markTestSkipped('this file system tells Public from public');
      return;
    }
    final result = copy(['public/js', 'Public/css']);
    expect(result.errors, isEmpty);
    expect(inBundle('public/js/app.js'), isTrue);
    expect(inBundle('public/css/app.css'), isTrue);
  });

  group('device nodes', () {
    test('a device is not read, inside a directory or as the include', () {
      write('public/index.html', '<p>');
      for (final path in ['public/null', 'null']) {
        final made = Process.runSync('cp', [
          '-a',
          '/dev/null',
          p.join(root.path, path),
        ]);
        if (made.exitCode != 0) {
          markTestSkipped('cannot make a device node here: ${made.stderr}');
          return;
        }
      }
      final result = copy(['public']);
      expect(result.errors, isEmpty);
      expect(skippedFor(result, IncludeSkip.special), [
        p.join('public', 'null'),
      ]);
      expect(
        bundleIncludeErrors(root.path, ['null']).single,
        contains('null: not a regular file or directory'),
      );
    });
  }, testOn: 'linux');

  group('named pipes', () {
    void mkfifo(String path) {
      Directory(p.dirname(p.join(root.path, path))).createSync(recursive: true);
      final made = Process.runSync('mkfifo', [p.join(root.path, path)]);
      expect(made.exitCode, 0, reason: '${made.stderr}');
    }

    test('a pipe inside an included directory is skipped, not read', () {
      write('public/index.html', '<p>');
      mkfifo('public/feed');

      final result = copy(['public']);
      expect(result.errors, isEmpty);
      expect(result.files, 1);
      expect(skippedFor(result, IncludeSkip.special), [
        p.join('public', 'feed'),
      ]);
    });

    test('a pipe as the include itself is refused', () {
      mkfifo('feed');
      expect(
        bundleIncludeErrors(root.path, ['feed']).single,
        contains('feed: not a regular file or directory'),
      );
    });
  }, skip: Platform.isWindows ? 'no mkfifo on Windows' : false);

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

  group('dartisan build after an injected compile', () {
    /// Runs `dartisan build` with [args] in the project, with [compile] in
    /// place of `dart build cli`; its exit code, stdout and stderr.
    Future<(int?, String, String)> build(
      List<String> args,
      void Function() compile,
    ) async {
      write('pubspec.yaml', 'name: app\n');
      Directory(p.join(root.path, 'bootstrap')).createSync();
      // ignore: close_sinks (stdout of the zone, never opened)
      final out = _Capture();
      // ignore: close_sinks (stderr of the zone, never opened)
      final err = _Capture();
      final runner = CommandRunner<int>('dartisan', 'test')
        ..addCommand(
          BuildCommand(
            build: (arguments, project) async {
              expect(arguments.take(2), ['build', 'cli']);
              compile();
              return 0;
            },
          ),
        );
      final code = await IOOverrides.runZoned(
        () => runner.run(['build', ...args]),
        getCurrentDirectory: () => root,
        stdout: () => out,
        stderr: () => err,
      );
      return (code, '${out.buffer}', '${err.buffer}');
    }

    /// What `dart build cli` leaves: a launcher of 1.5 MiB.
    void launcher() => File(p.join(bundle, 'bin', 'server'))
      ..createSync(recursive: true)
      ..writeAsBytesSync(List.filled(1536 * 1024, 0));

    test('copies the includes into the built bundle and sums its size', () async {
      write('public/app.css', 'body{}');
      if (!Platform.isWindows) {
        Link(p.join(root.path, 'public', 'storage'))
            .createSync(p.join(root.path, 'storage'));
      }
      final (code, out, err) = await build(['--include', 'public'], launcher);
      expect(err, isEmpty);
      expect(code, 0);
      expect(out, contains('Included public (1 files).'));
      expect(out, contains('(1.5 MB; run bin/'));
      expect(inBundle('public/app.css'), isTrue);
      if (!Platform.isWindows) {
        expect('Not copied'.allMatches(out), hasLength(1));
        expect(
          out,
          contains(
            'Not copied (symbolic links; include their target, or create '
            'them on the server (storage:link)): ${p.join('public', 'storage')}.',
          ),
        );
      }
    });

    test('a refusal after the compile fails the build', () async {
      write('public/app.css', 'body{}');
      final (code, out, err) = await build(['--include', 'public'], () {
        launcher();
        // The project changed during the compile.
        Directory(p.join(root.path, 'public')).deleteSync(recursive: true);
      });
      expect(code, 1);
      expect(err, contains('--include public: not found in the project.'));
      expect(out, isNot(contains('Built ')));
    });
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
