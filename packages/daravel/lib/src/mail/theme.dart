import 'package:markdown/markdown.dart' as md;

import '../foundation/html_escape.dart';
import 'one_pass.dart';

/// The look of markdown mail and notification mail: Laravel 12's default
/// mail theme (`resources/views/vendor/mail/html/themes/default.css`), with
/// its styles inlined into every element, as Laravel does before sending,
/// since many mail clients ignore `<style>`.
///
/// ```dart
/// Application.configure(basePath: '.')
///     .withMailTheme(
///       (theme) => theme.copyWith(primary: '#4f46e5', logoUrl: 'https://…'),
///     )
/// ```
final class MailTheme {
  /// The colors of rendered mail; the defaults follow Laravel's mail theme.
  const MailTheme({
    required this.appName,
    this.appUrl = 'http://localhost',
    this.logoUrl,
    this.primary = '#18181b',
    this.success = '#16a34a',
    this.error = '#dc2626',
    this.text = '#52525b',
    this.heading = '#18181b',
    this.background = '#fafafa',
    this.surface = '#ffffff',
    this.border = '#e4e4e7',
    this.muted = '#a1a1aa',
    this.footer,
  });

  /// Shown in the header and the footer (`APP_NAME`).
  final String appName;

  /// The header links here (`APP_URL`).
  final String appUrl;

  /// An image in the header instead of [appName].
  final String? logoUrl;

  /// Button colors by level, as `<x-mail::button :color>`.
  final String primary;

  /// The success button color.
  final String success;

  /// The error button color.
  final String error;

  /// The body text color.
  final String text;

  /// The heading color.
  final String heading;

  /// Around the message, and the panel background.
  final String background;

  /// The message itself.
  final String surface;

  /// The border color.
  final String border;

  /// The footer.
  final String muted;

  /// Footer markdown; `© <year> <app>. All rights reserved.` by default.
  final String? footer;

  /// A copy with the given colors changed.
  MailTheme copyWith({
    String? appName,
    String? appUrl,
    String? logoUrl,
    String? primary,
    String? success,
    String? error,
    String? text,
    String? heading,
    String? background,
    String? surface,
    String? border,
    String? muted,
    String? footer,
  }) => MailTheme(
    appName: appName ?? this.appName,
    appUrl: appUrl ?? this.appUrl,
    logoUrl: logoUrl ?? this.logoUrl,
    primary: primary ?? this.primary,
    success: success ?? this.success,
    error: error ?? this.error,
    text: text ?? this.text,
    heading: heading ?? this.heading,
    background: background ?? this.background,
    surface: surface ?? this.surface,
    border: border ?? this.border,
    muted: muted ?? this.muted,
    footer: footer ?? this.footer,
  );

  static const String _font =
      "-apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Helvetica, "
      "Arial, sans-serif, 'Apple Color Emoji', 'Segoe UI Emoji', "
      "'Segoe UI Symbol'";

  /// A button (Laravel's `<x-mail::button>`), to put in markdown:
  /// `color` is `primary`, `success` or `error`.
  String button(String label, String url, {String color = 'primary'}) {
    final background = switch (color) {
      'success' || 'green' => success,
      'error' || 'red' => error,
      _ => primary,
    };
    return _block(
      '<table class="action" align="center" width="100%" cellpadding="0" '
      'cellspacing="0" role="presentation" style="box-sizing: border-box; '
      'font-family: $_font; margin: 30px auto; padding: 0; '
      'text-align: center; width: 100%;"><tr><td align="center">'
      '<table border="0" cellpadding="0" cellspacing="0" role="presentation">'
      '<tr><td><a href="${escapeHtml(url)}" '
      'class="button button-${escapeHtml(color)}" '
      'target="_blank" rel="noopener" style="box-sizing: border-box; '
      'font-family: $_font; border-radius: 4px; color: #fff; '
      'display: inline-block; overflow: hidden; text-decoration: none; '
      'background-color: $background; border-bottom: 8px solid $background; '
      'border-left: 18px solid $background; '
      'border-right: 18px solid $background; '
      'border-top: 8px solid $background;">${escapeHtml(label)}</a>'
      '</td></tr></table></td></tr></table>',
    );
  }

