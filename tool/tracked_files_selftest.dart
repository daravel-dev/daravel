import 'dart:convert';
import 'dart:io';

import 'tracked_files.dart';

/// Tests of tool/tracked_files.dart and tool/tracked_files_check.dart, run
/// in CI: `dart run tool/tracked_files_selftest.dart` (a plain program, as
/// the workspace root has no `package:test`). The hook `tool/hooks/pre-push`
/// itself is not run here: what it does with the commits is the
/// `--commits` mode, which is.
///
/// The repository it makes is in a temporary directory, and git runs there
/// without the `GIT_*` variables of the caller and without the
/// configuration files of the user and the system: inside a hook or
/// `git rebase -x` of a linked worktree `GIT_DIR` names the real
/// repository, and a hook of the user would refuse a commit. Its files are
/// added with `-f`, as an ignore file of the user (git reads
/// `~/.config/git/ignore` without being told) may name them. The one run
/// on the repository it is started in has the caller's environment as it
/// is: it only reads, and that repository may be trusted by a
/// `safe.directory` of the user.
void main() {
  var failures = 0;
  void check(String name, Object? actual, Object? expected) {
    if ('$actual' == '$expected') {
      stdout.writeln('ok   $name');
    } else {
      failures++;
      stderr.writeln('FAIL $name\n  expected: $expected\n  actual:   $actual');
    }
  }

  const env = 'an environment file';
  const key = 'a private key or a key store';
  const credentials = 'a credentials file';
  const database = 'a database file or a dump';
  const local = 'kept local by the maintainers (.gitignore)';
  const refused = {
    env: [
      '.env',
      './.env',
      '.env.local',
      'apps/daravel_starter/.env',
      'apps/daravel_starter/.env.production',
      r'apps\daravel_starter\.env.local',
      'apps/x/.ENV',
      'apps/x/.ENV.EXAMPLE',
      'apps/x/.env~example',
      'apps/x/.env.local.env.example',
      'apps/x/.env/aenv.example',
      '.envrc',
      'apps/x/.env~',
      'apps/x/.env.example.docker',
      'apps/x/.env.example/a',
      'apps/x/.env/secrets',
      'apps/x/.envrc',
      'apps/x/prod.env',
      'deploy/staging.ENV',
    ],
    key: [
      'deploy/server.pem',
      'certs/app.P12',
      'certs/app.pfx',
      'ios/AuthKey_ABC123.p8',
      'android/release.jks',
      'android/upload.keystore',
      'ops/tls.key',
      'ops/putty.ppk',
      'id_rsa',
      'home/.ssh/id_dsa',
      'home/.ssh/id_ecdsa',
      'home/.ssh/id_ecdsa_sk',
      'home/.ssh/id_ed25519',
      'home/.ssh/id_ed25519_sk',
      'home/.ssh/id_rsa.bak',
      'home/.ssh/id_rsa.pub.bak',
    ],
    credentials: [
      'pub-credentials.json',
      'tool/credentials.json',
      'android/app/google-services.json',
      'ios/Runner/GoogleService-Info.plist',
      'client_secret.json',
      'apps/x/client_secret_123.apps.json',
      'android/key.properties',
      'apps/x/my-service-account-prod.json',
      'apps/x/service_account.json',
      'apps/x/serviceAccountKey.json',
      'apps/x/demo-firebase-adminsdk-ab12.json',
      '.npmrc',
      'apps/x/.netrc',
      'apps/x/.pypirc',
      'apps/x/.htpasswd',
      '.mcp.json',
      'apps/mcp_demo/.mcp.json',
    ],
    database: [
      'apps/daravel_starter/database/database.sqlite',
      'apps/x/database.sqlite-journal',
      'apps/x/database.sqlite-wal',
      'apps/x/database.sqlite-shm',
      'apps/x/app.sqlite3',
      'apps/x/app.sqlite3-wal',
      'data/app.db',
      'data/app.db-journal',
      'data/app.db-wal',
      'data/app.db-shm',
      'data/APP.DB',
      'backup/users.dump',
      'backup/dump.rdb',
    ],
    local: [
      'CLAUDE.md',
      'CLAUDE.local.md',
      'packages/daravel/AGENTS.md',
      'apps/x/GEMINI.md',
      '.claude/settings.local.json',
      'apps/x/.claude/settings.json',
      'BLUEPRINT_V3.md',
      'docs/BLUEPRINT_NEXT',
      'BLUEPRINT_parts/one.md',
      'docs/reviews/2026-10-24.md',
      './docs/reviews/2026-10-24.md',
      '././docs/reviews/2026-10-24.md',
      'docs/reviews/.env.example',
      '.claude/.env.example',
      'docs/external-reviews/a.md',
      'reviews/notes.md',
      'docs/keputusan/04.md',
      './docs/keputusan/sub/a.md',
    ],
  };
  for (final MapEntry(key: what, value: paths) in refused.entries) {
    for (final path in paths) {
      check('refused: $path', untrackedKind(path), what);
    }
  }
  // Each stands next to a pattern: one character or one anchor away.
  for (final path in const [
    // The allowed one, and what only begins or ends like an environment
    // file.
    '.env.example',
    'apps/daravel_starter/.env.example',
    r'apps\daravel_starter\.env.example',
    './.env.example',
    'packages/daravel/lib/src/foundation/env.dart',
    'packages/daravel/lib/src/foundation/x.env.dart',
    'docs/guide/environment.md',
    'apps/x/.environment',
    'apps/x/.envoy.yaml',
    'apps/x/.envrc.md',
    'apps/x/x.envrc',
    'apps/x/Xenvrc',
    'apps/x/env',
    'apps/x/a.envelope',
    'apps/x/Xenv',
    'apps/x/dotenv',
    // Keys: a name is not an extension, and a public key is no secret.
    'packages/daravel/lib/src/routing/key.dart',
    'packages/daravel/lib/src/database/keystore.dart',
    'packages/x/lib/x.keystore.dart',
    'packages/x/lib/turnkey',
    'packages/x/lib/monkey',
    'packages/x/lib/pem',
    'packages/x/lib/xpem',
    'packages/x/lib/p12',
    'packages/x/lib/server.pem.dart',
    'docs/guide/tls.key.md',
    'id_rsa.pub',
    'home/.ssh/id_ed25519.pub',
    'home/.ssh/id_ecdsa_sk.pub',
    'home/.ssh/id_rsa_helper.dart',
    'home/.ssh/id_rsa.d/known',
    'home/.ssh/id_rsax',
    'home/.ssh/xid_rsa',
    'home/.ssh/id_xyz',
    // Credentials: the whole name, not its end or its middle.
    'packages/daravel_google/lib/src/service_account.dart',
    'packages/daravel_google/lib/src/credentials.dart',
    'packages/daravel_payments/lib/src/secrets.dart',
    'packages/daravel/lib/src/broadcasting/secretbox.dart',
    'packages/daravel_reverb_client/test/fixtures/secretbox_nacl.json',
    'apps/x/mycredentials.json',
    'apps/x/pub-credentials_json',
    'apps/x/credentials_json',
    'apps/x/google-services_json',
    'apps/x/GoogleService-Info_plist',
    'apps/x/client_secret_json',
    'apps/x/key_properties',
    'apps/x/_npmrc',
    'apps/x/_netrc',
    'apps/x/_pypirc',
    'apps/x/_htpasswd',
    'apps/x/_mcp.json',
    'apps/x/.mcp_json',
    'apps/x/service_account_json',
    'apps/x/x-firebase-adminsdk_json',
    'apps/x/credentials.json.md',
    'apps/x/xpub-credentials.json',
    'apps/x/google-services.json.md',
    'apps/x/xgoogle-services.json',
    'apps/x/xclient_secret.json',
    'apps/x/client_secret.md',
    'apps/x/monkey.properties',
    'apps/x/key.properties.md',
    'apps/x/service/account.json',
    'apps/x/service_account/readme.md',
    'apps/x/service_account/config.json',
    'apps/x/firebase-adminsdk/readme.md',
    'apps/x/firebase-adminsdk/config.json',
    'apps/x/client_secret/config.json',
    'apps/x/npmrc',
    'apps/x/x.npmrc',
    'apps/x/.npmrc.md',
    'apps/x/x.netrc',
    'apps/x/x.htpasswd',
    'apps/x/x.mcp.json',
    'apps/x/mcp.json',
    // Databases: the extension, with its dot, at the end.
    'packages/daravel/lib/src/database/db.dart',
    'packages/daravel/lib/src/database/sqlite.dart',
    'packages/daravel/lib/src/database/my.db.dart',
    'packages/daravel/lib/src/database/sqlite3',
    'packages/daravel/lib/src/database/xdb',
    'packages/daravel/lib/src/database/a.sqlite-walrus',
    'packages/daravel/lib/src/database/a.db-backup',
    'database/migrations/dump.dart',
    'database/migrations/dump',
    'database/migrations/a.dumps',
    'database/schema.sql',
    // Kept local: as `.gitignore` spells them, capitals and all.
    'packages/daravel/lib/src/database/schema/blueprint.dart',
    'packages/daravel/test/database/blueprint_test.dart',
    'docs/guide/blueprint_columns.md',
    'docs/BLUEPRINT.md',
    'docs/MY_BLUEPRINT_V1.md',
    'docs/guide/agents.md',
    'docs/claude.md',
    'docs/gemini.md',
    'docs/XCLAUDE.md',
    'docs/CLAUDE.md.txt',
    'docs/CLAUDE.other.md',
    'docs/CLAUDE_local.md',
    'docs/AGENTS_md',
    'apps/x/_claude/settings.json',
    'apps/x/.claudeignore',
    'apps/x/claude.dart',
    'apps/x/claude/settings.json',
    'apps/x/x.claude/settings.json',
    'docs/guide/reviews/index.md',
    'packages/x/reviews/model.dart',
    'packages/x/docs/reviews/a.md',
    'docs/reviews.md',
    'docs/external-reviews.md',
    'docs/keputusan.md',
    'docs/guide/keputusan/index.md',
    'packages/x/docs/keputusan/a.md',
    'README.md',
  ]) {
    check('tracked: $path', untrackedKind(path), null);
  }
  check(
    'one line for each refused path, once',
    untrackedProblems(const [
      'README.md',
      'apps/a/.env',
      'ops/tls.key',
      'apps/a/.env',
    ]),
    ['apps/a/.env: $env.', 'ops/tls.key: $key.'],
  );

  // The check program, on this repository and on one made here.
  final program = Platform.script
      .resolve('tracked_files_check.dart')
      .toFilePath();
  final own = Process.runSync(
    Platform.resolvedExecutable,
    [program],
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  check('the repository passes', '${own.exitCode} ${own.stderr}', '0 ');

  final temporary = Directory.systemTemp.createTempSync('tracked_files_');
  try {
    final noSettings = File('${temporary.path}/gitconfig')
      ..writeAsStringSync('');
    final environment = {
      for (final MapEntry(:key, :value) in Platform.environment.entries)
        if (!key.toUpperCase().startsWith('GIT_')) key: value,
      'GIT_CONFIG_GLOBAL': noSettings.path,
      'GIT_CONFIG_NOSYSTEM': '1',
      // From a directory below this one git looks no further up than it.
      'GIT_CEILING_DIRECTORIES': temporary.path,
    };
    ProcessResult run(List<String> args, {required String directory}) =>
        Process.runSync(
          Platform.resolvedExecutable,
          [program, ...args],
          workingDirectory: directory,
          environment: environment,
          includeParentEnvironment: false,
          stdoutEncoding: utf8,
          stderrEncoding: utf8,
        );
    final outside = Directory('${temporary.path}/none')..createSync();
    check(
      'outside a repository: 2',
      run(const [], directory: outside.path).exitCode,
      2,
    );

    final root = (Directory('${temporary.path}/repository')..createSync()).path;
    void git(List<String> args) {
      final result = Process.runSync(
        'git',
        [
          '-c',
          'user.name=Self Test',
          '-c',
          'user.email=selftest@example.test',
          '-c',
          'commit.gpgsign=false',
          '-c',
          'tag.gpgsign=false',
          ...args,
        ],
        workingDirectory: root,
        environment: environment,
        includeParentEnvironment: false,
      );
      if (result.exitCode != 0) {
        failures++;
        stderr.writeln('FAIL git ${args.join(' ')}: ${result.stderr}');
      }
    }

    void write(String path, [String text = 'x']) => File('$root/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync(text);
    void commit(String message) {
      git(const ['add', '-f', '-A']);
      git(['commit', '-q', '-m', message]);
    }

    git(const ['init', '-q']);
    write('README.md');
    write('lib/my dir/ключ.dart');
    commit('first');
    git(const ['tag', 'first']);
    check(
      'a made repository passes',
      run(const [], directory: root).exitCode,
      0,
    );
    // In a repository that passes: neither is taken for a run without an
    // argument, nor for one over every commit.
    check(
      'an argument it does not know: 2',
      run(const ['--stdin'], directory: root).exitCode,
      2,
    );
    check(
      '--commits without revisions: 2',
      run(const ['--commits'], directory: root).exitCode,
      2,
    );

    write('apps/x/.env', 'APP_KEY=k');
    write('lib/my dir/ключ.pem');
    commit('adds two files that are not to be tracked');
    git(const ['tag', 'added']);
    final tree = run(const [], directory: '$root/lib');
    check('tracked files are refused: 1', tree.exitCode, 1);
    check(
      'from a subdirectory the whole repository is read, a name with a '
      'space and letters outside ASCII too',
      [
        '${tree.stderr}'.contains('- apps/x/.env: $env.'),
        '${tree.stderr}'.contains('- lib/my dir/ключ.pem: $key.'),
      ],
      [true, true],
    );

    File('$root/apps/x/.env').deleteSync();
    File('$root/lib/my dir/ключ.pem').deleteSync();
    write('lib/a.dart');
    commit('removes them');
    git(const ['tag', 'removed']);
    check(
      'a tree without them passes',
      run(const [], directory: root).exitCode,
      0,
    );
    final pushed = run(const [
      '--commits',
      'removed',
      '--not',
      'first',
    ], directory: root);
    check(
      '--commits: a file a later commit removes is refused',
      [
        pushed.exitCode,
        '${pushed.stderr}'.contains('- apps/x/.env: $env.'),
        '${pushed.stderr}'.contains('- lib/my dir/ключ.pem: $key.'),
      ],
      [1, true, true],
    );
    check(
      '--commits: the commits behind `--not` are not read',
      run(const [
        '--commits',
        'removed',
        '--not',
        'added',
      ], directory: root).exitCode,
      0,
    );
    check(
      '--commits: the first commit of a repository is read',
      '${run(const ['--commits', 'first'], directory: root).stdout}'.startsWith(
        'None of 2 file(s) these commits add ',
      ),
      true,
    );
    git(const ['config', 'log.showRoot', 'false']);
    check(
      '--commits: the first commit is read with log.showRoot=false too',
      '${run(const ['--commits', 'first'], directory: root).stdout}'.startsWith(
        'None of 2 file(s) these commits add ',
      ),
      true,
    );
    git(const ['mv', 'lib/a.dart', 'lib/a.env']);
    commit('renames a file to a name that is not to be tracked');
    git(const ['tag', 'renamed']);
    final renamed = run(const [
      '--commits',
      'renamed',
      '--not',
      'removed',
    ], directory: root);
    check(
      '--commits: a rename to a refused name is refused',
      [renamed.exitCode, '${renamed.stderr}'.contains('- lib/a.env: $env.')],
      [1, true],
    );
    git(const ['mv', 'lib/a.env', 'lib/a.dart']);
    commit('renames it back');
    git(const ['tag', 'back']);

    // A file that only the merge commit adds.
    git(const ['checkout', '-q', '-b', 'side', 'first']);
    write('lib/side.dart');
    commit('side');
    git(const ['checkout', '-q', '-']);
    git(const ['merge', '-q', '--no-ff', '--no-commit', 'side']);
    write('data/app.db');
    commit('merge');
    final merged = run(const [
      '--commits',
      'HEAD',
      '--not',
      'back',
      'side',
    ], directory: root);
    check(
      '--commits: a file a merge commit adds is refused',
      [
        merged.exitCode,
        '${merged.stderr}'.contains('- data/app.db: $database.'),
      ],
      [1, true],
    );

    final unknown = run(const [
      '--commits',
      'no-such-revision',
    ], directory: root);
    check(
      '--commits: a revision git does not know: 2, and it says so',
      [
        unknown.exitCode,
        '${unknown.stderr}'.contains('so no file was checked'),
      ],
      [2, true],
    );
  } finally {
    temporary.deleteSync(recursive: true);
  }

  if (failures > 0) {
    stderr.writeln('$failures failure(s).');
    exitCode = 1;
  }
}
