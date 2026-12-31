import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
// Daravel's HttpException is the HTTP error response; the one caught
// below is dart:io's (a connection closed under a request).
import 'package:daravel/daravel.dart' hide HttpException;

import 'signer.dart';
import 'xml.dart';

/// S3 refused a request. [code] is S3's (`NoSuchBucket`, `AccessDenied`,
/// `SignatureDoesNotMatch`, ...) when the response carried one.
final class S3Exception extends DaravelException {
  /// An S3 error with its status, code and request id.
  const S3Exception(
    super.message, {
    required this.status,
    this.code,
    this.requestId,
  });

  /// The HTTP status.
  final int status;

  /// The S3 error code (`NoSuchKey`...).
  final String? code;

  /// The request id, for support.
  final String? requestId;
}

/// What a `HEAD Object` tells about an object.
typedef S3ObjectInfo = ({int size, DateTime lastModified, String? etag});

/// The objects and common prefixes under a prefix (`ListObjectsV2`, every
/// page).
typedef S3Listing = ({List<String> keys, List<String> prefixes});

/// The S3 REST calls the disk is made of, over `dart:io` so bodies stay
/// binary and downloads stream. Keys are full object keys (no disk root).
final class S3Client {
  /// A client of a bucket at an endpoint, signing with SigV4.
  S3Client({
    required this.signer,
    required this.bucket,
    String? endpoint,
    this.pathStyle = false,
    this.timeout = const Duration(minutes: 5),
    this.retries = 3,
    this.retryDelay = const Duration(milliseconds: 100),
    HttpClient Function()? httpClient,
  }) : endpoint = _endpoint(
         endpoint ?? 'https://s3.${signer.region}.amazonaws.com',
       ),
       _httpClient = httpClient ?? HttpClient.new;

  /// Signs the requests.
  final SigV4Signer signer;

  /// The bucket.
  final String bucket;

  /// The S3 endpoint, without user info.
  final Uri endpoint;

  /// `endpoint/bucket/key` rather than `bucket.endpoint/key`.
  final bool pathStyle;

  /// How long a request may take to send its body and get its response
  /// headers, and then how long its body may go quiet while read. A
  /// request that times out is aborted, so its socket is not left waiting
  /// for an answer nobody reads.
  final Duration timeout;

  /// How many more times a call is sent when the connection failed or S3
  /// answered 500, 502, 503 (`SlowDown`) or 504, as the AWS SDKs do, or 408
  /// or 429, as Google Cloud Storage and Cloudflare R2 say it: the wait is
  /// [retryDelay] doubled each time with jitter, capped at 20 s.
  /// Every call carries its whole body in memory, so a resend is exact,
  /// and every S3 call here is idempotent.
  final int retries;

  /// The wait before a retry.
  final Duration retryDelay;

  final HttpClient Function() _httpClient;
  HttpClient? _client;

  static final Random _random = Random.secure();

  /// The wait before retry number [attempt] (from 0): equal jitter on an
  /// exponential base.
  Duration backoff(int attempt) {
    const cap = Duration(seconds: 20);
    // Past 2^30 the base is above the cap anyway; shifting further would
    // overflow into a negative wait.
    final base =
        retryDelay.inMicroseconds * (1 << (attempt < 30 ? attempt : 30));
    final capped = base < cap.inMicroseconds ? base : cap.inMicroseconds;
    final half = capped ~/ 2;
    return Duration(microseconds: half + _random.nextInt(half + 1));
  }

  static bool _retryable(int status) =>
      const {408, 429, 500, 502, 503, 504}.contains(status);

  /// The URL of [key] (empty for the bucket), with [query] in canonical
  /// order.
  Uri uri(String key, [Map<String, String> query = const {}]) {
    final encoded = awsUriEncode(key, keepSlash: true);
    final base = endpoint.path.endsWith('/')
        ? endpoint.path.substring(0, endpoint.path.length - 1)
        : endpoint.path;
    final String authority;
    final String path;
    if (pathStyle) {
      authority = endpoint.authority;
      path = key.isEmpty ? '$base/$bucket' : '$base/$bucket/$encoded';
    } else {
      authority = '$bucket.${endpoint.authority}';
      path = '$base/$encoded';
    }
    final canonical = SigV4Signer.canonicalQuery({
      for (final MapEntry(:key, :value) in query.entries) key: [value],
    });
    return Uri.parse(
      '${endpoint.scheme}://$authority$path'
      '${canonical.isEmpty ? '' : '?$canonical'}',
    );
  }