  /// A highlighted block (Laravel's `<x-mail::panel>`) of [markdown].
  String panel(String markdown) => _block(
    '<table class="panel" width="100%" cellpadding="0" cellspacing="0" '
    'role="presentation" style="box-sizing: border-box; font-family: $_font; '
    'border-left: $primary solid 4px; margin: 21px 0;"><tr>'
    '<td class="panel-content" style="box-sizing: border-box; '
    'font-family: $_font; background-color: $background; color: $text; '
    'padding: 16px;">${render(markdown)}</td></tr></table>',
  );

  /// [html] without a blank line, which would end its block in markdown: the
  /// first line break of each becomes `&#10;`, the same break in HTML.
  static String _block(String html) =>
      html.replaceAll(RegExp(r'(?:\r\n|\r(?!\n)|\n)(?=[ \t]*[\r\n])'), '&#10;');

  /// [markdown] as HTML with the theme's inline styles. Laravel's mail
  /// components work as they are written in Blade (see [mailButton] and
  /// [mailPanel]):
  ///
  /// ```markdown
  /// <x-mail::button url="https://example.com/orders/7" color="success">
  /// Track your order
  /// </x-mail::button>
  ///
  /// <x-mail::panel>
  /// Your code is **4821**.
  /// </x-mail::panel>
  /// ```
  String render(String markdown) {
    final withButtons = replaceButtonTags(markdown, (source, inner) {
      final attributes = _attributes(source);
      return '\n\n${button(_unescape(inner.trim()), attributes['url'] ?? '#', color: attributes['color'] ?? 'primary')}\n\n';
    });
    final withComponents = replacePanelTags(
      withButtons,
      (inner) => '\n\n${panel(inner.trim())}\n\n',
    );
    final nodes = md.Document(extensionSet: md.ExtensionSet.gitHubWeb)
        .parse(withComponents);
    _dropUnsafeAddresses(nodes);
    final html = '${md.renderToHtml(nodes)}\n';
    // Markdown keeps an entity in code as text: this one is a `<` there too.
    return _inline(html.replaceAll('&amp;$_escapedLess', '&lt;'));
  }

  /// Takes the address from a markdown link or image that Laravel's mail
  /// (`allow_unsafe_links` off) gives none: a script, a file or data that is
  /// no image.
  static void _dropUnsafeAddresses(List<md.Node> nodes) {
    for (final node in nodes) {
      if (node is! md.Element) {
        continue;
      }
      for (final name in const ['href', 'src']) {
        final address = node.attributes[name];
        if (address != null && _unsafeAddress.hasMatch(_unescape(address))) {
          node.attributes.remove(name);
        }
      }
      _dropUnsafeAddresses(node.children ?? const []);
    }
  }

  static final RegExp _unsafeAddress = RegExp(
    r'^[\x00-\x20]*(?:javascript:|vbscript:|file:'
    r'|data:(?!image/(?:png|gif|jpeg|webp)))',
    caseSensitive: false,
  );

  static Map<String, String> _attributes(String source) => {
    for (final (name, value) in attributePairs(source)) name: _unescape(value),
  };

