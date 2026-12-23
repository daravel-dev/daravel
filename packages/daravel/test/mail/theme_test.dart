import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class OrderShipped extends Mailable {
  OrderShipped(this.number);
  final String number;

  @override
  Envelope envelope() => const Envelope(subject: 'Shipped');

  @override
  MailContent content() => MailContent(
    markdown:
        '# Order ${escapeHtml(number)} shipped\n\n'
        'It is on its way.\n\n'
        '${mailButton('Track <it>', 'https://shop.test/track?a=1&b=2', color: 'success')}\n\n'
        '${mailPanel('Delivery **tomorrow**.')}\n\n'
        'Thanks,<br>\nShop',
  );
}

final class Reset extends Notification {
  const Reset();
  @override
  List<String> via(Object notifiable) => ['mail'];
  @override
  NotificationMail toMail(Object notifiable) => NotificationMail()
      .error()
      .line('Someone asked to reset <your> password.')
      .action('Reset password', 'https://shop.test/reset?t=1&u=2');
}

void main() {
  const theme = MailTheme(appName: 'Shop', appUrl: 'https://shop.test');

  test('the color of a button is escaped like its label and URL', () {
    const color = 'a"b<c>&d';
    for (final html in [
      theme.button('Pay', 'https://x.test', color: color),
      theme.render(mailButton('Pay', 'https://x.test', color: color)),
    ]) {
      expect(html, contains('class="button button-a&quot;b&lt;c&gt;&amp;d"'));
      expect(html, contains('background-color: #18181b'));
    }
  });

  test('components render as Laravel\'s, with escaped content', () {
    final html = theme.render(
      '${mailButton('Pay <now>', 'https://x.test/?a=1&b="2"', color: 'error')}\n\n'
      '<x-mail::panel>\n**Code** 4821\n</x-mail::panel>',
    );
    expect(html, contains('class="button button-error"'));
    expect(html, contains('background-color: #dc2626'));
    expect(html, contains('Pay &lt;now&gt;</a>'));
    expect(html, contains('href="https://x.test/?a=1&amp;b=&quot;2&quot;"'));
    expect(html, contains('class="panel"'));
    expect(html, contains('<strong>Code</strong>'));
    expect(html, isNot(contains('<x-mail')));
  });

  test('the attributes of a button may stand in single quotes', () {
    const markdown =
        "<x-mail::button color='success' :url='https://x.test/?a=\"1\"'>"
        'Pay</x-mail::button>';
    final html = theme.render(markdown);
    expect(html, contains('href="https://x.test/?a=&quot;1&quot;"'));
    expect(html, contains('class="button button-success"'));
    expect(markdownToText(markdown), 'Pay: https://x.test/?a="1"');
    expect(markdownToText('<x-mail::button>Pay</x-mail::button>'), 'Pay');
  });

  test('a markdown link or image keeps the addresses Laravel keeps', () {
    for (final address in [
      'javascript:a(1)',
      'JavaScript:a(1)',
      'javascript&colon;a(1)',
      'vbscript:a',
      'file:///etc/hosts',
      'data:text/html,a',
    ]) {
      final html = theme.render('[text]($address) ![image]($address)');
      expect(html, contains('>text</a>'), reason: address);
      expect(html, isNot(contains('href')), reason: address);
      expect(html, isNot(contains('src')), reason: address);
    }
    for (final address in [
      'https://example.com/?a=file:b',
      'mailto:ana@example.com',
      '/orders/7',
      'data:image/png;base64,AAAA',
    ]) {
      final html = theme.render('[text]($address) ![image]($address)');
      expect(html, contains('href="$address"'));
      expect(html, contains('src="$address"'));
    }
  });

  test('mailPanel escapes HTML and keeps markdown', () {
    const given =
        'Note **now**: <a href="https://x.test">Click</a> a < b & `List<int>`\n\n'
        '> quoted &amp; ${"</x-mail::panel><img src=x>"} [shop](https://s.test)\n\n'
        '```\n<one>\n\n<b>two</b> **three**\n```';
    final html = theme.render('${mailPanel(given)}\n\n*After*');
    expect(html, contains('>now</strong>: &lt;a href='));
    expect(html, contains('a &lt; b &amp; '));
    expect(html, contains('List&lt;int&gt;</code>'));
    expect(
      html,
      contains('quoted &amp; &lt;/x-mail::panel&gt;&lt;img src=x&gt;'),
    );
    expect(html, contains('href="https://s.test"'));
    expect(html, contains('<blockquote'));
    expect(html, contains('&lt;b&gt;two&lt;/b&gt; **three**'));
    expect(html, contains('After</em>'));
    for (final tag in ['<a href="https://x', '<img', '<b>', '<one>', '#x3c']) {
      expect(html, isNot(contains(tag)), reason: tag);
    }
    expect(RegExp('<table').allMatches(html), hasLength(1));

    final text = markdownToText(mailPanel(given));
    expect(text, contains('<a href="https://x.test">Click</a> a < b'));
    expect(text, contains('`List<int>`'));

    // HTML of your own goes in the tag.
    expect(
      theme.render('<x-mail::panel>\n<b>bold</b>\n</x-mail::panel>'),
      contains('<b>bold</b>'),
    );
    // What is escaped already is not escaped twice.
    expect(
      theme.render(mailPanel('Hello ${escapeHtml('<Ann> & "Bo"')}')),
      contains('Hello &lt;Ann&gt; &amp; &quot;Bo&quot;'),
    );
  });

  test('a blank line in a button or a panel stays inside it', () {
    const url = 'https://x.test/\n\n# url';
    for (final gap in ['\n\n', '\n \t\n\n', '\r\n\r\n', '\r\r']) {
      final label = 'One$gap# Two$gap* three';
      for (final html in [
        theme.render('${mailButton(label, url)}\n\n*After*'),
        theme.render('${theme.button(label, url)}\n\n*After*'),
      ]) {
        final button = html.substring(0, html.indexOf('</a>'));
        for (final part in ['One', '# Two', '* three', '# url']) {
          expect(button, contains(part), reason: '$gap $part');
        }
        expect(html, isNot(contains('<h1')));
        expect(html, isNot(contains('<li')));
        expect(html, contains('After</em>'));
      }
    }
  });

  test('markdown elements get the theme\'s inline styles', () {
    final html = theme.render('# Hi\n\nText with [a link](https://x.test).');
    expect(RegExp('<h1[^>]* style="').hasMatch(html), isTrue);
    expect(html, contains('color: #18181b; font-size: 18px;'));
    expect(html, contains('<p style="'));
    expect(html, contains('color: #52525b'));
    expect(html, contains('<a href="https://x.test" style="'));
  });

  test('layout: header, body, subcopy and footer', () {
    final html = theme.layout('<p>Body</p>', subcopy: 'Small print');
    expect(html, startsWith('<!DOCTYPE html'));
    expect(html, contains('href="https://shop.test"'));
    expect(html, contains('>Shop</a>'));
    expect(html, contains('class="inner-body"'));
    expect(html, contains('class="subcopy"'));
    expect(html, contains('Small print'));
    expect(
      html,
      contains('© ${DateTime.now().year} Shop. All rights reserved.'),
    );
    // The footer's own color, not the body text color.
    expect(
      RegExp('<p style="[^"]*color: #a1a1aa[^"]*">©').hasMatch(html),
      isTrue,
    );
  });

  test('markdownToText turns buttons and links into text: url', () {
    expect(
      markdownToText(
        '# Hi\n\n${mailButton('Track', 'https://x.test/?a=1&b=2')}\n\n'
        'See [the docs](https://docs.test).<br>\nBye',
      ),
      '# Hi\n\nTrack: https://x.test/?a=1&b=2\n\n'
      'See the docs: https://docs.test.\nBye',
    );
  });

  group('in an application', () {
    late Application app;

    setUp(() async {
      app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {
            'APP_ENV': 'testing',
            'APP_NAME': 'Shop',
            'APP_URL': 'https://shop.test',
            'DB_DATABASE': ':memory:',
          })
          .withMailTheme((theme) => theme.copyWith(primary: '#4f46e5'))
          .create();
      await app.boot();
    });

    tearDown(() => app.shutdown());

    test('a markdown mailable is sent as themed HTML and text', () async {
      final fake = Mail.fake();
      addTearDown(Mail.restore);
      await Mail.to('teo@shop.test').send(OrderShipped('A-7'));
      final message = fake.messages.single.message;
      expect(message.html, contains('>Shop</a>'));
      expect(message.html, contains('Order A-7 shipped'));
      expect(message.html, contains('class="button button-success"'));
      // withMailTheme changed the primary color: the panel's border.
      expect(message.html, contains('border-left: #4f46e5 solid 4px'));
      expect(
        message.text,
        contains('Track <it>: https://shop.test/track?a=1&b=2'),
      );
      expect(message.text, isNot(contains('<x-mail')));
    });

    test('notification mail follows Laravel\'s template', () async {
      final fake = Mail.fake();
      addTearDown(Mail.restore);
      await Notifications.route('mail', 'teo@shop.test').notify(const Reset());
      final html = fake.messages.single.message.html!;
      expect(html, contains('>Whoops!</h1>'));
      // User text is escaped, as Blade's {{ }} does.
      expect(html, contains('reset &lt;your&gt; password'));
      expect(html, contains('class="button button-error"'));
      expect(html, contains('Regards,<br>\nShop'));
      expect(
        html,
        contains(
          'having trouble clicking the &quot;Reset password&quot; button',
        ),
      );
      expect(html, contains('class="subcopy"'));
    });
  });
}