  /// Sends a signed request and returns the response unread, so its body
  /// can stream. Fails with [S3Exception] unless the status is in [accept].
  Future<HttpClientResponse> open(
    String method,
    String key, {
    Map<String, String> query = const {},
    Map<String, String> headers = const {},
    List<int> body = const [],
    Set<int> accept = const {200},
  }) async {
    final target = uri(key, query);
    final signed = signer.sign(
      method: method,
      uri: target,
      now: DateTime.now(),
      headers: headers,
      payload: body.isEmpty ? emptyPayloadHash : payloadHash(body),
    );
    final client = _client ??= _httpClient()
      ..autoUncompress = false
      ..connectionTimeout = const Duration(seconds: 30)
      ..idleTimeout = const Duration(seconds: 15);
    HttpClientResponse response;
    // Whether any attempt got a request from openUrl: from then on the
    // call may have reached S3, whatever a later attempt does.
    var opened = false;
    // Whether S3 may have carried out an attempt before the last one.
    var answerLost = false;
    for (var attempt = 0; ; attempt++) {
      HttpClientRequest? request;
      final opening = client.openUrl(method, target);
      try {
        request = await opening.timeout(timeout);
        opened = true;
        // A signature is for one address, so what a redirect leads to is not
        // the object: a page to log in at was the content of the file.
        request.followRedirects = false;
        for (final MapEntry(:key, :value) in signed.entries) {
          if (key != 'host') {
            request.headers.set(key, value, preserveHeaderCase: true);
          }
        }
        request.contentLength = body.length;
        if (body.isNotEmpty) {
          request.add(body);
        }
        response = await request.close().timeout(timeout);
      } on TimeoutException {
        // Future.timeout does not cancel the request: without the abort
        // the answer would arrive to nobody and the socket stay out of the
        // pool for as long as the peer kept it.
        if (request == null) {
          // openUrl itself was late (a stalled handshake): the request it
          // yields afterwards is aborted too, or it would hold its socket.
          opening.then((late) => late.abort()).ignore();
        } else {
          request.abort();
        }
        throw ConnectionException(
          'S3 $method ${_shown(target)} timed out after ${_duration(timeout)}.',
          isTimeout: true,
          method: method,
          mayHaveBeenSent: opened,
        );
      } on SocketException catch (error) {
        if (attempt < retries) {
          answerLost |= request != null;
          await Future<void>.delayed(backoff(attempt));
          continue;
        }
        throw ConnectionException(
          'Could not reach ${_shown(target)}: ${error.message}',
          method: method,
          mayHaveBeenSent: opened,
        );
      } on OSError catch (error) {
        // As `dart:io` tells of a connection that is reset the moment it is
        // made: no SocketException.
        if (attempt < retries) {
          answerLost |= request != null;
          await Future<void>.delayed(backoff(attempt));
          continue;
        }
        throw ConnectionException(
          'Could not reach ${_shown(target)}: ${error.message}',
          method: method,
          mayHaveBeenSent: opened,
        );
      } on HttpException catch (error) {
        // A connection closed or reset before any response: nothing was
        // processed, so the call is sent again. Other HttpExceptions (a
        // bad header value, a body longer than its length) are the
        // caller's and fail at once.
        final message = error.message.toLowerCase();
        final dropped = message.contains('closed') || message.contains('reset');
        if (dropped && attempt < retries) {
          answerLost |= request != null;
          await Future<void>.delayed(backoff(attempt));
          continue;
        }
        throw ConnectionException(
          'HTTP error for ${_shown(target)}: ${error.message}',
          method: method,
          mayHaveBeenSent: opened,
        );
      } on IOException catch (error) {
        // TLS: HandshakeException, CertificateException.
        throw ConnectionException(
          'Could not reach ${_shown(target)}: $error',
          method: method,
          mayHaveBeenSent: opened,
        );
      }
      if (attempt < retries &&
          !accept.contains(response.statusCode) &&
          _retryable(response.statusCode)) {
        // S3 asks for exactly this on 503 SlowDown and 500 InternalError.
        // 502 and 504 are a gateway's: what S3 answered is lost.
        answerLost |= const {502, 504}.contains(response.statusCode);
        try {
          await _drain(response, target, method);
        } on ConnectionException {
          // Read for the sake of the connection only: the next has its own.
        }
        await Future<void>.delayed(backoff(attempt));
        continue;
      }
      break;
    }
    if (!accept.contains(response.statusCode)) {
      // Reading (or draining) the body returns the connection to the pool.
      final text = method == 'HEAD'
          ? await _drain(response, target, method)
          : await _readText(response, target, method);
      throw S3Exception(
        'S3 $method ${key.isEmpty ? bucket : key}: '
        '${xmlValue(text, 'Message') ?? xmlValue(text, 'Code') ?? 'HTTP ${response.statusCode}'}',
        status: response.statusCode,
        code: xmlValue(text, 'Code'),
        requestId:
            xmlValue(text, 'RequestId') ??
            response.headers.value('x-amz-request-id'),
      );
    }
    _answerLost[response] = answerLost;
    return response;
  }

