import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_medialibrary/daravel_medialibrary.dart';
import 'package:daravel_medialibrary/src/file_adder.dart' show shownUrl;
import 'package:daravel_medialibrary/src/url_download.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// A model to add media to.
final class Photo extends Model with InteractsWithMedia {
  static final ModelDefinition<Photo> definition = ModelDefinition<Photo>(
    table: 'photos',
    factory: Photo.new,
    fillable: ['title'],
    observers: [MediaObserver<Photo>()],
  );

  @override
  ModelDefinition<Photo> get modelDefinition => Photo.definition;
}

final class CreatePhotos extends Migration {
  const CreatePhotos();

  @override
  String get name => '2026_01_01_000000_create_photos';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('photos', (table) {
    table.id();
    table.string('title');
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('photos');
}

/// The head of a 200 response of [length] bytes, written by hand.
List<int> rawHead(int length) =>
    ascii.encode('HTTP/1.1 200 OK\r\nContent-Length: $length\r\n\r\n');

Uint8List jpeg(int width, int height) {
  final image = img.Image(width: width, height: height);
  img.fill(image, color: img.ColorRgb8(200, 30, 30));
  return img.encodeJpg(image);
}

/// A test server on 127.0.0.1: each path answers as its handler says, and
/// every request is recorded.
final class TestServer {
  TestServer._(this._server);

  final HttpServer _server;
  final Map<String, Future<void> Function(HttpRequest request)> routes = {};
  final List<HttpRequest> requests = [];

  static Future<TestServer> start({SecurityContext? context}) async {
    final server = context == null
        ? await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
        : await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, context);
    final test = TestServer._(server);
    server.listen((request) async {
      test.requests.add(request);
      final route = test.routes[request.uri.path];
      try {
        if (route == null) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        } else {
          await route(request);
        }
      } on Object {
        // The client went away.
      }
    });
    return test;
  }

  int get port => _server.port;

  Future<void> close() => _server.close(force: true);
}

/// A relay on 127.0.0.1 to the server on [target]: what the server sends
/// is passed on, until [corruptAfter] bytes have been, when 4 000 bytes
/// of garbage go in their place and nothing more is passed. [clientClosed]
/// completes when the client closes its connection.
final class Relay {
  Relay._(this._server);

  final ServerSocket _server;
  final Completer<void> _clientClosed = Completer<void>();

  static Future<Relay> start(int target, {int? corruptAfter}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final relay = Relay._(server);
    server.listen((client) async {
      client.done.ignore();
      final upstream = await Socket.connect(
        InternetAddress.loopbackIPv4,
        target,
      );
      upstream.done.ignore();
      void closed() {
        if (!relay._clientClosed.isCompleted) {
          relay._clientClosed.complete();
        }
        upstream.destroy();
      }

      client.listen(
        upstream.add,
        onDone: closed,
        onError: (Object _) => closed(),
      );
      var forwarded = 0;
      var corrupted = false;
      upstream.listen((data) {
        if (corrupted) {
          return;
        }
        if (corruptAfter != null && forwarded + data.length > corruptAfter) {
          corrupted = true;
          client.add(List.filled(4000, 0x42));
          return;
        }
        forwarded += data.length;
        client.add(data);
      }, onError: (Object _) {});
    });
    return relay;
  }

  int get port => _server.port;

  Future<void> get clientClosed => _clientClosed.future;

  Future<void> close() => _server.close();
}

/// A CA and a certificate for `media.test` it signs, made with `openssl`;
/// null when there is no `openssl`.
///
/// Within what macOS's trust evaluation, which `dart:io` uses there,
/// takes for a TLS server certificate (Apple's "Requirements for trusted
/// certificates in iOS 13 and macOS 10.15", and the 398-day limit after):
/// RSA 2048 and SHA-256, the name in the subject alternative names, the
/// serverAuth extended key usage, and a validity of 365 days; the CA has
/// `CA:TRUE` and `keyCertSign`. No `-subj` and only relative paths, which
/// the MSYS `openssl` of Git for Windows could rewrite.
final class TestCertificates {
  TestCertificates(this.ca, this.chain, this.key);

  final List<int> ca;
  final List<int> chain;
  final List<int> key;

  static Future<TestCertificates?> make(Directory dir) async {
    File('${dir.path}/ca.cnf').writeAsStringSync('''
[req]
distinguished_name = dn
prompt = no
x509_extensions = ca
[dn]
CN = Daravel test CA
[ca]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, cRLSign
subjectKeyIdentifier = hash
''');
    File('${dir.path}/leaf.cnf').writeAsStringSync('''
[req]
distinguished_name = dn
prompt = no
[dn]
CN = media.test
[leaf]
basicConstraints = critical, CA:FALSE
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = DNS:media.test
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid, issuer
''');
    Future<bool> run(List<String> args) async {
      try {
        final result = await Process.run(
          'openssl',
          args,
          workingDirectory: dir.path,
        );
        return result.exitCode == 0;
      } on ProcessException {
        return false;
      }
    }

    final made =
        await run([
          'req', '-x509', '-config', 'ca.cnf', '-newkey', 'rsa:2048', //
          '-nodes', '-sha256', '-keyout', 'ca.key', '-out', 'ca.crt', //
          '-days', '3650',
        ]) &&
        await run([
          'req', '-new', '-config', 'leaf.cnf', '-newkey', 'rsa:2048', //
          '-nodes', '-sha256', '-keyout', 'leaf.key', '-out', 'leaf.csr',
        ]) &&
        await run([
          'x509', '-req', '-in', 'leaf.csr', '-CA', 'ca.crt', //
          '-CAkey', 'ca.key', '-CAcreateserial', '-sha256', //
          '-out', 'leaf.crt', '-days', '365', //
          '-extfile', 'leaf.cnf', '-extensions', 'leaf',
        ]);
    if (!made) {
      return null;
    }
    return TestCertificates(
      File('${dir.path}/ca.crt').readAsBytesSync(),
      File('${dir.path}/leaf.crt').readAsBytesSync(),
      File('${dir.path}/leaf.key').readAsBytesSync(),
    );
  }
}

/// [download], failing the test with the reason when it is unreachable.
Future<FileAdder> reached(Future<FileAdder> download) async {
  try {
    return await download;
  } on UnreachableUrl catch (error) {
    fail('${error.message}: ${error.reason}');
  }
}

