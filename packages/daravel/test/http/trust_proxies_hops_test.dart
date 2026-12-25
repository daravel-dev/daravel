import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The hops of `X-Forwarded-For` a [TrustProxiesMiddleware] skips: with
/// `trustAll` only the peer, as Laravel; IPv4-mapped peers and hops match
/// IPv4 ranges.
void main() {
  Future<Request> through(
    TrustProxiesMiddleware middleware, {
    required String peer,
    required String chain,
  }) async {
    final request = Request.fake(
      headers: {'x-forwarded-for': chain, 'x-forwarded-host': 'shop.test'},
      ip: peer,
    );
    await middleware.handle(request, (r) async => Response.text('ok'));
    return request;
  }

  final all = TrustProxiesMiddleware(trustAll: true);
  final tenNet = TrustProxiesMiddleware(proxies: ['10.0.0.0/8']);

  test('with trustAll, only the peer is a trusted hop, as Laravel', () async {
    var request = await through(
      all,
      peer: '10.0.0.1',
      chain: '1.2.3.4, 203.0.113.9',
    );
    expect(request.ip, '203.0.113.9');
    expect(request.ips, ['1.2.3.4', '203.0.113.9', '10.0.0.1']);
    // A hop that is the peer itself is skipped.
    request = await through(all, peer: '10.0.0.1', chain: '1.2.3.4, 10.0.0.1');
    expect(request.ip, '1.2.3.4');
    // Every hop trusted: the first.
    request = await through(all, peer: '10.0.0.1', chain: '10.0.0.1');
    expect(request.ip, '10.0.0.1');
  });

  test('with proxies, the rightmost hop not among them', () async {
    var request = await through(
      tenNet,
      peer: '10.0.0.1',
      chain: '1.2.3.4, 198.51.100.7, 10.0.0.5, 10.0.0.2',
    );
    expect(request.ip, '198.51.100.7');
    request = await through(
      tenNet,
      peer: '10.0.0.1',
      chain: '10.0.0.7, 10.0.0.5',
    );
    expect(request.ip, '10.0.0.7');
  });

  test('a peer not trusted keeps its own address and host', () async {
    final request = await through(
      tenNet,
      peer: '198.51.100.7',
      chain: '1.2.3.4, 10.0.0.5',
    );
    expect(request.ip, '198.51.100.7');
    expect(request.ips, ['198.51.100.7']);
    expect(request.host, 'localhost');
    expect(request.isFromTrustedProxy, isFalse);
  });

  test('IPv4-mapped IPv6 peers and hops match IPv4 ranges', () async {
    var request = await through(
      tenNet,
      peer: '::ffff:10.0.0.1',
      chain: '203.0.113.9, ::ffff:10.0.0.5',
    );
    expect(request.isFromTrustedProxy, isTrue);
    expect(request.ip, '203.0.113.9');
    expect(request.host, 'shop.test');
    request = await through(
      all,
      peer: '::ffff:10.0.0.1',
      chain: '1.2.3.4, 10.0.0.1',
    );
    expect(request.ip, '1.2.3.4');
  });

  test('Cidr compares every bit of its prefix, and none behind it', () {
    final address = InternetAddress('10.170.85.204').rawAddress;
    String flipped(int bit) => InternetAddress.fromRawAddress(
      Uint8List.fromList(address)..[bit ~/ 8] ^= 0x80 >> bit % 8,
    ).address;
    for (var prefix = 1; prefix <= 32; prefix++) {
      final network = Cidr.parse('10.170.85.204/$prefix');
      expect(network.contains(flipped(prefix - 1)), isFalse, reason: '$prefix');
      if (prefix < 32) {
        expect(network.contains(flipped(prefix)), isTrue, reason: '$prefix');
      }
    }
  });

  test('Cidr unwraps ::ffff:0:0/96 to IPv4', () {
    expect(Cidr.parse('10.0.0.0/8').contains('::ffff:10.1.2.3'), isTrue);
    expect(Cidr.parse('10.0.0.0/8').contains('::ffff:11.1.2.3'), isFalse);
    expect(Cidr.parse('::ffff:10.0.0.0/104').contains('10.1.2.3'), isTrue);
    expect(Cidr.parse('::ffff:10.0.0.0/104').contains('11.0.0.1'), isFalse);
    expect(Cidr.parse('::ffff:0:0/96').contains('8.8.8.8'), isTrue);
    expect(Cidr.parse('::ffff:10.0.0.1').contains('10.0.0.1'), isTrue);
    // Other IPv6 ranges still hold no IPv4 address.
    expect(Cidr.parse('::/0').contains('10.0.0.1'), isFalse);
    expect(Cidr.parse('::/0').contains('::ffff:10.0.0.1'), isFalse);
    // Only ::ffff:a.b.c.d is mapped: ::1 is not 0.0.0.1.
    expect(Cidr.parse('::1').contains('0.0.0.1'), isFalse);
    expect(Cidr.parse('0.0.0.1').contains('::1'), isFalse);
    expect(Cidr.parse('::1').contains('::1'), isTrue);
    expect(Cidr.parse('2001:db8::/32').contains('2001:db8::1'), isTrue);
    expect(Cidr.parse('::ffff:10.0.0.0/104').toString(), '::ffff:10.0.0.0/104');
  });
}
