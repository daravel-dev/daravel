import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `Response.pdf` (#346): a PDF made on the server, shown by the browser
/// or downloaded, under a name `contentDisposition` writes.
void main() {
  final pdf = utf8.encode('%PDF-1.7\n%%EOF\n');

  test('shown inline by default, as application/pdf, the bytes as they '
      'are', () async {
    final response = Response.pdf(pdf, filename: 'minutes.pdf');
    expect(response.status, 200);
    expect(response.headers.first('content-type'), 'application/pdf');
    expect(
      response.headers.first('content-disposition'),
      'inline; filename="minutes.pdf"',
    );
    expect(await response.bodyBytes(), pdf);
    expect(
      identical((response.body as BytesBody).bytes, pdf),
      isTrue,
      reason: 'no copy',
    );
  });

  test('inline: false downloads it', () {
    final response = Response.pdf(pdf, filename: 'card.pdf', inline: false);
    expect(
      response.headers.first('content-disposition'),
      'attachment; filename="card.pdf"',
    );
  });

  test('without a name: no disposition inline, a bare attachment '
      'otherwise', () {
    expect(Response.pdf(pdf).headers.first('content-disposition'), isNull);
    expect(
      Response.pdf(pdf, inline: false).headers.first('content-disposition'),
      'attachment',
    );
  });

  test('a non-ASCII name is carried; a name with a path is refused', () {
    expect(
      Response.pdf(
        pdf,
        filename: 'berita acara é.pdf',
      ).headers.first('content-disposition'),
      contains("filename*=UTF-8''berita%20acara%20%C3%A9.pdf"),
    );
    expect(
      () => Response.pdf(pdf, filename: '../minutes.pdf'),
      throwsArgumentError,
    );
  });

  test('an empty name and a line break are refused; a quote and a % are '
      'escaped', () {
    expect(() => Response.pdf(pdf, filename: ''), throwsArgumentError);
    expect(
      () => Response.pdf(pdf, filename: 'a\r\nSet-Cookie: x=1.pdf'),
      throwsArgumentError,
    );
    final quoted = Response.pdf(
      pdf,
      filename: 'say "hi" 100%.pdf',
    ).headers.first('content-disposition')!;
    expect(quoted, startsWith(r'inline; filename="say \"hi\" 100_.pdf"'));
    expect(quoted, contains("filename*=UTF-8''say%20%22hi%22%20100%25.pdf"));
  });

  test('status and headers are kept; a given disposition wins', () {
    final response = Response.pdf(
      pdf,
      filename: 'a.pdf',
      status: 201,
      headers: {
        'cache-control': 'no-store',
        'content-disposition': 'attachment; filename="b.pdf"',
      },
    );
    expect(response.status, 201);
    expect(response.headers.first('cache-control'), 'no-store');
    expect(
      response.headers.first('content-disposition'),
      'attachment; filename="b.pdf"',
    );
  });
}
