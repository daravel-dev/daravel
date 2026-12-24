import 'dart:math';

import 'package:daravel/src/http/request_uri.dart';
import 'package:test/test.dart';

String _outcome(Uri Function() build) {
  try {
    final uri = build();
    return '$uri | ${uri.scheme} | ${uri.host} | ${uri.port} ${uri.hasPort} | '
        '${uri.path} | ${uri.hasQuery} ${uri.query} | ${uri.hasFragment} | '
        '${uri.userInfo} | ${uri.pathSegments}';
  } on FormatException {
    return 'malformed';
  }
}

void main() {
  void same(Uri target, List<String>? hosts, {bool secure = false}) => expect(
    _outcome(
      () => requestUri(
        target,
        hosts,
        secure: secure,
        listenerAuthority: '127.0.0.1:8080',
      ),
    ),
    _outcome(
      () => requestUriInFull(
        target,
        hosts,
        secure: secure,
        listenerAuthority: '127.0.0.1:8080',
      ),
    ),
    reason: '$target of $hosts, secure: $secure',
  );

  // How many targets went out in two parts.
  var plain = 0;
  setUp(() => plain = 0);
  void inParts(Uri target, List<String>? hosts, {bool secure = false}) {
    final Uri? origin;
    try {
      origin = plainOrigin(
        target,
        hosts,
        secure: secure,
        listenerAuthority: '127.0.0.1:8080',
      );
    } on FormatException {
      return; // As [same] checks.
    }
    if (origin == null) return;
    plain++;
    final whole = requestUriInFull(
      target,
      hosts,
      secure: secure,
      listenerAuthority: '127.0.0.1:8080',
    );
    expect(
      (origin.scheme, origin.host, origin.hasPort, origin.port),
      (whole.scheme, whole.host, whole.hasPort, whole.port),
      reason: '$target of $hosts',
    );
    expect(
      (target.path, target.hasQuery, target.query, target.hasFragment),
      (whole.path, whole.hasQuery, whole.query, whole.hasFragment),
      reason: '$target of $hosts',
    );
    expect(target.pathSegments, whole.pathSegments);
  }

  const hosts = [
    null, <String>[], ['example.com'], ['EXAMPLE.com:80'], //
    ['example.com:443'], ['example.com:8080'], ['[::1]:9'], ['[::1]'],
    ['[::FFFF:1.2.3.4]:81'], ['[FE80::1]'],
    ['127.0.0.1'], ['a/b'], ['u@h'], [''], ['x_y.test'], ['a.test', 'b.test'],
  ];

  test('every single character, in the path and in the query', () {
    for (var unit = 0; unit < 256; unit++) {
      final char = String.fromCharCode(unit);
      for (final text in [
        '/a${char}b', '/$char', '/a$char', '/a?x${char}y', '/a?$char', //
        '/a/$char/b?c', '/$char$char/b',
      ]) {
        final Uri target;
        try {
          target = Uri.parse(text);
        } on FormatException {
          continue;
        }
        same(target, const ['example.com:81']);
        inParts(target, const ['example.com:81']);
      }
    }
    expect(plain, greaterThan(300));
  });

  test('random targets and hosts', () {
    final random = Random(9112);
    const parts = [
      '/', '/', '/', '.', '..', '?', '&', '=', '%20', '%2F', '%2e', '%zz', //
      'a', 'Bc', '1', ':', '@', '+', '-', '~', ';', ',', '!', r'$', "'", '(',
      '*', '[', ']', '#', 'é', '"', '|', '{', 'users', 'http://', 'x.test',
    ];
    for (var i = 0; i < 60000; i++) {
      final text = [
        '/',
        for (var n = random.nextInt(8); n > 0; n--)
          parts[random.nextInt(parts.length)],
      ].join().substring(random.nextInt(12) == 0 ? 1 : 0);
      final Uri target;
      try {
        target = Uri.parse(text);
      } on FormatException {
        continue;
      }
      final host = hosts[random.nextInt(hosts.length)];
      final secure = random.nextInt(4) == 0;
      same(target, host, secure: secure);
      inParts(target, host, secure: secure);
    }
    expect(plain, greaterThan(5000));
  });
}
