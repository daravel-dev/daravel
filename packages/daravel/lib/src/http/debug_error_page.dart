import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

import '../foundation/html_escape.dart';
import 'error_report.dart';
import 'headers.dart';
import 'response.dart';

/// The most bytes of the error page: a larger report is shown compacted,
/// then reduced to the exception alone.
const int debugErrorPageLimit = 256 * 1024;

/// The `APP_DEBUG` error page of [report], as a [status] `text/html` response
/// that is never cached and loads nothing from elsewhere.
Response debugErrorPageResponse(
  ErrorReport report, {
  int status = 500,
  Map<String, String> headers = const <String, String>{},
}) {
  var bytes = utf8.encode(renderDebugErrorPage(report));
  if (bytes.length > debugErrorPageLimit) {
    bytes = utf8.encode(renderDebugErrorPage(report.compact()));
  }
  if (bytes.length > debugErrorPageLimit) {
    bytes = utf8.encode(_minimal(report));
  }
  return Response(
    status: status,
    headers: Headers(<String, Object>{
      ...headers,
      'content-type': 'text/html; charset=utf-8',
      'cache-control': 'no-store',
      'content-security-policy': _policy,
    }),
    body: BytesBody(bytes),
  );
}

/// What the page may load and run: its inline styles, and only its own
/// script, named by its hash, so that nothing injected into the page runs;
/// no `<base>`, no form posts, no framing.
final String _policy =
    "default-src 'none'; style-src 'unsafe-inline'; "
    "script-src 'sha256-${base64.encode(sha256.convert(utf8.encode(_script)).bytes)}'; "
    "base-uri 'none'; form-action 'none'; frame-ancestors 'none'";

/// The report as Markdown: what "Copy as Markdown" puts on the clipboard,
/// for an issue or an assistant.
String debugErrorMarkdown(ErrorReport report) {
  final out = StringBuffer()
    ..writeln('# ${report.exception}: ${report.message}')
    ..writeln();
  final request = report.request;
  out.writeln('`${request['method']} ${request['path']}`');
  if (request['route'] case final Map<String, Object?> route) {
    out.writeln(
      'Route: `${route['path']}`'
      '${route['name'] == null ? '' : ' (`${route['name']}`)'}'
      '${route['action'] == null ? '' : ', action `${route['action']}`'}',
    );
  }
  final app = report.app;
  out
    ..writeln(
      'Daravel ${app['daravel']}, Dart ${app['dart']}, ${app['os']}'
      '${app['env'] == null ? '' : ', APP_ENV=${app['env']}'}',
    )
    ..writeln();
  if (report.top case final top?) {
    out
      ..writeln('## Location')
      ..writeln()
      ..writeln('`${top.location}` in `${top.member}`')
      ..writeln();
    if (top.excerpt.isNotEmpty) {
      final code = [
        for (final (number, line) in top.excerpt)
          '${number == top.line ? '>' : ' '}${'$number'.padLeft(5)} | $line',
      ].join('\n');
      final fence = _fence(code);
      out
        ..writeln('${fence}dart')
        ..writeln(code)
        ..writeln(fence)
        ..writeln();
    }
  }
  if (report.solutions.isNotEmpty) {
    out
      ..writeln('## Solutions')
      ..writeln();
    for (final solution in report.solutions) {
      out.writeln(
        '- **${solution.title}**: ${solution.description}'
        '${solution.command == null ? '' : ' Run `${solution.command}`.'}'
        '${solution.docs == null ? '' : ' See ${solution.docs}.'}',
      );
    }
    out.writeln();
  }
  if (report.frames.isNotEmpty) {
    out
      ..writeln('## Stack trace')
      ..writeln();
    for (final (i, frame) in report.frames.indexed) {
      out.writeln(
        '${i + 1}. `${frame.member}` at `${frame.location}'
        '${frame.column == null ? '' : ':${frame.column}'}`'
        '${frame.application ? '' : ' (framework)'}',
      );
    }
    if (report.droppedFrames > 0) {
      out.writeln('- ... ${report.droppedFrames} more frames');
    }
    out.writeln();
  }
  out
    ..writeln('## Request')
    ..writeln()
    ..writeln('`${request['method']} ${request['url']}`')
    ..writeln();
  if (request['headers'] case final Map<String, Object?> headers) {
    for (final MapEntry(:key, :value) in headers.entries) {
      out.writeln('- $key: $value');
    }
    out.writeln();
  }
  if (report.queries.isNotEmpty) {
    out
      ..writeln('## Queries')
      ..writeln();
    for (final (i, query) in report.queries.indexed) {
      final bindings = query['bindings']! as List;
      out.writeln(
        '${i + 1}. `${query['sql']}`'
        '${bindings.isEmpty ? '' : ' with ${jsonEncode(bindings)}'}'
        ' (${query['time_ms']} ms, ${query['connection']})',
      );
    }
    if (report.droppedQueries > 0) {
      out.writeln('- ... ${report.droppedQueries} more queries');
    }
  }
  return out.toString().trimRight();
}

