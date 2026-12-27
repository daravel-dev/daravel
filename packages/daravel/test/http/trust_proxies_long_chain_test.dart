@Tags(['security'])
library;

import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/growth.dart';

/// `X-Forwarded-For` read from the right, no further than the client: the
/// hops on the left of it are the client's own words, of any number.
void main() {
  Request from(String peer, List<String> chain) {
    final request = Request.fake(ip: peer);
    for (final value in chain) {
      request.headers.add('x-forwarded-for', value);
    }
    return request;
  }

  Future<Request> through(
    TrustProxiesMiddleware middleware,
    Request request,
  ) async {
    await middleware.handle(request, (r) async => Response.text('ok'));
    return request;
  }

  test('the client and the hops are those that reading every hop from the '
      'left gives, on 20 000 random chains', () async {
    final random = Random(11);
    T one<T>(List<T> of) => of[random.nextInt(of.length)];
    const hops = [
      '10.0.0.5', '10.9.9.9:443', '[::ffff:10.0.0.6]:80', '::ffff:10.0.0.7', //
      '192.0.2.1', '192.0.2.77', '2001:db8::5', '[2001:db8::5]:1', //
      '198.51.100.7', '198.51.100.8:50001', '2001:db9::1', '[::1', '::1', //
      'unknown', '_hidden', 'fe80::1%lo', '01.2.3.4', '1.2.3.4:80:90', //
      '[]', '[]:80', '', ' ', '\u00a010.0.0.5', '10.0.0.1', '172.16.0.9',
    ];
    const peers = [
      '10.0.0.1', '::ffff:10.0.0.1', '192.0.2.1', '2001:db8::5', //
      'fe80::1%eth0', 'localhost', '',
    ];
    final networks = [
      ['10.0.0.0/8', '192.0.2.0/26', '2001:db8::/64'],
      ['*'],
      ['10.0.0.1', '::ffff:192.0.2.0/120'],
    ];
    for (var i = 0; i < 20000; i++) {
      final trusted = one(networks);
      final all = trusted.first == '*';
      final peer = one(peers);
      final chain = [
        for (var values = 1 + random.nextInt(2); values > 0; values--)
          [for (var n = random.nextInt(5); n >= 0; n--) one(hops)]
              .join(one([',', ', ', ' ,\t'])),
      ];
      final request = await through(
        TrustProxiesMiddleware(proxies: all ? [] : trusted, trustAll: all),
        from(peer, chain),
      );
      final (ip, ips) = fromTheLeft(all ? null : trusted, peer, chain);
      final reason = '$trusted, $peer: $chain';
      expect(request.ip, ip, reason: reason);
      expect(request.ips, ips, reason: reason);
    }
  });

  test('what is on the left of the client takes no time', () async {
    final middleware = TrustProxiesMiddleware(
      proxies: [for (var i = 0; i < 22; i++) '10.$i.0.0/16'],
    );
    final (:ratio, large: _, :spans) = await measureGrowth(8000, (n) {
      final request = from('10.0.0.1', [
        List.filled(n, '10.1.2.3').join(','),
        '198.51.100.7',
      ]);
      return () => through(middleware, request);
    }, limit: 4);
    expect(ratio, lessThan(4), reason: spans);
  });

  test('the hops are those of the headers as they came', () async {
    final request = await through(
      TrustProxiesMiddleware(trustAll: true),
      from('10.0.0.1', ['198.51.100.7']),
    );
    request.applyForwarded(ips: ['192.0.2.1']);
    expect(request.ips, ['192.0.2.1']);
    expect(() => request.ips.add('192.0.2.2'), throwsUnsupportedError);
  });
}

/// The client and the hops of [values], read as before: every hop from the
/// left, the peer at the end (Symfony's normalizeAndFilterClientIps).
(String, List<String>) fromTheLeft(
  List<String>? networks,
  String peer,
  List<String> values,
) {
  bool trusts(String range, String ip) => Cidr.parse(range).contains(ip);
  // A peer that is not trusted: nothing of the header counts.
  if (networks != null && !networks.any((range) => trusts(range, peer))) {
    return (peer, [peer]);
  }
  final forwarded = [
    for (final value in values)
      for (final hop in value.split(','))
        // PHP's trim: a no-break space stays.
        if (hop.replaceAll(RegExp(r'^[ \t]+|[ \t]+$'), '') case final hop
            when hop.isNotEmpty)
          hop,
  ];
  if (forwarded.isEmpty) {
    return (peer, [peer]);
  }
  final chain = <String>[];
  final untrusted = <String>[];
  String? firstTrusted;
  var hidden = false;
  for (final hop in [...forwarded, peer]) {
    final ip = withoutPort(hop);
    if (ip.contains('%') || InternetAddress.tryParse(ip) == null) {
      if (ip.isNotEmpty) {
        hidden = true;
        firstTrusted = null;
      }
      continue;
    }
    chain.add(ip);
    final trusted = networks != null
        ? networks.any((range) => trusts(range, ip))
        : InternetAddress.tryParse(peer) == null
        ? ip == peer
        : trusts(peer, ip);
    if (trusted) {
      firstTrusted ??= ip;
    } else {
      untrusted.add(ip);
      hidden = false;
    }
  }
  final client = untrusted.isNotEmpty && !hidden
      ? untrusted.last
      : firstTrusted;
  return (client ?? peer, chain.isEmpty ? [peer] : chain);
}

String withoutPort(String hop) {
  if (hop.startsWith('[')) {
    final close = hop.indexOf(']', 1);
    return close == -1
        ? (hop.length > 1 ? hop.substring(1, hop.length - 1) : '')
        : hop.substring(1, close);
  }
  final colon = hop.indexOf(':');
  return hop.indexOf('.') > 0 &&
          colon != -1 &&
          hop.indexOf(':', colon + 1) == -1
      ? hop.substring(0, colon)
      : hop;
}
