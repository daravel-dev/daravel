/// Why work was cancelled whose time ran out: a request past its timeout
/// (`HTTP_CANCEL_ON_TIMEOUT=enforce`), a job past its own. The reason of a
/// `CancellationToken`, which goes on to every token that follows it; any
/// other reason means that somebody cancelled the work before its time.
final class PastDeadline {
  /// Reads as [_text].
  const PastDeadline(this._text);

  final String _text;

  @override
  String toString() => _text;
}