/// A fence longer than any run of backticks in [code].
String _fence(String code) {
  var longest = 0;
  for (final match in RegExp('`+').allMatches(code)) {
    if (match[0]!.length > longest) {
      longest = match[0]!.length;
    }
  }
  return '`' * (longest < 3 ? 3 : longest + 1);
}

/// The page itself.
String renderDebugErrorPage(ErrorReport report) {
  String e(Object? value) => escapeHtml('${value ?? ''}');
  final request = report.request;
  final route = request['route'] as Map<String, Object?>?;
  final app = report.app;
  final top = report.top;
  final out = StringBuffer()
    ..write('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">')
    ..write(
      '<meta name="viewport" content="width=device-width, initial-scale=1">',
    )
    ..write('<meta name="robots" content="noindex">')
    ..write('<title>${e(report.exception)}: ${e(_firstLine(report.message))}')
    ..write('</title><style>$_css</style></head><body>')
    ..write('<header><p class="kind">${e(report.exception)}</p>')
    ..write('<h1>${e(report.message)}</h1>')
    ..write('<p class="where"><span class="method">${e(request['method'])}')
    ..write('</span> ${e(request['url'])}');
  if (route != null) {
    out.write(
      ' <span class="chip">route ${e(route['name'] ?? route['path'])}</span>',
    );
  }
  if (top != null) {
    out.write(' <span class="chip">${e(top.location)}</span>');
  }
  out
    ..write('</p><p class="app">${e(app['name'])} · ${e(app['env'])} · ')
    ..write('Daravel ${e(app['daravel'])} · Dart ${e(app['dart'])} · ')
    ..write('${e(app['os'])}</p>')
    ..write('<button type="button" id="copy">Copy as Markdown</button>')
    ..write('</header><main>');

  if (report.solutions.isNotEmpty) {
    out.write('<section class="solutions"><h2>Solutions</h2>');
    for (final solution in report.solutions) {
      out
        ..write('<div class="solution"><h3>${e(solution.title)}</h3>')
        ..write('<p>${e(solution.description)}</p>');
      if (solution.command case final command?) {
        out.write('<pre class="command"><code>${e(command)}</code></pre>');
      }
      if (solution.docs case final docs?) {
        // A link only to a web page: any other scheme is shown as text.
        out.write(
          docs.isScheme('http') || docs.isScheme('https')
              ? '<p><a href="${e(docs)}" rel="noreferrer">${e(docs)}</a></p>'
              : '<p>${e(docs)}</p>',
        );
      }
      out.write('</div>');
    }
    out.write('</section>');
  }

  // None for a request no route answers.
  if (report.frames.isNotEmpty) {
    out.write('<section><h2>Stack trace</h2><ol class="frames">');
    for (final frame in report.frames) {
      final open = identical(frame, top) ? ' open' : '';
      out
        ..write('<li class="${frame.application ? 'app' : 'vendor'}">')
        ..write('<details$open><summary><code>${e(frame.member)}</code> ')
        ..write('<span class="file">${e(frame.location)}')
        ..write('${frame.column == null ? '' : ':${frame.column}'}</span>')
        ..write('</summary>');
      if (frame.excerpt.isNotEmpty) {
        out.write('<pre class="code">');
        for (final (number, line) in frame.excerpt) {
          final here = number == frame.line ? ' class="here"' : '';
          out.write(
            '<span$here><b>${'$number'.padLeft(5)}</b> ${e(line)}\n</span>',
          );
        }
        out.write('</pre>');
      } else {
        out.write('<p class="none">No source to show.</p>');
      }
      out.write('</details></li>');
    }
    out.write('</ol>');
    if (report.droppedFrames > 0) {
      out.write('<p class="none">${report.droppedFrames} more frames.</p>');
    }
    out.write('</section>');
  }

  out.write('<section><h2>Request</h2><table>');
  void row(String name, Object? value) =>
      out.write('<tr><th>${e(name)}</th><td>${e(value)}</td></tr>');
  row('Method', request['method']);
  row('URL', request['url']);
  row('Request id', request['id']);
  if (route != null) {
    row('Route', route['path']);
    if (route['name'] != null) {
      row('Route name', route['name']);
    }
    if (route['action'] != null) {
      row('Action', route['action']);
    }
    final parameters = route['parameters'] as Map? ?? const {};
    if (parameters.isNotEmpty) {
      row('Parameters', jsonEncode(parameters));
    }
  }
  out.write('</table><h3>Headers</h3><table>');
  if (request['headers'] case final Map<String, Object?> headers) {
    for (final MapEntry(:key, :value) in headers.entries) {
      row(key, value);
    }
  }
  out.write('</table></section>');

  out.write('<section><h2>Queries</h2>');
  if (report.queries.isEmpty) {
    out.write('<p class="none">No query ran.</p>');
  } else {
    out.write('<table class="queries"><tr><th>SQL</th><th>Bindings</th>');
    out.write('<th>Time</th><th>Connection</th></tr>');
    for (final query in report.queries) {
      out.write(
        '<tr><td><code>${e(query['sql'])}</code></td>'
        '<td><code>${e(jsonEncode(query['bindings']))}</code></td>'
        '<td>${e(query['time_ms'])} ms</td>'
        '<td>${e(query['connection'])}</td></tr>',
      );
    }
    out.write('</table>');
    if (report.droppedQueries > 0) {
      out.write('<p class="none">${report.droppedQueries} more queries.</p>');
    }
  }
  out.write('</section>');

  out
    ..write('<section><h2>Application</h2><table>')
    ..write('<tr><th>Name</th><td>${e(app['name'])}</td></tr>')
    ..write('<tr><th>Environment</th><td>${e(app['env'])}</td></tr>')
    ..write('<tr><th>Daravel</th><td>${e(app['daravel'])}</td></tr>')
    ..write('<tr><th>Dart</th><td>${e(app['dart'])}</td></tr>')
    ..write('<tr><th>System</th><td>${e(app['os'])}</td></tr>')
    ..write('</table></section>')
    ..write('<section><details><summary>Markdown</summary>')
    ..write('<textarea id="markdown" readonly rows="16">')
    ..write(e(debugErrorMarkdown(report)))
    ..write('</textarea></details></section>')
    ..write('</main><script>$_script</script></body></html>');
  return out.toString();
}

