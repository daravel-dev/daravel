/// Files that do not belong in this repository, by their path: what holds
/// secrets or local data, and what the maintainers keep local
/// (`.gitignore` names the same files, but a file added with `git add -f`,
/// or before its rule was written, passes `.gitignore`).
library;

/// One kind of file that is not tracked: [what] it is, for the message,
/// and the [pattern] its path (with `/`) matches.
final class Untracked {
  const Untracked(this.what, this.pattern);

  final String what;
  final String pattern;
}

/// The kinds, in the order they are tried.
const List<Untracked> untracked = [
  Untracked('an environment file', r'(^|/)\.env(\.[^/]*)?$'),
  Untracked(
    'a private key or a key store',
    r'(\.(pem|p12|pfx|jks|keystore|key|ppk)|(^|/)id_(rsa|dsa|ecdsa|ed25519))$',
  ),
  Untracked(
    'a credentials file',
    r'(^|/)(pub-credentials\.json|credentials\.json|google-services\.json'
        r'|GoogleService-Info\.plist|\.npmrc|\.netrc|\.pypirc|\.htpasswd'
        r'|[^/]*service[-_]account[^/]*\.json)$',
  ),
  Untracked(
    'a database file or a dump',
    r'\.(sqlite3?(-(journal|wal|shm))?|db|dump)$',
  ),
  Untracked(
    'kept local by the maintainers (.gitignore)',
    r'(^|/)((CLAUDE|AGENTS|GEMINI)\.md|\.mcp\.json|BLUEPRINT_[^/]*)$'
        r'|(^|/)\.claude/|^(docs/reviews|docs/external-reviews|reviews)/',
  ),
];

/// Paths that match a kind and are tracked on purpose: the example of an
/// environment file, which holds no secret.
final RegExp _allowed = RegExp(r'(^|/)\.env\.example$');

/// What [path] is when it must not be tracked, or null. [path] is relative
/// to the root of the repository; `\` counts as `/`.
String? untrackedKind(String path) {
  final normal = path.replaceAll(r'\', '/');
  if (_allowed.hasMatch(normal)) {
    return null;
  }
  for (final kind in untracked) {
    if (RegExp(kind.pattern, caseSensitive: false).hasMatch(normal)) {
      return kind.what;
    }
  }
  return null;
}

/// One line for each of [paths] that must not be tracked.
List<String> untrackedProblems(Iterable<String> paths) => [
  for (final path in paths)
    if (untrackedKind(path) case final what?) '$path: $what.',
];