void main() {
  group('isPublicAddress', () {
    const refused = [
      '0.0.0.0', '0.255.255.255', //
      '10.0.0.0', '10.255.255.255', //
      '100.64.0.0', '100.127.255.255', //
      '127.0.0.1', '127.255.255.255', //
      '169.254.0.0', '169.254.169.254', '169.254.255.255', //
      '172.16.0.0', '172.31.255.255', //
      '192.0.0.0', '192.0.0.255', //
      '192.0.2.1', '198.51.100.1', '203.0.113.1', //
      '192.168.0.0', '192.168.255.255', //
      '198.18.0.0', '198.19.255.255', //
      '224.0.0.1', '239.255.255.255', //
      '240.0.0.0', '255.255.255.255', //
      '::', '::1', //
      'fc00::1', 'fdff:ffff::1', //
      'fe80::1', 'febf::1', 'fec0::1', //
      'ff02::1', 'ff0e::1', //
      '::ffff:127.0.0.1', '::ffff:10.0.0.1', '::ffff:169.254.169.254', //
      '::127.0.0.1', '::10.0.0.1', //
      '64:ff9b::a00:1', '64:ff9b::7f00:1', '64:ff9b:1::1', //
      '2002:7f00:1::', '2002:a00:1::1', //
      '2001::1', '2001:db8::1', '100::1', //
      '192.88.99.1', //
      '::ffff:0:127.0.0.1', '::ffff:0:a00:1', '::1:0:0:1', '1::1', //
      '4000::1', '5f00::1', 'e000::1', '100:0:0:1::1', //
      '2001:2::1', '2001:10::1', '2001:20::1', '2001:1ff::1', //
      '3fff::1', '3fff:fff::1',
    ];
    const allowed = [
      '1.1.1.1', '8.8.8.8', '9.9.9.9', //
      '100.63.255.255', '100.128.0.0', //
      '126.255.255.255', '128.0.0.0', //
      '169.253.255.255', '169.255.0.0', //
      '172.15.255.255', '172.32.0.0', //
      '192.0.1.0', '192.167.255.255', '192.169.0.0', //
      '198.17.255.255', '198.20.0.0', //
      '223.255.255.255', //
      '2606:4700:4700::1111', '2001:4860:4860::8888', //
      '::ffff:8.8.8.8', '64:ff9b::808:808', '2002:808:808::1', //
      '::ffff:0:808:808', '2001:200::1', '2c0f:f248::1', '3ffe:ffff::1', //
      '192.88.98.255', '192.88.100.0',
    ];
    for (final address in refused) {
      test('refuses $address', () {
        expect(isPublicAddress(InternetAddress(address)), isFalse);
      });
    }
    for (final address in allowed) {
      test('allows $address', () {
        expect(isPublicAddress(InternetAddress(address)), isTrue);
      });
    }
  });

  test('sanitizeFileName refuses a name that is empty, `.` or `..` once '
      'cleaned', () {
    for (final name in ['.', '..', '..\u0000', '.\u200b', '\u0000', '']) {
      expect(
        () => sanitizeFileName(name),
        throwsA(isA<FileCannotBeAdded>()),
        reason: name,
      );
    }
    expect(sanitizeFileName('...'), '...');
    expect(sanitizeFileName('.env.jpg'), '.env.jpg');
  });

  group('vetUrl', () {
    test('takes https, and http only when allowed', () {
      expect(
        vetUrl('https://example.com/a.jpg', allowHttp: false).host,
        'example.com',
      );
      expect(
        () => vetUrl('http://example.com/a.jpg', allowHttp: false),
        throwsA(
          isA<InvalidUrl>().having(
            (e) => e.message,
            'message',
            'Could not add `http://example.com/a.jpg` because it does not '
                'start with `https://` (MEDIA_DOWNLOADER_ALLOW_HTTP is off)',
          ),
        ),
      );
      expect(
        vetUrl('http://example.com/a.jpg', allowHttp: true).scheme,
        'http',
      );
    });

    test("refuses other schemes with Spatie's message", () {
      for (final url in [
        'ftp://example.com/a.jpg',
        'file:///etc/passwd',
        'gopher://example.com/',
        'example.com/a.jpg',
      ]) {
        expect(
          () => vetUrl(url, allowHttp: true),
          throwsA(
            isA<InvalidUrl>().having(
              (e) => e.message,
              'message',
              'Could not add `$url` because it does not start with either '
                  '`http://` or `https://`',
            ),
          ),
          reason: url,
        );
      }
    });

    test('refuses a user name or password, and does not repeat it', () {
      expect(
        () => vetUrl('https://user:secret@example.com/a.jpg', allowHttp: false),
        throwsA(
          isA<InvalidUrl>().having(
            (e) => e.message,
            'message',
            'Could not add `https://example.com/a.jpg` because it holds a '
                'user name or password',
          ),
        ),
      );
    });

    test('refuses numeric hosts not written as an IP address', () {
      for (final url in [
        'https://2130706433/',
        'https://0x7f.1/',
        'https://127.1/',
        'https://0177.0.0.1/',
        'https://[fe80::1%25eth0]/',
        'https://[fe80::1%251]/',
        'https://[::ffff:7f00:1%25lo]/',
        'https://example.0x10/',
        'https://127.000.0.1/',
        'https://256.0.0.1/',
        'https://1.2.3.4.5/',
      ]) {
        expect(
          () => vetUrl(url, allowHttp: false),
          throwsA(isA<InvalidUrl>()),
          reason: url,
        );
      }
      expect(vetUrl('https://127.0.0.1/', allowHttp: false).host, '127.0.0.1');
      expect(
        vetUrl('https://[2606:4700::1111]/', allowHttp: false).host,
        '2606:4700::1111',
      );
      expect(
        vetUrl('https://cdn1.example.com/', allowHttp: false).host,
        'cdn1.example.com',
      );
    });

    test('refuses a port outside 1 to 65535', () {
      for (final url in [
        'https://example.com:0/',
        'https://example.com:65536/',
        'https://example.com:70000/',
        'https://example.com:99999/',
      ]) {
        expect(
          () => vetUrl(url, allowHttp: false),
          throwsA(
            isA<InvalidUrl>().having(
              (e) => e.message,
              'message',
              endsWith('because its port is not between 1 and 65535'),
            ),
          ),
          reason: url,
        );
      }
      expect(
        vetUrl('https://example.com:65535/', allowHttp: false).port,
        65535,
      );
      expect(vetUrl('https://example.com:8443/', allowHttp: false).port, 8443);
    });

    test('takes the URL without the white space around it', () {
      expect(
        vetUrl('  https://example.com/a.jpg\n', allowHttp: false).toString(),
        'https://example.com/a.jpg',
      );
    });

    test('shownUrl never repeats a user name, password, query or '
        'fragment', () {
      expect(
        shownUrl('https://user:secret@example.com/a.jpg?t=1#x'),
        'https://example.com/a.jpg',
      );
      // A `#` in the password: not a URL Uri reads, nothing of its
      // authority shown.
      expect(shownUrl('https://user:se#cret@h/'), 'https://…');
      expect(shownUrl('https://h?token=a@b/c'), 'https://h');
      expect(shownUrl('http://[::1]:8080/a b'), 'http://[::1]:8080/a%20b');
      expect(shownUrl('ftp://example.com/a.jpg'), 'ftp://example.com/a.jpg');
      expect(shownUrl('example.com/a.jpg'), 'example.com/a.jpg');
      expect(shownUrl('file:///etc/passwd'), 'file:///etc/passwd');
      expect(shownUrl('ht tp://u:p@h/'), '…');
      // No authority: nothing after the scheme.
      expect(shownUrl('https:user:pw@h/'), 'https:…');
      expect(shownUrl('mailto:someone@example.com'), 'mailto:…');
      expect(shownUrl('u@h/x'), '…');
    });

    test('shownUrl masks a password-shaped `user:pw@` in the path', () {
      for (final (url, shown) in [
        (
          'http://cdn.example/app:S3cr3t@files/a.jpg',
          'http://cdn.example/app:***@files/a.jpg',
        ),
        (
          'https://cdn.example:8443/x/app:S3cr3t@files/a.jpg?t=1',
          'https://cdn.example:8443/x/app:***@files/a.jpg',
        ),
        (
          'https://u:S3cr3t@cdn.example/r/https://v:S3cr3t@h2/a.jpg',
          'https://cdn.example/r/https://v:***@h2/a.jpg',
        ),
        // Without a password nothing changes.
        ('https://cdn.example/a@2x.png', 'https://cdn.example/a@2x.png'),
        ('http://[::1]:8080/a:b', 'http://[::1]:8080/a:b'),
      ]) {
        expect(shownUrl(url), shown, reason: url);
      }
      for (final error in [
        InvalidUrl('http://cdn.example/app:S3cr3t@files/a.jpg', 'no'),
        UnreachableUrl('http://cdn.example/app:S3cr3t@files/a.jpg', 'no'),
      ]) {
        expect('$error', isNot(contains('S3cr3t')), reason: '$error');
        expect('$error', contains('app:***@files'), reason: '$error');
      }
    });

    test('refuses a URL without a host', () {
      expect(
        () => vetUrl('https:///a.jpg', allowHttp: false),
        throwsA(isA<InvalidUrl>()),
      );
    });
  });

  group('addMediaFromUrl', () {
    late Directory dir;
    late TestServer server;
    final apps = <Application>[];
    late List<String> lookups;
    late Map<String, List<String>> dns;

    /// The ports of this test's own servers.
    late Set<int> ownPorts;

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('daravel_url_');
      server = await TestServer.start();
      ownPorts = {server.port};
      lookups = [];
      dns = {
        'media.test': ['127.0.0.1'],
        'evil.test': ['10.0.0.5'],
        'mixed.test': ['127.0.0.1', '192.168.1.1'],
      };
    });

    tearDown(() async {
      for (final app in apps) {
        await app.shutdown();
      }
      apps.clear();
      await server.close();
      await deleteTempDirectory(dir);
    });

    Future<List<InternetAddress>> lookup(String host) async {
      lookups.add(host);
      final addresses = dns[host];
      if (addresses == null) {
        throw SocketException('Failed host lookup: $host');
      }
      return [for (final a in addresses) InternetAddress(a)];
    }

    /// The test servers are on 127.0.0.1: tests that reach them allow
    /// that address on their ports, and nothing else (no other service of
    /// the machine, no outside network).
    bool ownServers(InternetAddress address, int port) =>
        address.address == '127.0.0.1' && ownPorts.contains(port);

    /// A server that accepts connections and never answers; [closed]
    /// completes when the client closes the connection.
    Future<(ServerSocket, Future<void>)> silentServer() async {
      final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      ownPorts.add(silent.port);
      final closed = Completer<void>();
      silent.listen(
        (socket) => socket.listen(
          (_) {},
          onDone: () => closed.isCompleted ? null : closed.complete(),
          onError: (Object _) => closed.isCompleted ? null : closed.complete(),
        ),
      );
      return (silent, closed.future);
    }

    Future<Application> booted({
      Map<String, String> env = const {},
      UrlDownloader? downloader,
    }) async {
      final app = Application.configure(basePath: dir.path)
          .withMediaLibrary()
          .withEnv({
            'APP_ENV': 'testing',
            'APP_URL': 'https://example.test',
            'LOG_LEVEL': 'error',
            'DB_DATABASE': '${dir.path}/app.sqlite',
            'QUEUE_CONNECTION': 'sync',
            'MEDIA_DOWNLOADER_ALLOW_HTTP': 'true',
            ...env,
          })
          .withMigrations(const [CreatePhotos(), CreateMediaTable()])
          .withModels([Photo.definition])
          .create();
      await app.boot();
      apps.add(app);
      await app.run(() async {
        await App.make<Migrator>().run();
        App.container.instance<UrlDownloader>(
          downloader ?? UrlDownloader(lookup: lookup, allowAddress: ownServers),
        );
      });
      return app;
    }

    String url(String path, {String host = 'media.test'}) =>
        'http://$host:${server.port}$path';

    void serve(
      String path,
      List<int> body, {
      String contentType = 'application/octet-stream',
      Map<String, String> headers = const {},
      bool chunked = false,
    }) {
      server.routes[path] = (request) async {
        final response = request.response;
        response.headers.contentType = ContentType.parse(contentType);
        headers.forEach(response.headers.set);
        if (!chunked) {
          response.contentLength = body.length;
        }
        response.add(body);
        await response.close();
      };
    }

    List<String> storedFiles() {
      final root = Directory('${dir.path}/storage/app/public');
      return root.existsSync()
          ? [
              for (final entity in root.listSync(recursive: true))
                if (entity is File) entity.path,
            ]
          : const [];
    }

    test(
      'downloads the file, its type read from the content, named from '
      'the URL path, over the vetted address with the original Host',
      () async {
        final app = await booted();
        final photo = jpeg(40, 30);
        serve('/photos/holiday.jpg', photo, contentType: 'text/plain');
        await app.run(() async {
          final owner = await Photo.definition.query().create({'title': 'A'});
          // The name resolves once: a second lookup would find nothing.
          final adder = await owner.addMediaFromUrl(
            url('/photos/holiday.jpg?signature=secret'),
          );
          dns['media.test'] = [];
          final media = await adder.toMediaCollection();
          expect(media.fileName, 'holiday.jpg');
          expect(media.name, 'holiday');
          expect(media.mimeType, 'image/jpeg');
          expect(media.size, photo.length);
          expect(await Storage.disk(media.disk).getBytes(media.path()), photo);
          expect(lookups, ['media.test']);
          final request = server.requests.single;
          expect(request.headers.host, 'media.test');
          expect(request.headers.port, server.port);
          expect(request.headers.value('accept-encoding'), 'identity');
          expect(request.headers.value('user-agent'), 'Daravel MediaLibrary');
          expect(request.uri.query, 'signature=secret');
        });
      },
    );

    test('names the file as Spatie: decoded, `file` for an empty path, and '
        'the subtype of its type when the name has no extension', () async {
      final app = await booted();
      final photo = jpeg(8, 8);
      for (final path in ['/', '/a%20b', '/x+y.png', '/dir/', '/raw']) {
        serve(path, photo);
      }
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        Future<String> named(String path, {String? fileName}) async =>
            (await (await owner.addMediaFromUrl(
              url(path),
              fileName: fileName,
            )).toMediaCollection()).fileName;
        expect(await named('/'), 'file.jpeg');
        expect(await named('/a%20b'), 'a-b.jpeg');
        expect(await named('/x+y.png'), 'x-y.png');
        expect(await named('/dir/'), 'dir.jpeg');
        expect(await named('/raw', fileName: 'mine.jpg'), 'mine.jpg');
      });
    });

    test('allowedMimeTypes is checked on the content, as '
        'addMediaFromBase64', () async {
      final app = await booted();
      serve(
        '/fake.jpg',
        utf8.encode('not an image'),
        contentType: 'image/jpeg',
      );
      serve('/real.jpg', jpeg(8, 8));
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        await expectLater(
          owner.addMediaFromUrl(
            url('/fake.jpg'),
            allowedMimeTypes: ['image/jpeg', 'image/png'],
          ),
          throwsA(
            isA<MimeTypeNotAllowed>().having(
              (e) => e.message,
              'message',
              'File has a mime type of text/plain, while only image/jpeg, '
                  'image/png are allowed',
            ),
          ),
        );
        final media = await (await owner.addMediaFromUrl(
          url('/real.jpg'),
          allowedMimeTypes: ['image/*'],
        )).toMediaCollection();
        expect(media.mimeType, 'image/jpeg');
        expect(
          () => owner.addMediaFromBase64(
            base64.encode(utf8.encode('text')),
            allowedMimeTypes: ['image/*'],
          ),
          throwsA(isA<MimeTypeNotAllowed>()),
        );
        expect(
          owner
              .addMediaFromBase64(
                base64.encode(jpeg(4, 4)),
                allowedMimeTypes: ['image/*'],
              )
              .runtimeType,
          FileAdder,
        );
      });
    });

    group('refuses addresses that are not public', () {
      Future<void> refused(String target, {UrlDownloader? downloader}) async {
        final app = await booted(downloader: downloader);
        serve('/a.jpg', jpeg(8, 8));
        await app.run(() async {
          final owner = await Photo.definition.query().create({'title': 'A'});
          await expectLater(
            owner.addMediaFromUrl(target),
            throwsA(
              isA<UnreachableUrl>()
                  .having(
                    (e) => e.message,
                    'message',
                    'Url `${target.split('?').first}` cannot be reached',
                  )
                  .having(
                    (e) => e.reason,
                    'reason',
                    'the host has an address that is not public',
                  )
                  // Nothing but the message: no address the host resolved
                  // to.
                  .having(
                    (e) => '$e',
                    'toString',
                    'UnreachableUrl: Url `${target.split('?').first}` cannot '
                        'be reached',
                  ),
            ),
          );
          expect(await Media.query().count(), 0);
        });
        expect(server.requests, isEmpty);
      }

      test('127.0.0.1 by default', () async {
        await refused(
          url('/a.jpg?k=1', host: '127.0.0.1'),
          downloader: UrlDownloader(lookup: lookup),
        );
      });

      test('a name that resolves to 127.0.0.1 by default', () async {
        await refused(url('/a.jpg'), downloader: UrlDownloader(lookup: lookup));
      });

      test('[::1] by default', () async {
        await refused(
          'http://[::1]:${server.port}/a.jpg',
          downloader: UrlDownloader(lookup: lookup),
        );
      });

      test('a name with a private address among its addresses', () async {
        await refused(url('/a.jpg', host: 'mixed.test'));
      });

      test('a private address', () async {
        await refused(url('/a.jpg', host: 'evil.test'));
      });

      test('an IPv4-mapped private address', () async {
        dns['mapped.test'] = ['::ffff:10.0.0.5'];
        await refused(url('/a.jpg', host: 'mapped.test'));
      });

      test('a NAT64 address wrapping a private one', () async {
        dns['nat64.test'] = ['64:ff9b::a00:5'];
        await refused(url('/a.jpg', host: 'nat64.test'));
      });
    });

    test('a host that does not resolve cannot be reached', () async {
      final app = await booted();
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        await expectLater(
          owner.addMediaFromUrl(url('/a.jpg', host: 'nowhere.test')),
          throwsA(
            isA<UnreachableUrl>().having(
              (e) => e.reason,
              'reason',
              'the host was not found',
            ),
          ),
        );
      });
    });

    group('a TLS handshake that never ends', () {
      Future<void> stalls(Map<String, String> env) async {
        final (silent, closed) = await silentServer();
        final app = await booted(env: env);
        try {
          await app.run(() async {
            final owner = await Photo.definition.query().create({'title': 'A'});
            await expectLater(
              owner.addMediaFromUrl('https://media.test:${silent.port}/a.jpg'),
              throwsA(isA<UnreachableUrl>()),
            );
          });
          // The connection is closed with the failure, not left open.
          await closed.timeout(const Duration(seconds: 2));
        } finally {
          await silent.close();
        }
      }

      test('is closed at MEDIA_DOWNLOADER_CONNECT_TIMEOUT', () async {
        await stalls({
          'MEDIA_DOWNLOADER_CONNECT_TIMEOUT': '1',
          'MEDIA_DOWNLOADER_TIMEOUT': '30',
        });
      });

      test('is closed at MEDIA_DOWNLOADER_TIMEOUT', () async {
        await stalls({
          'MEDIA_DOWNLOADER_CONNECT_TIMEOUT': '30',
          'MEDIA_DOWNLOADER_TIMEOUT': '1',
        });
      });
    });

    test('two Location headers cannot be reached, and the connection is '
        'closed', () async {
      final raw = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      ownPorts.add(raw.port);
      final closed = Completer<void>();
      raw.listen((socket) {
        socket
          ..listen(
            (_) {},
            onDone: () => closed.isCompleted ? null : closed.complete(),
            onError: (Object _) =>
                closed.isCompleted ? null : closed.complete(),
          )
          ..add(
            ascii.encode(
              'HTTP/1.1 302 Found\r\nLocation: /a\r\nLocation: /b\r\n'
              'Content-Length: 100\r\n\r\n',
            ),
          );
      });
      final app = await booted();
      try {
        await app.run(() async {
          final owner = await Photo.definition.query().create({'title': 'A'});
          await expectLater(
            owner.addMediaFromUrl('http://media.test:${raw.port}/go'),
            throwsA(
              isA<UnreachableUrl>().having(
                (e) => e.reason,
                'reason',
                'the response has more than one Location header',
              ),
            ),
          );
        });
        await closed.future.timeout(const Duration(seconds: 2));
      } finally {
        await raw.close();
      }
    });

    test('a port outside 1 to 65535 is refused before connecting, with no '
        'uncaught error', () async {
      final uncaught = <Object>[];
      Object? failure;
      await runZonedGuarded(() async {
        try {
          await UrlDownloader(lookup: lookup, allowAddress: ownServers).start(
            'https://media.test:99999/a.jpg',
            allowHttp: false,
            connectTimeout: const Duration(seconds: 1),
            timeout: const Duration(seconds: 2),
            maxBytes: 1000,
          );
        } on Object catch (error) {
          failure = error;
        }
      }, (error, _) => uncaught.add(error));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(failure, isA<InvalidUrl>());
      expect(uncaught, isEmpty);
    });

    test('connectPinned fails its Future on any error, never throws one '
        'outside it', () async {
      final uncaught = <Object>[];
      final failure = await runZonedGuarded(() async {
        try {
          await connectPinned(
            [InternetAddress.loopbackIPv4],
            Uri.parse('https://media.test:99999/'),
            connectTimeout: const Duration(seconds: 1),
          ).socket;
          return null;
        } on Object catch (error) {
          return error;
        }
      }, (error, _) => uncaught.add(error));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(failure, isA<ArgumentError>());
      expect(uncaught, isEmpty);
    });

    test('a redirect to a port outside 1 to 65535 is refused', () async {
      final app = await booted();
      server.routes['/go'] = (request) async {
        request.response
          ..statusCode = 302
          ..headers.set('location', 'http://media.test:99999/a.jpg');
        await request.response.close();
      };
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        await expectLater(
          owner.addMediaFromUrl(url('/go')),
          throwsA(
            isA<UnreachableUrl>().having(
              (e) => e.reason,
              'reason',
              'it redirects to a URL that is refused',
            ),
          ),
        );
      });
    });

    test('a URL with white space around it is downloaded', () async {
      final app = await booted();
      serve('/a.jpg', jpeg(8, 8));
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        final media = await (await owner.addMediaFromUrl(' ${url('/a.jpg')}\n'))
            .toMediaCollection();
        expect(media.fileName, 'a.jpg');
      });
    });

    test('a URL whose name is `.` or `..` is refused', () async {
      final app = await booted();
      serve('/x/..%00', jpeg(8, 8));
      serve('/.%00', jpeg(8, 8));
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        for (final path in ['/x/..%00', '/.%00']) {
          final adder = await owner.addMediaFromUrl(url(path));
          await expectLater(
            adder.toMediaCollection(),
            throwsA(isA<FileCannotBeAdded>()),
            reason: path,
          );
        }
        expect(await Media.query().count(), 0);
      });
    });

    group('redirects', () {
      void redirect(String from, String to, {int status = 302}) {
        server.routes[from] = (request) async {
          request.response
            ..statusCode = status
            ..headers.set('location', to);
          await request.response.close();
        };
      }

      test('follows five, each one vetted, and names the file from the URL '
          'given', () async {
        final app = await booted();
        final photo = jpeg(8, 8);
        serve('/final.jpg', photo);
        redirect('/r1', '/r2', status: 301);
        redirect('/r2', url('/r3'), status: 303);
        redirect('/r3', '/r4', status: 307);
        redirect('/r4', '/r5', status: 308);
        redirect('/r5', '/final.jpg');
        await app.run(() async {
          final owner = await Photo.definition.query().create({'title': 'A'});
          final media = await (await owner.addMediaFromUrl(url('/r1')))
              .toMediaCollection();
          expect(media.fileName, 'r1.jpeg');
          expect(await Storage.disk(media.disk).getBytes(media.path()), photo);
          expect(server.requests.map((r) => r.uri.path), [
            '/r1', '/r2', '/r3', '/r4', '/r5', '/final.jpg', //
          ]);
          expect(lookups, List.filled(6, 'media.test'));
        });
      });

      test('a sixth is refused', () async {
        final app = await booted();
        serve('/final.jpg', jpeg(8, 8));
        for (var i = 0; i < 6; i++) {
          redirect('/r$i', i == 5 ? '/final.jpg' : '/r${i + 1}');
        }
        await app.run(() async {
          final owner = await Photo.definition.query().create({'title': 'A'});
          await expectLater(
            owner.addMediaFromUrl(url('/r0')),
            throwsA(
              isA<UnreachableUrl>().having(
                (e) => e.reason,
                'reason',
                'it redirects more than 5 times',
              ),
            ),
          );
          expect(server.requests, hasLength(6));
        });
      });

      test('to a private address is refused before connecting', () async {
        final app = await booted();
        redirect('/go', 'http://evil.test:${server.port}/a.jpg');
        serve('/a.jpg', jpeg(8, 8));
        await app.run(() async {
          final owner = await Photo.definition.query().create({'title': 'A'});
          await expectLater(
            owner.addMediaFromUrl(url('/go')),
            throwsA(
              isA<UnreachableUrl>().having(
                (e) => e.reason,
                'reason',
                'it redirects to a host with an address that is not public',
              ),
            ),
          );
          expect(server.requests.map((r) => r.uri.path), ['/go']);
        });
      });

      test('to another scheme is refused', () async {
        final app = await booted();
        redirect('/go', 'file:///etc/passwd');
        await app.run(() async {
          final owner = await Photo.definition.query().create({'title': 'A'});
          await expectLater(
            owner.addMediaFromUrl(url('/go')),
            throwsA(
              isA<UnreachableUrl>().having(
                (e) => e.reason,
                'reason',
                'it redirects to a URL that is refused',
              ),
            ),
          );
        });
      });

      test('without a location is a failed status', () async {
        final app = await booted();
        server.routes['/go'] = (request) async {
          request.response.statusCode = 302;
          await request.response.close();
        };
        await app.run(() async {
          final owner = await Photo.definition.query().create({'title': 'A'});
          await expectLater(
            owner.addMediaFromUrl(url('/go')),
            throwsA(
              isA<UnreachableUrl>().having(
                (e) => e.reason,
                'reason',
                'the server answered with status 302',
              ),
            ),
          );
        });
      });
    });

    test('a failed status cannot be reached, the query not repeated', () async {
      final app = await booted();
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        await expectLater(
          owner.addMediaFromUrl(url('/missing.jpg?token=secret#top')),
          throwsA(
            isA<UnreachableUrl>()
                .having(
                  (e) => e.message,
                  'message',
                  'Url `${url('/missing.jpg')}` cannot be reached',
                )
                .having(
                  (e) => e.reason,
                  'reason',
                  'the server answered with status 404',
                ),
          ),
        );
      });
    });

    test('part of a file is not taken for the whole of it', () async {
      final app = await booted();
      final whole = jpeg(8, 8);
      for (final (path, range) in [
        ('/part.jpg', 'bytes 0-99/10000'),
        ('/unknown.jpg', 'bytes 0-${whole.length - 1}/*'),
        ('/none.jpg', null),
        ('/short.jpg', 'bytes 0-9999/10000'),
        ('/chunked.jpg', 'bytes 0-9999/10000'),
        ('/whole.jpg', 'bytes 0-${whole.length - 1}/${whole.length}'),
      ]) {
        server.routes[path] = (request) async {
          final response = request.response..statusCode = 206;
          if (range != null) {
            response.headers.set('content-range', range);
          }
          if (path != '/chunked.jpg') {
            response.contentLength = whole.length;
          }
          response.add(whole);
          await response.close();
        };
      }
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        for (final path in [
          '/part.jpg',
          '/unknown.jpg',
          '/none.jpg',
          '/short.jpg',
          '/chunked.jpg',
        ]) {
          await expectLater(
            owner.addMediaFromUrl(url(path)),
            throwsA(
              isA<UnreachableUrl>().having(
                (e) => e.reason,
                'reason',
                'the server sent only part of the file (status 206)',
              ),
            ),
            reason: path,
          );
        }
        final media = await (await owner.addMediaFromUrl(url('/whole.jpg')))
            .toMediaCollection();
        expect(media.size, whole.length);
      });
    });

    test('a body that grows over MEDIA_MAX_FILE_SIZE among its first bytes '
        'and then stalls is refused at once', () async {
      final app = await booted(env: {'MEDIA_MAX_FILE_SIZE': '1000'});
      final end = Completer<void>();
      server.routes['/stalls'] = (request) async {
        final response = request.response
          ..bufferOutput = false
          ..add(Uint8List(1001));
        await response.flush();
        await end.future;
        await response.close();
      };
      addTearDown(end.complete);
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        await expectLater(
          owner
              .addMediaFromUrl(url('/stalls'))
              .timeout(const Duration(seconds: 5)),
          throwsA(isA<FileCannotBeAdded>()),
        );
      });
    });

    test('a compressed response is refused: nothing is decompressed', () async {
      final app = await booted();
      serve(
        '/a.jpg',
        gzip.encode(jpeg(8, 8)),
        headers: {'content-encoding': 'gzip'},
      );
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        await expectLater(
          owner.addMediaFromUrl(url('/a.jpg')),
          throwsA(
            isA<UnreachableUrl>().having(
              (e) => e.reason,
              'reason',
              'the response has the content encoding gzip',
            ),
          ),
        );
      });
    });

    test('a long Content-Encoding is cut short in the reason', () async {
      final app = await booted();
      serve('/a.jpg', jpeg(8, 8), headers: {'content-encoding': 'x' * 500});
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        await expectLater(
          owner.addMediaFromUrl(url('/a.jpg')),
          throwsA(
            isA<UnreachableUrl>().having(
              (e) => e.reason,
              'reason',
              'the response has the content encoding ${'x' * 64}…',
            ),
          ),
        );
      });
    });

    test('a Content-Length over MEDIA_MAX_FILE_SIZE is refused before the '
        'body is read', () async {
      final app = await booted(env: {'MEDIA_MAX_FILE_SIZE': '1000'});
      serve('/big.jpg', Uint8List(1001));
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        await expectLater(
          owner.addMediaFromUrl(url('/big.jpg')),
          throwsA(
            isA<FileCannotBeAdded>().having(
              (e) => e.message,
              'message',
              'File has a size of 1001 B which is greater than the maximum '
                  'allowed 1000 B',
            ),
          ),
        );
      });
    });

    test('a body without a length that grows over MEDIA_MAX_FILE_SIZE stops '
        'being read; nothing is kept', () async {
      final app = await booted(env: {'MEDIA_MAX_FILE_SIZE': '200000'});
      final head = jpeg(8, 8);
      final aborted = Completer<bool>();
      var sent = 0;
      server.routes['/endless'] = (request) async {
        // No length: the body ends when the connection does.
        final socket = await request.response.detachSocket(writeHeaders: false);
        var gone = false;
        unawaited(socket.done.then((_) {}, onError: (Object _) => gone = true));
        try {
          socket
            ..add(ascii.encode('HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n'))
            ..add(head);
          for (var i = 0; i < 10000 && !gone; i++) {
            socket.add(Uint8List(16 * 1024));
            sent += 16 * 1024;
            await socket.flush();
          }
        } on Object {
          gone = true;
        }
        socket.destroy();
        aborted.complete(gone);
      };
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        // Refused by the first call where the bytes it looks at are past the
        // limit already (they come in pieces of any size), else by the second.
        Future<void> add() async {
          final adder = await owner.addMediaFromUrl(url('/endless'));
          await adder.toMediaCollection();
        }

        await expectLater(add(), throwsA(isA<FileCannotBeAdded>()));
        expect(await Media.query().count(), 0);
        expect(storedFiles(), isEmpty);
      });
      expect(await aborted.future.timeout(const Duration(seconds: 10)), isTrue);
      expect(sent, lessThan(10000 * 16 * 1024));
    });

    test(
      'a connection lost in the body cannot be reached; nothing is kept',
      () async {
        final app = await booted();
        final photo = jpeg(64, 64);
        server.routes['/cut.jpg'] = (request) async {
          final socket = await request.response.detachSocket(
            writeHeaders: false,
          );
          // More than the first 64 KiB, so addMediaFromUrl returns.
          socket
            ..add(rawHead(photo.length + 200000))
            ..add(photo)
            ..add(Uint8List(100000));
          await socket.flush();
          socket.destroy();
        };
        await app.run(() async {
          final owner = await Photo.definition.query().create({'title': 'A'});
          final adder = await owner.addMediaFromUrl(url('/cut.jpg'));
          await expectLater(
            adder.toMediaCollection(),
            throwsA(
              isA<UnreachableUrl>().having(
                (e) => e.reason,
                'reason',
                'the connection failed while reading the response',
              ),
            ),
          );
          expect(await Media.query().count(), 0);
          expect(storedFiles(), isEmpty);
        });
      },
    );

    test('MEDIA_DOWNLOADER_TIMEOUT bounds waiting for the answer', () async {
      final app = await booted(env: {'MEDIA_DOWNLOADER_TIMEOUT': '1'});
      final release = Completer<void>();
      server.routes['/slow'] = (request) async {
        await release.future;
        await request.response.close();
      };
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        final watch = Stopwatch()..start();
        await expectLater(
          owner.addMediaFromUrl(url('/slow')),
          throwsA(
            isA<UnreachableUrl>().having(
              (e) => e.reason,
              'reason',
              'it took longer than 1 s',
            ),
          ),
        );
        expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      });
      release.complete();
    });

    test(
      'MEDIA_DOWNLOADER_TIMEOUT bounds the whole body; nothing is kept',
      () async {
        final app = await booted(env: {'MEDIA_DOWNLOADER_TIMEOUT': '1'});
        final release = Completer<void>();
        final photo = jpeg(16, 16);
        server.routes['/stall.jpg'] = (request) async {
          final socket = await request.response.detachSocket(
            writeHeaders: false,
          );
          socket
            ..add(rawHead(photo.length + 200000))
            ..add(photo)
            ..add(Uint8List(100000));
          await socket.flush();
          await release.future;
          socket.destroy();
        };
        await app.run(() async {
          final owner = await Photo.definition.query().create({'title': 'A'});
          final adder = await owner.addMediaFromUrl(url('/stall.jpg'));
          await expectLater(
            adder.toMediaCollection(),
            throwsA(
              isA<UnreachableUrl>().having(
                (e) => e.reason,
                'reason',
                'it took longer than 1 s',
              ),
            ),
          );
          expect(await Media.query().count(), 0);
          expect(storedFiles(), isEmpty);
        });
        release.complete();
      },
    );

    test('a file name with a disallowed extension is refused and the '
        'download closed', () async {
      final app = await booted();
      serve('/shell.php', utf8.encode('<?php echo 1;'));
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        final adder = await owner.addMediaFromUrl(url('/shell.php'));
        await expectLater(
          adder.toMediaCollection(),
          throwsA(isA<FileCannotBeAdded>()),
        );
        // The stream was closed with it: reading it again is refused.
        await expectLater(adder.toMediaCollection(), throwsA(anything));
      });
    });

    test('https is required unless MEDIA_DOWNLOADER_ALLOW_HTTP', () async {
      final app = await booted(env: {'MEDIA_DOWNLOADER_ALLOW_HTTP': 'false'});
      serve('/a.jpg', jpeg(8, 8));
      await app.run(() async {
        final owner = await Photo.definition.query().create({'title': 'A'});
        await expectLater(
          owner.addMediaFromUrl(url('/a.jpg')),
          throwsA(isA<InvalidUrl>()),
        );
      });
      expect(server.requests, isEmpty);
    });

    group('over TLS', () {
      TestCertificates? certificates;
      late TestServer secure;

      setUpAll(() async {
        final temp = Directory.systemTemp.createTempSync('daravel_tls_');
        certificates = await TestCertificates.make(temp);
        await deleteTempDirectory(temp);
      });

      setUp(() async {
        final made = certificates;
        if (made == null) {
          markTestSkipped('openssl is not on the PATH');
          return;
        }
        secure = await TestServer.start(
          context: SecurityContext()
            ..useCertificateChainBytes(made.chain)
            ..usePrivateKeyBytes(made.key),
        );
        ownPorts.add(secure.port);
        dns['wrong.test'] = ['127.0.0.1'];
      });

      tearDown(() async {
        if (certificates != null) {
          await secure.close();
        }
      });

      UrlDownloader trusting() => UrlDownloader(
        lookup: lookup,
        allowAddress: ownServers,
        context: SecurityContext(withTrustedRoots: false)
          ..setTrustedCertificatesBytes(certificates!.ca),
      );

      String secureUrl(String path, {String host = 'media.test'}) =>
          'https://$host:${secure.port}$path';

      test('checks the certificate for the host name over the vetted '
          'address', () async {
        if (certificates == null) {
          return;
        }
        final app = await booted(
          env: {'MEDIA_DOWNLOADER_ALLOW_HTTP': 'false'},
          downloader: trusting(),
        );
        final photo = jpeg(8, 8);
        secure.routes['/a.jpg'] = (request) async {
          request.response.add(photo);
          await request.response.close();
        };
        await app.run(() async {
          final owner = await Photo.definition.query().create({'title': 'A'});
          final media = await (await reached(
            owner.addMediaFromUrl(secureUrl('/a.jpg')),
          )).toMediaCollection();
          expect(await Storage.disk(media.disk).getBytes(media.path()), photo);
          expect(secure.requests.single.headers.host, 'media.test');

          // The same server, reached under a name its certificate does not
          // hold.
          await expectLater(
            owner.addMediaFromUrl(secureUrl('/a.jpg', host: 'wrong.test')),
            throwsA(
              isA<UnreachableUrl>().having(
                (e) => e.reason,
                'reason',
                'the TLS handshake failed',
              ),
            ),
          );
          expect(secure.requests, hasLength(1));
        });
      });

      test('a certificate not signed by a trusted root is refused', () async {
        if (certificates == null) {
          return;
        }
        final app = await booted(
          downloader: UrlDownloader(
            lookup: lookup,
            allowAddress: ownServers,
            context: SecurityContext(withTrustedRoots: false),
          ),
        );
        secure.routes['/a.jpg'] = (request) => request.response.close();
        await app.run(() async {
          final owner = await Photo.definition.query().create({'title': 'A'});
          await expectLater(
            owner.addMediaFromUrl(secureUrl('/a.jpg')),
            throwsA(
              isA<UnreachableUrl>().having(
                (e) => e.reason,
                'reason',
                'the TLS handshake failed',
              ),
            ),
          );
        });
        expect(secure.requests, isEmpty);
      });

      test('a TLS stream broken in the body cannot be reached, with no '
          'uncaught error', () async {
        if (certificates == null) {
          return;
        }
        final app = await booted(downloader: trusting());
        final body = Uint8List(300000);
        secure.routes['/big.bin'] = (request) async {
          request.response
            ..contentLength = body.length
            ..add(body);
          await request.response.close();
        };
        final relay = await Relay.start(secure.port, corruptAfter: 20000);
        ownPorts.add(relay.port);
        final uncaught = <Object>[];
        try {
          await app.run(() async {
            final owner = await Photo.definition.query().create({'title': 'A'});
            Object? failure;
            await runZonedGuarded(() async {
              try {
                await owner.addMediaFromUrl(
                  'https://media.test:${relay.port}/big.bin',
                );
              } on Object catch (error) {
                failure = error;
              }
            }, (error, _) => uncaught.add(error));
            await Future<void>.delayed(const Duration(milliseconds: 300));
            expect(failure, isA<UnreachableUrl>());
            expect(uncaught, isEmpty);
          });
        } finally {
          await relay.close();
        }
      });

      test('a download over TLS left unread is closed at '
          'MEDIA_DOWNLOADER_TIMEOUT', () async {
        if (certificates == null) {
          return;
        }
        final app = await booted(
          env: {'MEDIA_DOWNLOADER_TIMEOUT': '1'},
          downloader: trusting(),
        );
        final release = Completer<void>();
        secure.routes['/stall.bin'] = (request) async {
          request.response
            ..contentLength = 1000000
            ..add(Uint8List(100000));
          await request.response.flush();
          await release.future;
        };
        final relay = await Relay.start(secure.port);
        ownPorts.add(relay.port);
        try {
          await app.run(() async {
            final owner = await Photo.definition.query().create({'title': 'A'});
            // Never stored: only the time limit ends it.
            await reached(
              owner.addMediaFromUrl(
                'https://media.test:${relay.port}/stall.bin',
              ),
            );
          });
          await relay.clientClosed.timeout(const Duration(seconds: 3));
        } finally {
          release.complete();
          await relay.close();
        }
      });

      test('a redirect from https to http is refused unless http is '
          'allowed', () async {
        if (certificates == null) {
          return;
        }
        final app = await booted(
          env: {'MEDIA_DOWNLOADER_ALLOW_HTTP': 'false'},
          downloader: trusting(),
        );
        secure.routes['/go'] = (request) async {
          request.response
            ..statusCode = 302
            ..headers.set('location', url('/a.jpg'));
          await request.response.close();
        };
        serve('/a.jpg', jpeg(8, 8));
        await app.run(() async {
          final owner = await Photo.definition.query().create({'title': 'A'});
          await expectLater(
            owner.addMediaFromUrl(secureUrl('/go')),
            throwsA(
              isA<UnreachableUrl>().having(
                (e) => e.reason,
                'reason',
                'it redirects to a URL that is refused',
              ),
            ),
          );
        });
        expect(server.requests, isEmpty);
      });
    });
  });

  group('MediaLibraryConfig', () {
    test('reads the downloader settings', () {
      final defaults = MediaLibraryConfig.fromEnv(Env.fromMap({}));
      expect(defaults.downloaderAllowsHttp, isFalse);
      expect(defaults.downloaderConnectTimeout, const Duration(seconds: 10));
      expect(defaults.downloaderTimeout, const Duration(seconds: 30));
      final set = MediaLibraryConfig.fromEnv(
        Env.fromMap({
          'MEDIA_DOWNLOADER_ALLOW_HTTP': 'true',
          'MEDIA_DOWNLOADER_CONNECT_TIMEOUT': '3',
          'MEDIA_DOWNLOADER_TIMEOUT': '120',
        }),
      );
      expect(set.downloaderAllowsHttp, isTrue);
      expect(set.downloaderConnectTimeout, const Duration(seconds: 3));
      expect(set.downloaderTimeout, const Duration(seconds: 120));
      expect(
        () => MediaLibraryConfig.fromEnv(
          Env.fromMap({'MEDIA_DOWNLOADER_TIMEOUT': '0'}),
        ),
        throwsA(isA<ConfigException>()),
      );
      expect(set.toMap(), containsPair('downloader_timeout', 120));
    });
  });
}