/// The exception's type and the first line of its message, cut at 4000
/// characters: the page when the full one is too large.
String _minimal(ErrorReport report) {
  final message = report.message.length > 4000
      ? '${report.message.substring(0, 4000)}…'
      : report.message;
  return '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">'
      '<title>${escapeHtml(report.exception)}</title></head><body>'
      '<h1>${escapeHtml(report.exception)}</h1>'
      '<pre>${escapeHtml(message)}</pre>'
      '<p>${escapeHtml(report.top?.location ?? '')}</p></body></html>';
}

String _firstLine(String message) {
  final line = message.split('\n').first;
  return line.length > 200 ? '${line.substring(0, 200)}…' : line;
}

const String _script = '''
document.getElementById('copy').addEventListener('click', function () {
  var text = document.getElementById('markdown');
  var button = this;
  function done() { button.textContent = 'Copied'; }
  function fallback() {
    text.parentElement.open = true;
    text.select();
    document.execCommand('copy');
    done();
  }
  if (navigator.clipboard && window.isSecureContext) {
    navigator.clipboard.writeText(text.value).then(done).catch(fallback);
  } else {
    fallback();
  }
});
''';

const String _css = '''
:root{color-scheme:light dark;--bg:#f6f7f9;--card:#fff;--text:#1d2330;--muted:#667085;--line:#e4e7ec;--accent:#e5484d;--here:#fff1f0;--code:#f2f4f7}
@media (prefers-color-scheme:dark){:root{--bg:#0f1218;--card:#171b24;--text:#e6e9ef;--muted:#98a2b3;--line:#2a3040;--here:#3a1d20;--code:#11151c}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--text);font:15px/1.5 system-ui,-apple-system,"Segoe UI",sans-serif}
header{background:var(--card);border-bottom:3px solid var(--accent);padding:24px 32px;position:relative}
.kind{margin:0;color:var(--accent);font-weight:600;letter-spacing:.02em}
h1{margin:6px 0 12px;font-size:22px;white-space:pre-wrap;word-break:break-word}
.where,.app{margin:4px 0;color:var(--muted)}.method{font-weight:700;color:var(--text)}
.chip{display:inline-block;border:1px solid var(--line);border-radius:12px;padding:0 8px;margin-left:6px;font-size:13px}
#copy{position:absolute;top:24px;right:32px;border:1px solid var(--line);background:var(--bg);color:var(--text);border-radius:6px;padding:6px 12px;cursor:pointer}
main{max-width:1200px;margin:0 auto;padding:16px 32px 48px}
section{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:16px 20px;margin-top:16px}
h2{margin:0 0 12px;font-size:16px}h3{font-size:14px;margin:12px 0 6px}
.solution{border-left:3px solid #30a46c;padding:4px 12px;margin:8px 0}.solution h3{margin:0}
.frames{margin:0;padding-left:28px}.frames li{margin:2px 0}.frames li.vendor{color:var(--muted)}
summary{cursor:pointer}.file{color:var(--muted);font-size:13px;margin-left:6px}
pre{background:var(--code);border-radius:6px;padding:8px 0;overflow-x:auto;margin:8px 0;font:13px/1.45 ui-monospace,SFMono-Regular,Menlo,monospace}
pre.command{padding:8px 12px}.code span{display:block;padding:0 12px;white-space:pre}.code b{color:var(--muted);font-weight:400;margin-right:8px}
.code .here{background:var(--here)}.none{color:var(--muted);margin:6px 0}
table{border-collapse:collapse;width:100%;font-size:13px}th,td{text-align:left;vertical-align:top;padding:4px 8px;border-top:1px solid var(--line);word-break:break-word}
th{width:180px;color:var(--muted);font-weight:500}.queries th{width:auto}
textarea{width:100%;margin-top:8px;font:12px/1.4 ui-monospace,monospace;background:var(--code);color:var(--text);border:1px solid var(--line);border-radius:6px;padding:8px}
''';