  /// Of a response: whether the call was sent before, and the answer to that
  /// was lost.
  static final Expando<bool> _answerLost = Expando();

  /// [open], with the whole body read.
  Future<({HttpClientResponse response, Uint8List body})> send(
    String method,
    String key, {
    Map<String, String> query = const {},
    Map<String, String> headers = const {},
    List<int> body = const [],
    Set<int> accept = const {200},
  }) async {
    final response = await open(
      method,
      key,
      query: query,
      headers: headers,
      body: body,
      accept: accept,
    );
    final builder = BytesBuilder(copy: false);
    await readBody(response, builder.add, uri(key, query), method: method);
    return (response: response, body: builder.takeBytes());
  }

  /// [response]'s body, failing with [ConnectionException] when it goes
  /// quiet for [timeout] (a half-open connection would otherwise hold the
  /// handler, and the socket, for ever) or is cut off. Either ends the
  /// stream, for a listener that goes on after an error too. Cancelling a
  /// response body's subscription destroys its socket, so an error here
  /// never returns the connection to the pool. The exception carries
  /// [method], the request's, and `mayHaveBeenSent`: an answer came.
  Stream<List<int>> bodyStream(
    HttpClientResponse response,
    Uri target, {
    String method = 'GET',
  }) => response
      .timeout(
        timeout,
        onTimeout: (sink) => sink
          ..addError(
            ConnectionException(
              'S3 response body from ${_shown(target)} went quiet for '
              '${_duration(timeout)}.',
              isTimeout: true,
              method: method,
              mayHaveBeenSent: true,
            ),
          )
          ..close(),
      )
      .handleError(
        (Object error) => throw ConnectionException(
          'S3 response body from ${_shown(target)} was cut off: '
          '${(error as HttpException).message}',
          method: method,
          mayHaveBeenSent: true,
        ),
        test: (error) => error is HttpException,
      );

  /// Reads [response]'s body through [onChunk] (see [bodyStream]).
  Future<void> readBody(
    HttpClientResponse response,
    void Function(List<int> chunk) onChunk,
    Uri target, {
    String method = 'GET',
  }) => bodyStream(response, target, method: method).forEach(onChunk);

  Future<String> _drain(
    HttpClientResponse response,
    Uri target,
    String method,
  ) async {
    await readBody(response, (_) {}, target, method: method);
    return '';
  }

  Future<String> _readText(
    HttpClientResponse response,
    Uri target,
    String method,
  ) async {
    final builder = BytesBuilder(copy: false);
    await readBody(response, builder.add, target, method: method);
    return _text(builder.takeBytes(), allowMalformed: true);
  }

  /// The XML of an answer, its names without their prefixes. `dart:io` offers
  /// gzip with every request, and some
  /// servers (MinIO) then compress what they say themselves; XML never starts
  /// with these two bytes. Only here, and not by asking for no compression:
  /// an object that is gzip itself has to come back as it is stored.
  static String _text(List<int> body, {bool allowMalformed = false}) =>
      xmlWithoutPrefixes(
        utf8.decode(
          body.length > 2 && body[0] == 0x1f && body[1] == 0x8b
              ? gzip.decode(body)
              : body,
          allowMalformed: allowMalformed,
        ),
      );