  /// A whole message: header, [body] (HTML from [render]), an optional
  /// [subcopy] (markdown) and the footer, as Laravel's `mail::message`.
  String layout(String body, {String? subcopy}) {
    final year = DateTime.now().year;
    final header = logoUrl == null
        ? escapeHtml(appName)
        : '<img src="${escapeHtml(logoUrl!)}" alt="${escapeHtml(appName)}" '
              'style="height: 75px; margin-top: 15px; margin-bottom: 10px; '
              'max-height: 75px; width: 75px;">';
    // `<p style="[^"]*">` stays a regular expression: from each opener it
    // reads only to the next `"`, so its scans do not overlap.
    final footerParagraphs =
        render(footer ?? '© $year ${escapeHtml(appName)}. All rights reserved.')
            .replaceAllMapped(
              RegExp('<p style="[^"]*">'),
              (_) =>
                  '<p style="box-sizing: border-box; font-family: $_font; '
                  'line-height: 1.5em; margin-top: 0; color: $muted; '
                  'font-size: 12px; text-align: center;">',
            );
    final footerHtml = replaceStyledAnchors(
      footerParagraphs,
      (before) =>
          '<a ${before}style="color: $muted; text-decoration: underline;">',
    );
    final subcopyHtml = subcopy == null
        ? ''
        : '<table class="subcopy" width="100%" cellpadding="0" cellspacing="0" '
              'role="presentation" style="border-top: 1px solid $border; '
              'margin-top: 25px; padding-top: 25px;"><tr><td>'
              '${render(subcopy).replaceAll('font-size: 16px;', 'font-size: 14px;')}'
              '</td></tr></table>';
    return '<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Transitional//EN" '
        '"http://www.w3.org/TR/xhtml1/DTD/xhtml1-transitional.dtd">\n'
        '<html xmlns="http://www.w3.org/1999/xhtml"><head>'
        '<title>${escapeHtml(appName)}</title>'
        '<meta name="viewport" content="width=device-width, initial-scale=1.0">'
        '<meta http-equiv="Content-Type" content="text/html; charset=UTF-8">'
        '<meta name="color-scheme" content="light">'
        '<meta name="supported-color-schemes" content="light">'
        '<style>@media only screen and (max-width: 600px) {.inner-body, .footer '
        '{width: 100% !important;}} @media only screen and (max-width: 500px) '
        '{.button {width: 100% !important;}}</style></head>'
        '<body style="box-sizing: border-box; font-family: $_font; '
        '-webkit-text-size-adjust: none; background-color: $surface; '
        'color: $text; height: 100%; line-height: 1.4; margin: 0; padding: 0; '
        'width: 100% !important;">'
        '<table class="wrapper" width="100%" cellpadding="0" cellspacing="0" '
        'role="presentation" style="background-color: $background; margin: 0; '
        'padding: 0; width: 100%;"><tr><td align="center">'
        '<table class="content" width="100%" cellpadding="0" cellspacing="0" '
        'role="presentation" style="margin: 0; padding: 0; width: 100%;">'
        '<tr><td class="header" style="padding: 25px 0; text-align: center;">'
        '<a href="${escapeHtml(appUrl)}" style="display: inline-block; '
        'color: $heading; font-size: 19px; font-weight: bold; '
        'text-decoration: none;">$header</a></td></tr>'
        '<tr><td class="body" width="100%" cellpadding="0" cellspacing="0" '
        'style="background-color: $background; border-bottom: 1px solid '
        '$background; border-top: 1px solid $background; margin: 0; '
        'padding: 0; width: 100%; border: hidden !important;">'
        '<table class="inner-body" align="center" width="570" cellpadding="0" '
        'cellspacing="0" role="presentation" style="background-color: $surface; '
        'border-color: $border; border-radius: 4px; border-width: 1px; '
        'box-shadow: 0 1px 3px 0 rgba(0, 0, 0, 0.1), 0 1px 2px -1px '
        'rgba(0, 0, 0, 0.1); margin: 0 auto; padding: 0; width: 570px;">'
        '<tr><td class="content-cell" style="max-width: 100vw; padding: 32px;">'
        '$body$subcopyHtml</td></tr></table></td></tr>'
        '<tr><td><table class="footer" align="center" width="570" '
        'cellpadding="0" cellspacing="0" role="presentation" '
        'style="margin: 0 auto; padding: 0; text-align: center; width: 570px;">'
        '<tr><td class="content-cell" align="center" style="max-width: 100vw; '
        'padding: 32px;">$footerHtml</td></tr></table></td></tr>'
        '</table></td></tr></table></body></html>';
  }

