import 'dart:io';

import 'package:args/command_runner.dart';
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

  test('directories and files are copied at the same relative path', () {
    write('public/css/app.css', 'body{}');
    write('public/index.html', '<p>');
    write('redis/lua/score.lua', 'return 1');
    write('database/schema.sql', 'select 1;');

    final includes = ['public', 'redis/lua', 'database/schema.sql'];
    expect(bundleIncludeErrors(root.path, includes), isEmpty);
    expect(copyBundleIncludes(root.path, bundle, includes).files, 4);
    expect(inBundle('public/css/app.css'), isTrue);
    expect(inBundle('public/index.html'), isTrue);
    expect(inBundle('redis/lua/score.lua'), isTrue);
    expect(inBundle('database/schema.sql'), isTrue);
  });

  test('a directory replaces the copy of an earlier build', () {
    write('public/old.js', 'old');
    copyBundleIncludes(root.path, bundle, ['public']);
    File(p.join(root.path, 'public', 'old.js')).deleteSync();
    write('public/new.js', 'new');

    copyBundleIncludes(root.path, bundle, ['public']);
    expect(inBundle('public/old.js'), isFalse);
    expect(inBundle('public/new.js'), isTrue);
  });

  test('.env files inside an included directory are skipped', () {
    write('config/app.json', '{}');
    write('config/.env', 'APP_KEY=secret');
    write('config/.env.production', 'APP_KEY=secret');
    write('config/.envrc.sample', 'kept: not an .env file');

    write('config/nested/.ENV', 'APP_KEY=secret');
    write('config/nested/.env.', 'APP_KEY=secret');

    expect(copyBundleIncludes(root.path, bundle, ['config']).files, 2);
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
  });

  test('drive letters, other cases and trailing dots are refused too', () {
    // A case-insensitive file system (Windows, macOS) writes LIB into the
    // bundle's lib/, and Windows drops trailing dots and spaces from a
    // name; C:public is relative to the current directory of drive C.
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

  test(
    'a file replaces a directory of the same name from an earlier build',
    () {
      write('database/seed/a.sql', 'select 1;');
      copyBundleIncludes(root.path, bundle, ['database/seed']);
      Directory(p.join(root.path, 'database', 'seed'))
          .deleteSync(recursive: true);
      write('database/seed', 'a file now');

      expect(copyBundleIncludes(root.path, bundle, ['database/seed']).files, 1);
      expect(
        File(p.join(bundle, 'database', 'seed')).readAsStringSync(),
        'a file now',
      );
    },
  );

  group('symbolic links', () {
    late Directory outside;
    setUp(() => outside = Directory.systemTemp.createTempSync('outside'));
    tearDown(() => outside.deleteSync(recursive: true));

    void link(String path, String target) =>
        Link(p.join(root.path, path)).createSync(target, recursive: true);

    test('an include that leads outside the project is refused', () {
      File(p.join(outside.path, 'id_rsa')).writeAsStringSync('key');
      write('.env', 'APP_KEY=secret');
      write('public/index.html', '<p>');
      link('assets', outside.path);
      link('keys', p.join(outside.path, 'id_rsa'));
      link('config', root.path);
      link('settings', p.join(root.path, '.env'));
      link('web', p.join(root.path, 'public'));
      Directory(p.join(outside.path, 'css')).createSync();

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
      expect(copyBundleIncludes(root.path, bundle, ['web']).files, 1);
      expect(inBundle('web/index.html'), isTrue);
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

      expect(bundleIncludeErrors(root.path, ['public']), isEmpty);
      final copy = copyBundleIncludes(root.path, bundle, ['public']);
      expect(copy.files, 1);
      expect(copy.skippedLinks..sort(), [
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
