import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `dartisan new` writes AGENTS.md, so an agent knows the conventions of a
/// project from its first task; the MCP server stays opt-in (`--mcp`, or
/// `mcp:install` later).
void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('dartisan_new_agents');
  });
  tearDown(() => root.deleteSync(recursive: true));

  File file(String path) => File(p.join(root.path, 'blog', path));

  Future<int?> create(List<String> args) =>
      (CommandRunner<int>('dartisan', 'test')
            ..addCommand(NewCommand(checkout: () => null)))
          .run(['new', p.join(root.path, 'blog'), '--no-pub', ...args]);

  test('AGENTS.md by default, without a server that is not there', () async {
    expect(await create([]), 0);
    final text = file('AGENTS.md').readAsStringSync();
    expect(text, startsWith('# Agent guidelines\n'));
    expect(text, contains('### Queries'));
    expect(text, contains('dartisan mcp:install'));
    expect(text, contains('https://mcp.daravel.dev/mcp'));
    expect(text, isNot(contains(mcpLauncherFile)));
    expect(file('.mcp.json').existsSync(), isFalse);
    expect(file(mcpLauncherFile).existsSync(), isFalse);
  });

  test('--mcp names the server; mcp:install later does too', () async {
    expect(await create(['--mcp']), 0);
    final withServer = file('AGENTS.md').readAsStringSync();
    expect(withServer, contains('`dart $mcpLauncherFile`'));
    expect(file('.mcp.json').existsSync(), isTrue);

    file('AGENTS.md').deleteSync();
    file('.mcp.json').deleteSync();
    expect(await create(['--force', '--template=minimal']), 0);
    installMcp(p.join(root.path, 'blog'));
    expect(file('AGENTS.md').readAsStringSync(), withServer);
  });

  test('--force keeps what an AGENTS.md says', () async {
    file('AGENTS.md')
      ..createSync(recursive: true)
      ..writeAsStringSync('# Ours\n\nTabs, not spaces.\n');
    expect(await create(['--force']), 0);
    final text = file('AGENTS.md').readAsStringSync();
    expect(text, startsWith('# Ours\n\nTabs, not spaces.\n'));
    expect(text, contains('### Queries'));
  });
}

const String mcpLauncherFile = 'tool/dartisan_mcp.dart';
