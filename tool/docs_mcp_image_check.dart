import 'dart:convert';
import 'dart:io';

import 'docs/i18n.dart' show stripTranslationMarkers;

/// Checks a running docs MCP server (`apps/docs_mcp`) against the sources
/// its image was built from, before the image is published:
/// `dart tool/docs_mcp_image_check.dart <base-url> <revision>`, at the
/// repository root, with the release guides in `apps/docs_mcp/versions`
/// (`tool/ci/docs_mcp_versions.sh`). Every page is read, so start the server
/// with a high `DOCS_MCP_RATE_LIMIT`.
Future<void> main(List<String> arguments) async {
  final [base, revision] = arguments;
  final result = await checkImage(
    Uri.parse(base),
    revision: revision,
    guide: Directory('docs/guide'),
    versions: Directory('apps/docs_mcp/versions'),
  );
  for (final problem in result.problems) {
    stderr.writeln(problem);
  }
  stdout.writeln(
    '${result.pages} pages read, ${result.problems.length} problem(s).',
  );
  if (result.problems.isNotEmpty) {
    exitCode = 1;
  }
}

/// What is wrong with the server at [base], and how many pages it was asked
/// for: it is ready, names [revision], offers `main` and every directory of
/// [versions] and nothing else, serves each page of each as it is in the
/// source, and finds something.
Future<({int pages, List<String> problems})> checkImage(
  Uri base, {
  required String revision,
  required Directory guide,
  required Directory versions,
}) async {
  final client = HttpClient();
  final problems = <String>[];
  var pages = 0;

  Future<Map<String, Object?>> answerOf(HttpClientRequest request) async {
    final response = await request.close();
    final body = await utf8.decodeStream(response);
    if (response.statusCode != 200) {
      throw HttpException('${response.statusCode}: $body', uri: request.uri);
    }
    return jsonDecode(body) as Map<String, Object?>;
  }

  Future<Map<String, Object?>> rpc(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    final request = await client.postUrl(base.resolve('/mcp'));
    request.headers
      ..contentType = ContentType.json
      ..set('accept', 'application/json, text/event-stream')
      ..set('mcp-protocol-version', '2025-06-18');
    request.add(
      utf8.encode(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': 1,
          'method': method,
          'params': params,
        }),
      ),
    );
    final answer = await answerOf(request);
    if (answer['result'] case final Map<String, Object?> result) {
      return result;
    }
    throw FormatException('$method: ${jsonEncode(answer)}');
  }

  Future<Map<String, Object?>> tool(
    String name,
    Map<String, Object?> arguments,
  ) async {
    final result = await rpc('tools/call', {
      'name': name,
      'arguments': arguments,
    });
    if (result['structuredContent'] case final Map<String, Object?> content) {
      return content;
    }
    throw FormatException('$name $arguments: ${jsonEncode(result)}');
  }

  Future<void> compare(String version, String locale, Directory source) async {
    final files = {
      if (source.existsSync())
        for (final file in source.listSync().whereType<File>())
          if (file.path.endsWith('.md'))
            file.uri.pathSegments.last.replaceFirst(RegExp(r'\.md$'), ''): file,
    };
    final list = await tool('docs_pages', {
      'version': version,
      'locale': locale,
    });
    final served = {
      for (final page in list['pages']! as List<Object?>)
        (page! as Map<String, Object?>)['page']! as String,
    };
    for (final name in files.keys.toSet().difference(served)) {
      problems.add('$version $locale/$name is missing.');
    }
    for (final name in served.difference(files.keys.toSet())) {
      problems.add('$version $locale/$name is not in the source.');
    }
    for (final name in served.intersection(files.keys.toSet())) {
      final page = await tool('docs_read', {
        'page': name,
        'version': version,
        'locale': locale,
      });
      pages++;
      var expected = files[name]!.readAsStringSync();
      if (version == 'main' && locale == 'id') {
        // The compiled guide leaves the translation stamps out.
        expected = stripTranslationMarkers(expected);
      }
      if (page['markdown'] != expected) {
        problems.add('$version $locale/$name differs from the source.');
      }
    }
  }

  try {
    final ready = await (await client.getUrl(base.resolve('/up/ready')))
        .close();
    await ready.drain<void>();
    if (ready.statusCode != 200) {
      problems.add('/up/ready answers ${ready.statusCode}.');
    }

    final about = await client.getUrl(base.resolve('/'));
    about.headers.set('accept', 'application/json');
    final built = (await answerOf(about))['revision'];
    if (built != revision) {
      problems.add('Built from $built, not from $revision.');
    }

    final sources = {
      'main': guide,
      if (versions.existsSync())
        for (final directory in versions.listSync().whereType<Directory>())
          directory.uri.pathSegments.lastWhere((part) => part.isNotEmpty):
              directory,
    };
    final tools = (await rpc('tools/list'))['tools']! as List<Object?>;
    final offered = _versionsOf(tools);
    if (!offered.containsAll(sources.keys) ||
        offered.length != sources.length) {
      problems.add(
        'Offers the versions ${offered.join(', ')}, '
        'not ${sources.keys.join(', ')}.',
      );
    }
    for (final MapEntry(key: version, value: source) in sources.entries) {
      if (!offered.contains(version)) {
        continue;
      }
      await compare(version, 'en', source);
      await compare(version, 'id', Directory('${source.path}/id'));
    }

    final search = await tool('docs_search', {'query': 'routing'});
    if ((search['results']! as List<Object?>).isEmpty) {
      problems.add('A search for "routing" finds nothing.');
    }
    if (pages == 0) {
      problems.add('No page was read.');
    }
  } finally {
    client.close(force: true);
  }
  return (pages: pages, problems: problems);
}

/// The versions the schema of `docs_pages` allows.
Set<String> _versionsOf(List<Object?> tools) {
  for (final tool in tools) {
    if (tool case {
      'name': 'docs_pages',
      'inputSchema': {
        'properties': {'version': {'enum': final List<Object?> versions}},
      },
    }) {
      return {...versions.cast<String>()};
    }
  }
  throw const FormatException('docs_pages lists no versions.');
}
