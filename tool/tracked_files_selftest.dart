import 'dart:io';

import 'tracked_files.dart';

/// Tests of tool/tracked_files.dart, run in CI:
/// `dart run tool/tracked_files_selftest.dart` (a plain program, as the
/// workspace root has no `package:test`).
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

  const refused = {
    '.env': 'an environment file',
    'apps/daravel_starter/.env': 'an environment file',
    'apps/daravel_starter/.env.production': 'an environment file',
    r'apps\daravel_starter\.env.local': 'an environment file',
    'deploy/server.pem': 'a private key or a key store',
    'certs/app.P12': 'a private key or a key store',
    'android/upload.keystore': 'a private key or a key store',
    'ops/tls.key': 'a private key or a key store',
    'home/.ssh/id_ed25519': 'a private key or a key store',
    'id_rsa': 'a private key or a key store',
    'pub-credentials.json': 'a credentials file',
    'tool/credentials.json': 'a credentials file',
    'apps/x/my-service-account-prod.json': 'a credentials file',
    'apps/x/service_account.json': 'a credentials file',
    '.npmrc': 'a credentials file',
    'apps/daravel_starter/database/database.sqlite':
        'a database file or a dump',
    'apps/x/database.sqlite-wal': 'a database file or a dump',
    'backup/users.dump': 'a database file or a dump',
    'data/app.db': 'a database file or a dump',
    'CLAUDE.md': 'kept local by the maintainers (.gitignore)',
    'packages/daravel/AGENTS.md': 'kept local by the maintainers (.gitignore)',
    '.claude/settings.local.json': 'kept local by the maintainers (.gitignore)',
    'apps/x/.claude/settings.json':
        'kept local by the maintainers (.gitignore)',
    '.mcp.json': 'kept local by the maintainers (.gitignore)',
    'BLUEPRINT_V3.md': 'kept local by the maintainers (.gitignore)',
    'docs/reviews/2026-10-24.md': 'kept local by the maintainers (.gitignore)',
    'docs/external-reviews/a.md': 'kept local by the maintainers (.gitignore)',
    'reviews/notes.md': 'kept local by the maintainers (.gitignore)',
  };
  for (final MapEntry(key: path, value: what) in refused.entries) {
    check('refused: $path', untrackedKind(path), what);
  }
  for (final path in const [
    'apps/daravel_starter/.env.example',
    '.env.example',
    'packages/daravel/lib/src/foundation/env.dart',
    'docs/guide/environment.md',
    'packages/daravel_google/lib/src/service_account.dart',
    'packages/daravel_google/lib/src/credentials.dart',
    'packages/daravel_payments/lib/src/secrets.dart',
    'packages/daravel/lib/src/broadcasting/secretbox.dart',
    'packages/daravel_reverb_client/test/fixtures/secretbox_nacl.json',
    'packages/daravel/lib/src/database/keystore.dart',
    'packages/daravel/lib/src/routing/key.dart',
    'id_rsa.pub',
    'docs/guide/reviews/index.md',
    'packages/x/reviews/model.dart',
    'docs/BLUEPRINT.md',
    'packages/daravel/lib/src/database/db.dart',
    'packages/daravel/lib/src/database/sqlite.dart',
    'database/migrations/dump.dart',
    'README.md',
    'apps/x/claude.dart',
  ]) {
    check('tracked: $path', untrackedKind(path), null);
  }
  check(
    'one line for each refused path',
    untrackedProblems(const ['README.md', 'apps/a/.env', 'ops/tls.key']),
    [
      'apps/a/.env: an environment file.',
      'ops/tls.key: a private key or a key store.',
    ],
  );

  final listed = Process.runSync('git', ['ls-files', '-z']);
  check('git ls-files runs', listed.exitCode, 0);
  check(
    'the repository passes',
    untrackedProblems(
      '${listed.stdout}'.split('\x00').where((path) => path.isNotEmpty),
    ),
    <String>[],
  );
  if (failures > 0) {
    stderr.writeln('$failures failure(s).');
    exitCode = 1;
  }
}