  /// Fails unless [xml], the body of a 200, is a [root] to its end: S3 can
  /// fail after it has sent the 200, and then says `<Error>` in the body; and
  /// what a cut off answer lacks, or the page of a proxy, would pass for
  /// success.
  static void _ensureWhole(String xml, String root, String what) {
    final found = xmlRoot(xml);
    if (found?.name == 'Error') {
      throw _failed(what, xml);
    }
    if (found?.name != root || !found!.isWhole) {
      throw S3Exception('S3 $what: the answer is no whole $root.', status: 200);
    }
  }

  static S3Exception _failed(
    String what,
    String error, {
    int status = 200,
    String? requestId,
  }) => S3Exception(
    'S3 $what: ${xmlValue(error, 'Message') ?? xmlValue(error, 'Code') ?? 'HTTP $status'}',
    status: status,
    code: xmlValue(error, 'Code'),
    requestId: xmlValue(error, 'RequestId') ?? requestId,
  );

  /// Uploads an object.
  Future<void> putObject(
    String key,
    List<int> bytes, {
    Map<String, String> headers = const {},
  }) => send('PUT', key, headers: headers, body: bytes);

  /// The object's body as it downloads; `null` when there is no [key].
  Future<HttpClientResponse?> getObject(String key) async {
    final response = await open('GET', key, accept: const {200, 404});
    if (response.statusCode == 404) {
      final text = await _readText(response, uri(key), 'GET');
      final code = xmlValue(text, 'Code');
      if (code != null && code != 'NoSuchKey') {
        throw S3Exception(
          'S3 GET $key: ${xmlValue(text, 'Message') ?? code}',
          status: 404,
          code: code,
          requestId:
              xmlValue(text, 'RequestId') ??
              response.headers.value('x-amz-request-id'),
        );
      }
      return null;
    }
    return response;
  }

