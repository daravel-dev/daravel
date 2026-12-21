@Tags(['security'])
library;

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The hops of `X-Forwarded-For` as Symfony's `Request::getClientIps()`
/// reads them (7.4, `normalizeAndFilterClientIps`): `:port` stripped from
/// an IPv4 hop, `[...]` and its `:port` from an IPv6 one, a hop that is not
/// an address dropped, and the client the rightmost hop left that is not a
/// trusted proxy. A hop like `unknown` hides the client: the hops on its
/// left are not believed.
void main() {
  Future<Request> through(
    TrustProxiesMiddleware middleware, {
    required String peer,
    required String chain,
  }) async {
    final request = Request.fake(headers: {'x-forwarded-for': chain}, ip: peer);
    await middleware.handle(request, (r) async => Response.text('ok'));
    return request;
  }

  final all = TrustProxiesMiddleware(trustAll: true);
  final tenNet = TrustProxiesMiddleware(proxies: ['10.0.0.0/8']);

  group('a hop with a port', () {
    test('IPv4 `address:port` is the address: a gateway that appends the '
        'client port gives one address for every connection', () async {
      for (final port in ['50001', '50002', '1']) {
        final request = await through(
          all,
          peer: '10.0.0.1',
          chain: '203.0.113.7:$port',
        );
        expect(request.ip, '203.0.113.7');
        expect(request.ips, ['203.0.113.7', '10.0.0.1']);
      }
    });

    test('IPv6 `[address]:port` and `[address]` are the address', () async {
      for (final hop in ['[2001:db8::7]:443', '[2001:db8::7]']) {
        final request = await through(all, peer: '10.0.0.1', chain: hop);
        expect(request.ip, '2001:db8::7', reason: hop);
      }
    });

    test('a trusted proxy written with a port is still trusted', () async {
      final request = await through(
        tenNet,
        peer: '10.0.0.1',
        chain: '198.51.100.7:1234, 10.0.0.5:443, [::ffff:10.0.0.6]:80',
      );
      expect(request.ip, '198.51.100.7');
      expect(request.ips, [
        '198.51.100.7',
        '10.0.0.5',
        '::ffff:10.0.0.6',
        '10.0.0.1',
      ]);
    });

    test('an IPv6 address with an IPv4 tail keeps its colons', () async {
      final request = await through(
        all,
        peer: '10.0.0.1',
        chain: '::ffff:198.51.100.7',
      );
      expect(request.ip, '::ffff:198.51.100.7');
    });

    test('as Symfony writes it: brackets come off up to the first `]`, or '
        'with the last character when there is none', () async {
      for (final (hop, client) in [
        ('[::1', '::'),
        ('[2001:db8::7]x', '2001:db8::7'),
        // Nothing left between the brackets: dropped, and it hides nothing.
        ('[]:80', '10.0.0.1'),
      ]) {
        final request = await through(
          all,
          peer: '10.0.0.1',
          chain: '198.51.100.1, $hop',
        );
        expect(
          request.ip,
          client == '10.0.0.1' ? '198.51.100.1' : client,
          reason: hop,
        );
      }
    });
  });

  group('a hop that is not an address', () {
    test('alone: the client is the peer', () async {
      for (final hop in [
        'unknown',
        '_hidden',
        'unix:',
        '1.2.3.4:80:90',
        '.1.2.3.4:80',
        'fe80::1%eth0',
        // Zones of interfaces every host has: dart:io parses those.
        'fe80::1%lo',
        'fe80::1%lo0',
        'fe80::1%1',
        '01.2.3.4',
        '1.2.3.4 :80',
      ]) {
        final request = await through(all, peer: '10.0.0.1', chain: hop);
        expect(request.ip, '10.0.0.1', reason: hop);
        expect(request.ips, ['10.0.0.1'], reason: hop);
      }
    });

    test('hides the hops on its left: the trusted hop after it is the '
        'client', () async {
      var request = await through(
        all,
        peer: '10.0.0.1',
        chain: '198.51.100.7, unknown',
      );
      expect(request.ip, '10.0.0.1');
      request = await through(
        tenNet,
        peer: '10.0.0.1',
        chain: '198.51.100.7, unknown, 10.0.0.9, 10.0.0.5',
      );
      expect(request.ip, '10.0.0.9');
      // A trusted hop on its left is not the client either.
      request = await through(
        tenNet,
        peer: '10.0.0.1',
        chain: '10.0.0.8, unknown, 10.0.0.9',
      );
      expect(request.ip, '10.0.0.9');
    });

    test('an address on its right is the client', () async {
      final request = await through(
        all,
        peer: '10.0.0.1',
        chain: 'unknown, 198.51.100.7',
      );
      expect(request.ip, '198.51.100.7');
      expect(request.ips, ['198.51.100.7', '10.0.0.1']);
    });

    test(
      'only what PHP trim() takes off is taken off a hop (a header holds no '
      r'CR, LF or NUL): space, \t, \v; other white space makes it no address',
      () async {
        for (final hop in [
          ' 198.51.100.7\t',
          '\v198.51.100.7 ',
          '\t\v198.51.100.7',
        ]) {
          final request = await through(all, peer: '10.0.0.1', chain: hop);
          expect(request.ip, '198.51.100.7', reason: hop);
        }
        for (final hop in [
          '198.51.100.7\u00a0',
          '\u2003198.51.100.7',
          '198.51.100.7\f',
          '\u00a0',
        ]) {
          final request = await through(
            all,
            peer: '10.0.0.1',
            chain: '203.0.113.9, $hop',
          );
          // Not an address and not empty: it hides 203.0.113.9, and is
          // not listed itself.
          expect(request.ip, '10.0.0.1', reason: hop);
          expect(request.ips, ['203.0.113.9', '10.0.0.1'], reason: hop);
        }
      },
    );

    test('an empty hop is dropped and hides nothing', () async {
      final request = await through(
        all,
        peer: '10.0.0.1',
        chain: '198.51.100.7, , ',
      );
      expect(request.ip, '198.51.100.7');
    });
  });

  group('every hop trusted', () {
    test('the leftmost, written with its port or not', () async {
      final request = await through(
        tenNet,
        peer: '10.0.0.1',
        chain: '10.0.0.7:80, 10.0.0.5',
      );
      expect(request.ip, '10.0.0.7');
    });
  });

  group('with *', () {
    test('spoofed, the peer, the real client: the real client', () async {
      final request = await through(
        all,
        peer: '10.0.0.1',
        chain: '6.6.6.6, 10.0.0.1, 198.51.100.7',
      );
      expect(request.ip, '198.51.100.7');
    });

    test(
      'an IPv4 peer, and a hop that is the peer written IPv4-mapped',
      () async {
        final request = await through(
          all,
          peer: '10.0.0.1',
          chain: '198.51.100.7, ::ffff:10.0.0.1',
        );
        expect(request.ip, '198.51.100.7');
      },
    );

    test(
      'a peer that is not an address keeps the request\'s own address',
      () async {
        final request = await through(
          all,
          peer: 'not-an-address',
          chain: '198.51.100.7',
        );
        // Symfony leaves no client IP (null): the peer hides the chain.
        expect(request.ip, 'not-an-address');
      },
    );
  });

  group('the edges of the IPv4-mapped range', () {
    test('::ffff:0:0/95 is an IPv6 range: no IPv4 address, mapped or not, '
        'is in it', () {
      final range = Cidr.parse('::ffff:0:0/95');
      expect(range.contains('8.8.8.8'), isFalse);
      expect(range.contains('::ffff:8.8.8.8'), isFalse);
      expect(range.contains('::fffe:0:1'), isTrue);
      expect(Cidr.parse('::ffff:0:0/96').contains('8.8.8.8'), isTrue);
    });

    test('::/96 holds ::a.b.c.d, not a.b.c.d nor ::ffff:a.b.c.d', () {
      final range = Cidr.parse('::/96');
      expect(range.contains('::1.2.3.4'), isTrue);
      expect(range.contains('::1'), isTrue);
      expect(range.contains('1.2.3.4'), isFalse);
      expect(range.contains('::ffff:1.2.3.4'), isFalse);
    });
  });
}
