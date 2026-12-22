import 'dart:math';

/// The `Retry-After` of a request the server refused because it is busy: 1
/// to 3 seconds. A constant would bring every client refused in one second
/// back in the same later second, as the next spike.
///
/// `Retry-After` counts whole seconds, so three values are all the spread
/// there is without asking a client to wait long. They are constants: a
/// refusal allocates nothing for them.
abstract final class RetryAfterSpread {
  static const List<String> _seconds = <String>['1', '2', '3'];

  static const List<Map<String, String>> _headers = <Map<String, String>>[
    <String, String>{'Retry-After': '1'},
    <String, String>{'Retry-After': '2'},
    <String, String>{'Retry-After': '3'},
  ];

  /// Begins anywhere: the isolates of a server are refused work in the same
  /// moment, and would all give the same value in step.
  static int _turn = Random().nextInt(3);

  /// The next value: in turn, so that any three refusals of an isolate in a
  /// row are spread evenly.
  static String next() {
    final turn = _turn;
    _turn = turn == 2 ? 0 : turn + 1;
    return _seconds[turn];
  }

  /// The header for [exception], the same each time it is asked. By its
  /// identity, which leaves an exception with a const constructor const.
  static Map<String, String> headersFor(Object exception) =>
      _headers[identityHashCode(exception) % 3];
}