  /// `null` when there is no [key].
  Future<S3ObjectInfo?> headObject(String key) async {
    final response = await open('HEAD', key, accept: const {200, 404});
    await response.drain<void>();
    if (response.statusCode == 404) {
      return null;
    }
    final modified = response.headers.value('last-modified');
    return (
      size: response.contentLength < 0 ? 0 : response.contentLength,
      lastModified: modified == null
          ? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true)
          : HttpDate.parse(modified),
      etag: response.headers.value('etag'),
    );
  }

  /// Server-side copy (`x-amz-copy-source`), up to 5 GB.
  Future<void> copyObject(
    String from,
    String to, {
    Map<String, String> headers = const {},
  }) async {
    final result = await send(
      'PUT',
      to,
      headers: {
        ...headers,
        'x-amz-copy-source': '/$bucket/${awsUriEncode(from, keepSlash: true)}',
      },
    );
    // A move deletes the source next, so the answer has to name the copy.
    final what = 'copy $from → $to';
    final xml = _text(result.body, allowMalformed: true);
    _ensureWhole(xml, 'CopyObjectResult', what);
    if (xml.contains(RegExp(r'<Error[\s/>]'))) {
      throw _failed(what, xml);
    }
    if (!_namesCopy(xml)) {
      throw S3Exception('S3 $what: the answer has no ETag.', status: 200);
    }
  }

  /// Whether [xml] is one `<CopyObjectResult>`, each element closed in its
  /// turn, with an `<ETag>` as its own child that says something.
  static bool _namesCopy(String xml) {
    final open = <String>[];
    var isNamed = false;
    var from = 0;
    for (final tag in _tag.allMatches(xml)) {
      final name = tag.group(2);
      if (name == null) {
        // A comment or CDATA, whatever is written in it.
        continue;
      }
      if (tag.group(1) == '/') {
        if (open.isEmpty || open.removeLast() != name) {
          return false;
        }
        if (name == 'ETag' && open.length == 1) {
          final text = xml.substring(from, tag.start);
          isNamed |=
              !text.contains('<') &&
              xmlUnescape(text).replaceAll('"', '').trim().isNotEmpty;
        }
      } else if (!tag.group(0)!.endsWith('/>')) {
        open.add(name);
        from = tag.end;
      }
    }
    return isNamed && open.isEmpty;
  }

  /// A comment, CDATA (one without an end goes on to that of the answer), or
  /// a tag.
  static final RegExp _tag = RegExp(
    r'<!--.*?(?:-->|$)|<!\[CDATA\[.*?(?:\]\]>|$)|<(/?)([\w.-]+)(?:[\s/][^<>]*)?>',
    dotAll: true,
  );

  /// Deletes one object (S3 answers 204 whether it existed or not).
  Future<void> deleteObject(String key) =>
      send('DELETE', key, accept: const {200, 204});

  /// Deletes [keys] with `DeleteObjects`, a thousand per request; returns
  /// the keys S3 reported errors for.
  Future<List<String>> deleteObjects(List<String> keys) async {
    final failed = <String>[];
    for (var start = 0; start < keys.length; start += 1000) {
      final batch = keys.sublist(
        start,
        start + 1000 > keys.length ? keys.length : start + 1000,
      );
      final body = utf8.encode(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<Delete xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
        '<Quiet>true</Quiet>'
        '${batch.map((key) => '<Object><Key>${xmlEscape(key)}</Key></Object>').join()}'
        '</Delete>',
      );
      final result = await send(
        'POST',
        '',
        query: const {'delete': ''},
        headers: {
          'content-type': 'application/xml',
          'content-md5': base64.encode(md5.convert(body).bytes),
        },
        body: body,
      );
      final xml = _text(result.body);
      // Quiet: some servers say nothing at all when every key is gone.
      if (xml.trim().isNotEmpty) {
        _ensureWhole(xml, 'DeleteResult', 'delete');
      }
      for (final error in xmlBlocks(xml, 'Error')) {
        final key = xmlValue(error, 'Key');
        if (key == null) {
          // Not of one object: of the whole call.
          throw _failed('delete', error);
        }
        failed.add(key);
      }
    }
    return failed;
  }

  /// Every key under [prefix] (and, with a [delimiter], the common
  /// prefixes directly below it), following continuation tokens. An answer
  /// that is no listing, or that goes on without saying where, is an
  /// [S3Exception]: never a listing that lacks something.
  Future<S3Listing> listObjects(String prefix, {String? delimiter}) async {
    final keys = <String>[];
    final prefixes = <String>[];
    String? token;
    final seen = <String>{};
    while (true) {
      final result = await send(
        'GET',
        '',
        query: {
          'list-type': '2',
          'prefix': prefix,
          'delimiter': ?delimiter,
          'continuation-token': ?token,
        },
      );
      final xml = _text(result.body);
      _ensureWhole(xml, 'ListBucketResult', 'listing of $bucket');
      for (final block in xmlBlocks(xml, 'Contents')) {
        if (xmlValue(block, 'Key') case final String key) {
          keys.add(key);
        }
      }
      for (final block in xmlBlocks(xml, 'CommonPrefixes')) {
        if (xmlValue(block, 'Prefix') case final String common) {
          prefixes.add(common);
        }
      }
      if (xmlValue(xml, 'IsTruncated') != 'true') {
        break;
      }
      final next = xmlValue(xml, 'NextContinuationToken');
      if (next == null || !seen.add(next)) {
        // What is there would pass for all there is.
        throw S3Exception(
          'S3 listing of $bucket: it goes on, without a new '
          'NextContinuationToken (is the server one of ListObjectsV2?).',
          status: result.response.statusCode,
        );
      }
      token = next;
    }
    return (keys: keys, prefixes: prefixes);
  }

  /// Starts a multipart upload and returns its id.
  Future<String> createMultipartUpload(
    String key, {
    Map<String, String> headers = const {},
  }) async {
    final result = await send(
      'POST',
      key,
      query: const {'uploads': ''},
      headers: headers,
    );
    final id = xmlValue(_text(result.body), 'UploadId');
    if (id == null) {
      throw S3Exception(
        'S3 multipart upload of $key: no UploadId in the response.',
        status: result.response.statusCode,
      );
    }
    return id;
  }

  /// Uploads part [number] (from 1) and returns its ETag.
  Future<String> uploadPart(
    String key,
    String uploadId,
    int number,
    List<int> bytes,
  ) async {
    final result = await send(
      'PUT',
      key,
      query: {'partNumber': '$number', 'uploadId': uploadId},
      body: bytes,
    );
    final etag = result.response.headers.value('etag');
    if (etag == null) {
      throw S3Exception(
        'S3 multipart upload of $key: part $number has no ETag.',
        status: result.response.statusCode,
      );
    }
    return etag;
  }

  /// Completes a multipart upload from its parts.
  Future<void> completeMultipartUpload(
    String key,
    String uploadId,
    List<String> etags,
  ) async {
    final body = utf8.encode(
      '<CompleteMultipartUpload xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
      '${[for (var i = 0; i < etags.length; i++) '<Part><PartNumber>${i + 1}</PartNumber><ETag>${xmlEscape(etags[i])}</ETag></Part>'].join()}'
      '</CompleteMultipartUpload>',
    );
    final (:response, body: answer) = await send(
      'POST',
      key,
      query: {'uploadId': uploadId},
      headers: const {'content-type': 'application/xml'},
      body: body,
      accept: const {200, 404},
    );
    final xml = _text(answer, allowMalformed: true);
    // Also what a server says of an upload that is complete: the answer to
    // the first of two of these calls was lost, and the object is there. To
    // the first call it means what it says, whatever object is there.
    if ((_answerLost[response] ?? false) &&
        xmlRoot(xml) == (name: 'Error', isWhole: true) &&
        xmlValue(xml, 'Code') == 'NoSuchUpload' &&
        await _isMadeOf(key, etags)) {
      return;
    }
    if (response.statusCode != 200) {
      throw _failed(
        'multipart upload of $key',
        xml,
        status: response.statusCode,
        requestId: response.headers.value('x-amz-request-id'),
      );
    }
    _ensureWhole(
      xml,
      'CompleteMultipartUploadResult',
      'multipart upload of $key',
    );
  }

  /// Whether the object [key] is the one of the parts [etags]: S3 gives it the
  /// MD5 of their MD5s and their number. No when a part has no MD5 for an ETag
  /// (KMS), or when nobody can say.
  Future<bool> _isMadeOf(String key, List<String> etags) async {
    final parts = [for (final etag in etags) etag.replaceAll('"', '')];
    if (!parts.every(RegExp(r'^[0-9a-fA-F]{32}$').hasMatch)) {
      return false;
    }
    final whole = md5.convert([
      for (final part in parts)
        for (var i = 0; i < 32; i += 2)
          int.parse(part.substring(i, i + 2), radix: 16),
    ]);
    try {
      final etag = (await headObject(key))?.etag;
      return etag?.replaceAll('"', '').toLowerCase() ==
          '$whole-${parts.length}';
    } on Exception {
      return false;
    }
  }

  /// Abandons a multipart upload.
  Future<void> abortMultipartUpload(String key, String uploadId) => send(
    'DELETE',
    key,
    query: {'uploadId': uploadId},
    accept: const {200, 204, 404},
  );

  /// Closes pooled connections.
  void close() {
    _client?.close(force: true);
    _client = null;
  }
}

/// The endpoint URL parsed, with malformed values reported through the
/// shared URL redactor. User info is left out: requests are signed, so S3
/// never got it, and the URLs made from the endpoint are given to clients.
Uri _endpoint(String url) {
  try {
    final endpoint = Uri.parse(url);
    return endpoint.userInfo.isEmpty
        ? endpoint
        : endpoint.replace(userInfo: '');
  } on FormatException {
    throw ConfigException('Malformed S3 endpoint: "${redactUrl(url)}".');
  }
}

/// [target] as an error message shows it: the values of sensitive query
/// parameters (`X-Amz-Security-Token`, `X-Amz-Signature`, `token`, ...)
/// masked.
String _shown(Uri target) => redactUrl('$target');

/// [duration] for a message: milliseconds below a second, seconds
/// otherwise.
String _duration(Duration duration) => duration < const Duration(seconds: 1)
    ? '${duration.inMilliseconds}ms'
    : '${duration.inSeconds}s';
