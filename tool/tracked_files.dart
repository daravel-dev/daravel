/// Files that do not belong in this repository, by their path: what holds
/// secrets or local data, and what the maintainers keep local.
///
/// `.gitignore` names most of them too, but a file added with
/// `git add -f`, or before its rule was written, passes `.gitignore`. The
/// check goes by the name alone: a public certificate in a `.pem` is
/// refused as a private key is, and a secret in a file of another name is
/// not seen. The list holds the names known to carry secrets; it is not
/// every such name.
library;

/// One kind of file that is not tracked: [what] it is, for the message,
/// and the [pattern] its path (with `/`) matches. Upper and lower case
/// count as the same unless [caseSensitive]. A path that matches [except],
/// as it is spelled, is not of this kind.
final class Untracked {
  const Untracked(
    this.what,
    this.pattern, {
    this.except,
    this.caseSensitive = false,
  });

  final String what;
  final String pattern;
  final String? except;
  final bool caseSensitive;

  /// Whether [path] (with `/`) is of this kind.
  bool matches(String path) =>
      RegExp(pattern, caseSensitive: caseSensitive).hasMatch(path) &&
      !(except != null && RegExp(except!).hasMatch(path));
}

/// The kinds, in the order they are tried.
const List<Untracked> untracked = [
  // `.env`, `.env.<name>`, `.env~`, what is in a directory `.env`,
  // `.envrc` and `<name>.env`; not the example, which holds no secret
  // and is tracked on purpose.
  Untracked(
    'an environment file',
    r'(^|/)\.env([.~][^/]*)?(/|$)|(^|/)\.envrc$|\.env$',
    except: r'(^|/)\.env\.example$',
  ),
  // By the extension, and the names of OpenSSH's keys (not their `.pub`).
  Untracked(
    'a private key or a key store',
    r'\.(pem|p12|pfx|p8|jks|keystore|key|ppk)$'
        r'|(^|/)id_(rsa|dsa|ecdsa(_sk)?|ed25519(_sk)?)(\.(?!pub$)[^/]*)?$',
  ),
  Untracked(
    'a credentials file',
    r'(^|/)(pub-credentials\.json|credentials\.json|google-services\.json'
        r'|GoogleService-Info\.plist|client_secret[^/]*\.json'
        r'|key\.properties|\.npmrc|\.netrc|\.pypirc|\.htpasswd|\.mcp\.json'
        r'|[^/]*service[-_]?account[^/]*\.json'
        r'|[^/]*firebase-adminsdk[^/]*\.json)$',
  ),
  // SQLite's files with the ones it writes beside them, and dumps.
  Untracked(
    'a database file or a dump',
    r'\.(sqlite3?|db)(-(journal|wal|shm))?$|\.(dump|rdb)$',
  ),
  // As `.gitignore` spells them: `Blueprint` is a class of the framework
  // (`blueprint.dart`), and a file named after it is not kept local.
  Untracked(
    'kept local by the maintainers (.gitignore)',
    r'(^|/)(CLAUDE(\.local)?|AGENTS|GEMINI)\.md$|(^|/)BLUEPRINT_'
        r'|(^|/)\.claude/'
        r'|^(docs/reviews|docs/external-reviews|docs/keputusan|reviews)/',
    caseSensitive: true,
  ),
];

/// What [path] is when it must not be tracked, or null. [path] is relative
/// to the root of the repository; `\` counts as `/`, and a leading `./` is
/// dropped.
String? untrackedKind(String path) {
  var normal = path.replaceAll(r'\', '/');
  while (normal.startsWith('./')) {
    normal = normal.substring(2);
  }
  for (final kind in untracked) {
    if (kind.matches(normal)) {
      return kind.what;
    }
  }
  return null;
}

/// One line for each of [paths] that must not be tracked; a path given
/// twice has one line.
List<String> untrackedProblems(Iterable<String> paths) => [
  for (final path in paths.toSet())
    if (untrackedKind(path) case final what?) '$path: $what.',
];
