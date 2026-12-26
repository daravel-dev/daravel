@Tags(['security'])
library;

import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// #328: `Request.fullUrl` and friends, and trusted proxies from the
/// environment (`TRUSTED_PROXIES`, `TRUSTED_HEADERS`) or
/// `middleware.trustProxies(at:, headers:)`, as Laravel's
/// `$middleware->trustProxies()`.
void main() {
  group('fullUrl', () {
    test('the URL with the query as the client sent it', () {
      expect(
        Request.fake(path: '/api/users?b=2&a=1').fullUrl,
        'http://localhost/api/users?b=2&a=1',
      );
      // At the root, as Laravel: `/?`, not `?` after the host.
      expect(Request.fake(path: '/?a=1').fullUrl, 'http://localhost/?a=1');
      expect(Request.fake(path: '/x').fullUrl, 'http://localhost/x');
      expect(Request.fake(path: '/x?').fullUrl, 'http://localhost/x');
      expect(Request.fake(path: '/').fullUrl, 'http://localhost');
      expect(
        Request.fake(path: '/x/', headers: {'host': 'shop.test:8080'}).fullUrl,
        'http://shop.test:8080/x',
      );
    });

    test('with forwarded scheme, host and port from a trusted proxy', () async {
      final request = Request.fake(
        path: '/orders?page=2',
        headers: {
          'x-forwarded-proto': 'https',
          'x-forwarded-host': 'shop.example.com',
          'x-forwarded-port': '8443',
        },
      );
      expect(request.fullUrl, 'http://localhost/orders?page=2');
      await TrustProxiesMiddleware(proxies: ['127.0.0.1'])
          .handle(request, (r) async => Response.text('ok'));
      expect(request.fullUrl, 'https://shop.example.com:8443/orders?page=2');
    });

    test(
      'a forwarded port has at most five digits and is at most 65535',
      () async {
        for (final (sent, seen) in const [
          ('54321', ':54321'),
          ('65535', ':65535'),
          ('65536', ''),
          ('100000', ''),
          ('1e3', ''),
        ]) {
          final request = Request.fake(
            path: '/x',
            headers: {
              'x-forwarded-proto': 'https',
              'x-forwarded-host': 'shop.example.com',
              'x-forwarded-port': sent,
            },
          );
          await TrustProxiesMiddleware(proxies: ['127.0.0.1'])
              .handle(request, (r) async => Response.text('ok'));
          expect(
            request.fullUrl,
            'https://shop.example.com$seen/x',
            reason: sent,
          );
        }
      },
    );

    test('fullUrlWithoutQuery removes a top-level key with a dot as it is '
        'before reading the dot as a path, as Arr::forget', () {
      final request = Request.fake(
        path: '/x?token.id=1&token[id]=2&token[name]=a',
      );
      expect(
        request.fullUrlWithoutQuery('token.id'),
        'http://localhost/x?token%5Bid%5D=2&token%5Bname%5D=a',
      );
      // Without such a key, the dot is a path.
      expect(
        Request.fake(path: '/x?token[id]=2&token[name]=a')
            .fullUrlWithoutQuery('token.id'),
        'http://localhost/x?token%5Bname%5D=a',
      );
    });

    test('the query is encoded as rawurlencode: only A-Z a-z 0-9 - _ . ~ '
        'are kept', () {
      final request = Request.fake(path: '/x');
      expect(
        request.fullUrlWithQuery({'q': "it's (a)*! ~-_.", 'k[]': 'é'}),
        'http://localhost/x?q=it%27s%20%28a%29%2A%21%20~-_.&k%5B%5D=%C3%A9',
      );
    });

    test('fullUrlWithoutQuery reaches into lists by index, and keeps the '
        'indices of the rest, as Arr::except and http_build_query', () {
      final request = Request.fake(
        path: '/x?users[0][token]=secret&users[0][name]=Ana&users[1][token]=t2',
      );
      expect(
        request.fullUrlWithoutQuery('users.0.token'),
        'http://localhost/x?users%5B0%5D%5Bname%5D=Ana&users%5B1%5D%5Btoken%5D=t2',
      );
      // The second user keeps its index once the first is gone.
      expect(
        request.fullUrlWithoutQuery('users.0'),
        'http://localhost/x?users%5B1%5D%5Btoken%5D=t2',
      );
      expect(
        request.fullUrlWithoutQuery(['users.1.token', 'users.0.token']),
        'http://localhost/x?users%5B0%5D%5Bname%5D=Ana',
      );
      // Not an index of the list: nothing removed.
      for (final key in ['users.2.token', 'users.x', 'users.-1', 'users.01']) {
        expect(
          request.fullUrlWithoutQuery(key),
          'http://localhost/x?users%5B0%5D%5Btoken%5D=secret&users%5B0%5D%5Bname%5D=Ana&users%5B1%5D%5Btoken%5D=t2',
          reason: key,
        );
      }
      // The request's own query is not changed.
      expect(request.fullUrlWithoutQuery('users.0.token'), contains('name'));
      expect(request.queryInput['users'], hasLength(2));
    });

    test('fullUrlWithQuery merges, fullUrlWithoutQuery removes', () {
      final request = Request.fake(path: '/posts?sort=new&page=1&tags[]=a');
      expect(
        request.fullUrlWithQuery({'page': 2, 'q': 'a b'}),
        'http://localhost/posts?sort=new&page=2&tags%5B0%5D=a&q=a%20b',
      );
      // A null value leaves the key out, as http_build_query.
      expect(
        request.fullUrlWithQuery({'page': null}),
        'http://localhost/posts?sort=new&tags%5B0%5D=a',
      );
      expect(
        request.fullUrlWithoutQuery(['page', 'tags']),
        'http://localhost/posts?sort=new',
      );
      expect(
        request.fullUrlWithoutQuery(['sort', 'page', 'tags']),
        'http://localhost/posts',
      );
      expect(
        Request.fake(path: '/?a=1').fullUrlWithQuery({'b': true}),
        'http://localhost/?a=1&b=1',
      );
      expect(
        Request.fake(path: '/list').fullUrlWithQuery({'page': 3}),
        'http://localhost/list?page=3',
      );
      expect(
        Request.fake(path: '/list').fullUrlWithQuery({}),
        'http://localhost/list',
      );
      // Dots reach into the query, as Arr::except.
      expect(
        Request.fake(path: '/s?filter[status]=open&filter[user]=7')
            .fullUrlWithoutQuery(['filter.status']),
        'http://localhost/s?filter%5Buser%5D=7',
      );
    });
  });

  group('the X-Forwarded-For chain', () {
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

    test('with *, only the peer is a trusted hop, as Laravel', () async {
      var request = await through(
        all,
        peer: '10.0.0.1',
        chain: '1.2.3.4, 203.0.113.9',
      );
      expect(request.ip, '203.0.113.9');
      expect(request.ips, ['1.2.3.4', '203.0.113.9', '10.0.0.1']);
      // A hop that is the peer itself is skipped.
      request = await through(
        all,
        peer: '10.0.0.1',
        chain: '1.2.3.4, 10.0.0.1',
      );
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
      // With *, a hop that is the mapped peer is the peer.
      request = await through(
        all,
        peer: '::ffff:10.0.0.1',
        chain: '1.2.3.4, 10.0.0.1',
      );
      expect(request.ip, '1.2.3.4');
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
      // Only ::ffff:a.b.c.d is mapped: ::1 and ::a.b.c.d are not IPv4.
      expect(Cidr.parse('::1').contains('0.0.0.1'), isFalse);
      expect(Cidr.parse('0.0.0.1').contains('::1'), isFalse);
      expect(Cidr.parse('::1').contains('::1'), isTrue);
      expect(Cidr.parse('2001:db8::/32').contains('2001:db8::1'), isTrue);
      expect(
        Cidr.parse('::ffff:10.0.0.0/104').toString(),
        '::ffff:10.0.0.0/104',
      );
    });
  });

  group('trusted proxies from the environment', () {
    late Application app;

    Future<TestClient> boot(
      Map<String, String> env, {
      void Function(MiddlewareRegistry middleware)? configure,
      List<ServiceProvider> providers = const [],
    }) async {
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(<String, String>{
            'APP_ENV': 'testing',
            'DB_DATABASE': ':memory:',
            ...env,
          })
          .withLogLevel(LogLevel.error)
          .withRouting(
            web: (router) => router.get(
              '/where',
              (q) => <String, Object?>{
                'ip': q.ip,
                'scheme': q.scheme,
                'host': q.host,
                'port': q.port,
                'full': q.fullUrl,
                'trusted': q.isFromTrustedProxy,
              },
            ),
          )
          .withMiddleware(configure ?? (_) {})
          .withProviders(providers)
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      return TestClient(app);
    }

    const forwarded = {
      'x-forwarded-for': '203.0.113.9',
      'x-forwarded-proto': 'https',
      'x-forwarded-host': 'shop.example.com',
      'x-forwarded-port': '8443',
    };

    Future<Map<String, Object?>> where(TestClient client) async {
      final response = await client.get('/where?a=1', headers: forwarded);
      expect(response.status, 200);
      return response.json as Map<String, Object?>;
    }

    int trustCount(Application app) =>
        app.middleware.global.whereType<TrustProxiesMiddleware>().length;

    test('unset or empty: no proxy is trusted', () async {
      for (final env in [
        <String, String>{},
        {'TRUSTED_PROXIES': ' '},
      ]) {
        final body = await where(await boot(env));
        // Exactly what the socket says, as without the middleware.
        expect(body, {
          'ip': '127.0.0.1',
          'scheme': 'http',
          'host': 'localhost',
          'port': 80,
          'full': 'http://localhost/where?a=1',
          'trusted': false,
        });
        expect(trustCount(app), 0);
        await app.shutdown();
      }
    });

    test('a list of addresses and CIDR ranges', () async {
      final body = await where(
        await boot({'TRUSTED_PROXIES': '10.0.0.0/8, 127.0.0.1 ,::1'}),
      );
      expect(body, {
        'ip': '203.0.113.9',
        'scheme': 'https',
        'host': 'shop.example.com',
        'port': 8443,
        'full': 'https://shop.example.com:8443/where?a=1',
        'trusted': true,
      });
      expect(trustCount(app), 1);
    });

    test('a peer outside the list is not trusted', () async {
      final body = await where(await boot({'TRUSTED_PROXIES': '10.0.0.0/8'}));
      expect(body['trusted'], isFalse);
      expect(body['host'], 'localhost');
    });

    test('trustProxies(at: []) trusts none, over TRUSTED_PROXIES', () async {
      final body = await where(
        await boot({
          'TRUSTED_PROXIES': '*',
        }, configure: (m) => m.trustProxies(at: const <String>[])),
      );
      expect(body['trusted'], isFalse);
      expect(body['ip'], '127.0.0.1');
      expect(trustCount(app), 0);
    });

    test(
      'a trusted peer\'s request id whatever TRUSTED_HEADERS says',
      () async {
        final client = await boot({
          'TRUSTED_PROXIES': '127.0.0.1',
          'TRUSTED_HEADERS': 'proto',
          'REQUEST_ID_TRUST_HEADER': 'X-Request-Id',
        }, configure: (m) => m.use([const RequestIdMiddleware()]));
        final response = await client.get(
          '/where',
          headers: {'x-request-id': 'proxy-id-12345'},
        );
        expect(response.headers.first('x-request-id'), 'proxy-id-12345');
      },
    );

    test('* trusts every peer', () async {
      final body = await where(await boot({'TRUSTED_PROXIES': '*'}));
      expect(body['trusted'], isTrue);
      expect(body['ip'], '203.0.113.9');
    });

    test('TRUSTED_HEADERS chooses the headers, aws-elb as Symfony', () async {
      var body = await where(
        await boot({'TRUSTED_PROXIES': '*', 'TRUSTED_HEADERS': 'for, proto'}),
      );
      expect(body['ip'], '203.0.113.9');
      expect(body['scheme'], 'https');
      expect(body['host'], 'localhost');
      expect(body['port'], 443);
      await app.shutdown();
      body = await where(
        await boot({'TRUSTED_PROXIES': '*', 'TRUSTED_HEADERS': 'AWS-ELB'}),
      );
      expect(body['ip'], '203.0.113.9');
      expect(body['scheme'], 'https');
      expect(body['host'], 'localhost');
      expect(body['port'], 8443);
    });

    test(
      'a value that is not an address, range or header fails at boot',
      () async {
        for (final env in [
          {'TRUSTED_PROXIES': '10.0.0.0/33'},
          {'TRUSTED_PROXIES': 'proxy.internal'},
          {'TRUSTED_PROXIES': '*,10.0.0.1'},
          {'TRUSTED_PROXIES': '*', 'TRUSTED_HEADERS': 'for,prefix'},
          {'TRUSTED_PROXIES': '*', 'TRUSTED_HEADERS': ','},
        ]) {
          await expectLater(
            boot(env),
            throwsA(
              isA<ConfigException>().having(
                (e) => e.message,
                'message',
                contains(
                  env.containsKey('TRUSTED_HEADERS')
                      ? 'TRUSTED_HEADERS'
                      : 'TRUSTED_PROXIES',
                ),
              ),
            ),
            reason: '$env',
          );
        }
      },
    );

    test('the proxy is trusted before maintenance mode and the app\'s own '
        'middleware', () async {
      await boot({
        'TRUSTED_PROXIES': '127.0.0.1',
      }, configure: (m) => m.use([const RequestIdMiddleware()]));
      final global = app.middleware.global;
      final trust = global.indexWhere((m) => m is TrustProxiesMiddleware);
      expect(
        trust,
        lessThan(
          global.indexWhere((m) => m is PreventRequestsDuringMaintenance),
        ),
      );
      expect(
        trust,
        lessThan(global.indexWhere((m) => m is RequestIdMiddleware)),
      );
    });

    test(
      'trustProxies(at:, headers:) in code wins over the environment',
      () async {
        final body = await where(
          await boot(
            {'TRUSTED_PROXIES': '10.0.0.0/8', 'TRUSTED_HEADERS': 'for'},
            configure: (m) => m.trustProxies(
              at: ['127.0.0.1'],
              headers: {ForwardedHeader.forwardedHost},
            ),
          ),
        );
        expect(body['trusted'], isTrue);
        expect(body['ip'], '127.0.0.1');
        expect(body['host'], 'shop.example.com');
        expect(body['scheme'], 'http');
        expect(trustCount(app), 1);
      },
    );

    test('trustProxies(at:) takes an untyped list: empty, or of strings', () {
      final none = MiddlewareRegistry()..trustProxies(at: []);
      expect(none.trustedProxies, isEmpty);
      final dynamicList = <dynamic>['10.0.0.1', ' 10.1.0.0/16 '];
      final some = MiddlewareRegistry()..trustProxies(at: dynamicList);
      expect(some.trustedProxies, ['10.0.0.1', '10.1.0.0/16']);
      expect(
        MiddlewareRegistry()..trustProxies(at: <Object?>{'10.0.0.2'}),
        isA<MiddlewareRegistry>(),
      );
      expect(
        () => MiddlewareRegistry().trustProxies(at: <dynamic>['10.0.0.1', 7]),
        throwsArgumentError,
      );
    });

    test('a CIDR prefix is decimal digits only', () {
      for (final bad in [
        '10.0.0.0/-0',
        '10.0.0.0/0x0',
        '10.0.0.0/+8',
        '10.0.0.0/',
        '10.0.0.0/8.0',
        '10.0.0.0/1e1',
        '::/-0',
      ]) {
        expect(() => Cidr.parse(bad), throwsFormatException, reason: bad);
        expect(
          () => TrustProxiesMiddleware.parseProxies(bad),
          throwsFormatException,
          reason: bad,
        );
      }
      expect(Cidr.parse('10.0.0.0/08').contains('10.9.9.9'), isTrue);
      expect(Cidr.parse('10.0.0.0/ 8 ').prefixLength, 8);
      expect(Cidr.parse('0.0.0.0/0').contains('8.8.8.8'), isTrue);
    });

    test('trustProxies(at: \'*\') and a bad address there', () async {
      final body = await where(
        await boot(const {}, configure: (m) => m.trustProxies(at: '*')),
      );
      expect(body['trusted'], isTrue);
      expect(
        () => MiddlewareRegistry().trustProxies(at: ['10.0.0.300']),
        throwsFormatException,
      );
      expect(
        () => MiddlewareRegistry().trustProxies(at: 42),
        throwsArgumentError,
      );
    });

    test(
      'a TrustProxiesMiddleware the app mounts itself is not doubled',
      () async {
        final body = await where(
          await boot(
            {'TRUSTED_PROXIES': '*'},
            configure: (m) => m.use([
              TrustProxiesMiddleware(
                proxies: ['127.0.0.1'],
                headers: {ForwardedHeader.forwardedProto},
              ),
            ]),
          ),
        );
        expect(trustCount(app), 1);
        // The app's own, with its headers.
        expect(body['scheme'], 'https');
        expect(body['ip'], '127.0.0.1');
      },
    );

    test('one mounted after the first request is the only one that applies '
        'from the next', () async {
      final client = await boot({'TRUSTED_PROXIES': '*'});
      expect((await where(client))['host'], 'shop.example.com');
      app.middleware.use([
        TrustProxiesMiddleware(
          proxies: ['127.0.0.1'],
          headers: {ForwardedHeader.forwardedProto},
        ),
      ]);
      final body = await where(client);
      expect(body['scheme'], 'https');
      expect(body['host'], 'localhost');
      expect(body['full'], 'https://localhost/where?a=1');
    });

    test('one a service provider mounts when it boots is the only one that '
        'applies: the automatic one yields to it', () async {
      final body = await where(
        await boot({'TRUSTED_PROXIES': '*'}, providers: [_TrustProtoOnly()]),
      );
      // Only the provider's headers: the scheme, not the host or port.
      expect(body['scheme'], 'https');
      expect(body['host'], 'localhost');
      expect(body['port'], 443);
      expect(body['full'], 'https://localhost/where?a=1');
      expect(body['ip'], '127.0.0.1');
    });
  });
}

/// Mounts a TrustProxiesMiddleware of its own, for the scheme only, when
/// it boots: after the automatic one was mounted from TRUSTED_PROXIES.
final class _TrustProtoOnly extends ServiceProvider {
  @override
  Future<void> boot(Container container) async {
    container.make<MiddlewareRegistry>().use([
      TrustProxiesMiddleware(
        proxies: ['127.0.0.1'],
        headers: {ForwardedHeader.forwardedProto},
      ),
    ]);
  }
}