  /// Inline styles for the elements markdown produces (Laravel inlines
  /// its CSS with CssToInlineStyles). Elements that already have a style,
  /// such as a [button], keep theirs.
  String _inline(String html) {
    final styles = <String, String>{
      'p':
          'font-size: 16px; line-height: 1.5em; margin-top: 0; '
          'text-align: left; color: $text;',
      'h1':
          'color: $heading; font-size: 18px; font-weight: bold; '
          'margin-top: 0; text-align: left;',
      'h2':
          'color: $heading; font-size: 16px; font-weight: bold; '
          'margin-top: 0; text-align: left;',
      'h3':
          'color: $heading; font-size: 14px; font-weight: bold; '
          'margin-top: 0; text-align: left;',
      'a': 'color: $heading; word-break: break-all;',
      'ul': 'line-height: 1.4; text-align: left; color: $text;',
      'ol': 'line-height: 1.4; text-align: left; color: $text;',
      'blockquote': 'line-height: 1.4; text-align: left; color: $text;',
      'img': 'max-width: 100%; border: none;',
      'th': 'border-bottom: 1px solid $border; margin: 0; padding-bottom: 8px;',
      'td':
          'color: $text; font-size: 15px; line-height: 18px; margin: 0; '
          'padding: 10px 0;',
      'table': 'margin: 30px auto; width: 100%;',
    };
    return replaceOpeningTags(
      html,
      const [
        'p',
        'h1',
        'h2',
        'h3',
        'a',
        'ul',
        'ol',
        'blockquote',
        'img',
        'th',
        'td',
        'table',
      ],
      (name, attributes) {
        if (attributes.contains('style=')) {
          return '<$name$attributes>';
        }
        final style =
            'box-sizing: border-box; font-family: $_font; '
            '${styles[name]!}';
        return '<$name$attributes style="$style">';
      },
    );
  }
}

/// Laravel's `<x-mail::button>`, with [label] and [url] escaped, for
/// markdown mail: `color` is `primary`, `success` or `error`.
String mailButton(String label, String url, {String color = 'primary'}) =>
    '<x-mail::button url="${escapeHtml(url)}" color="${escapeHtml(color)}">'
    '${escapeHtml(label)}</x-mail::button>';

/// Laravel's `<x-mail::panel>` around [markdown], whose HTML is escaped:
/// `**bold**` is bold, `<b>` is shown as it is written, and so is a
/// [mailButton]. For HTML or a component in a panel, write the
/// `<x-mail::panel>` tag itself.
String mailPanel(String markdown) =>
    '<x-mail::panel>\n'
    '${markdown.replaceAll('<', '&$_escapedLess')}\n'
    '</x-mail::panel>';

/// How [mailPanel] writes a `<`, after the `&`: spelled as nobody else does,
/// so [MailTheme.render] knows it in code, where markdown keeps entities.
const String _escapedLess = '#x3c;';

/// A plain-text version of themed markdown: links and buttons as
/// `text: url`, tags removed.
///
/// Tags, buttons and links are read in one pass (`one_pass.dart`): the
/// regular expressions used before scanned to the end of the text from
/// every opener without its closer, and this runs for every markdown mail.
String markdownToText(String markdown) {
  // Those with an attribute in single quotes first; the rest as they are.
  final singles = replaceButtonTags(markdown, (source, inner) {
    // Escaped still: that ends below, for the whole text.
    final url = {
      for (final (name, value) in attributePairs(source)) name: value,
    }['url'];
    return url == null || !source.contains("='")
        ? '<x-mail::button$source>$inner</x-mail::button>'
        : '${inner.trim()}: $url';
  });
  final buttons = replaceAttributeTags(
    singles,
    open: '<x-mail::button',
    boundary: true,
    attribute: 'url',
    close: '</x-mail::button>',
    replace: (url, inner) => '${inner.trim()}: $url',
  );
  final links = replaceAttributeTags(
    buttons,
    open: '<a ',
    boundary: false,
    attribute: 'href',
    close: '</a>',
    replace: (href, inner) => '$inner: $href',
  );
  // `<br>` and blank lines: linear as they are (each match starts at its
  // own literal and scans only its own run of white space or newlines).
  final text = replaceLinks(
    removeTags(links.replaceAll(RegExp(r'<br\s*/?>\n?'), '\n')),
    (label, target) => '$label: $target',
  ).replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
  // Last: escaped text such as `&lt;it&gt;` must not look like a tag above.
  return _unescape(text);
}

String _unescape(String text) => text
    .replaceAll('&quot;', '"')
    .replaceAll('&#039;', "'")
    .replaceAll('&#39;', "'")
    .replaceAll('&lt;', '<')
    .replaceAll('&$_escapedLess', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&amp;', '&');
