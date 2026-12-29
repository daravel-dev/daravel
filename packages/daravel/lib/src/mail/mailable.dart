import 'package:meta/meta.dart';

import 'message.dart';
import 'theme.dart';

/// Who and what a [Mailable] is about (Laravel's `Envelope`).
final class Envelope {
  /// Who a mailable goes to and its subject.
  const Envelope({
    required this.subject,
    this.from,
    this.to = const [],
    this.cc = const [],
    this.bcc = const [],
    this.replyTo = const [],
    this.headers = const {},
  });

  /// The subject line.
  final String subject;

  /// The sender; `MAIL_FROM_ADDRESS` / `MAIL_FROM_NAME` when null.
  final MailAddress? from;

  /// The recipients.
  final List<MailAddress> to;

  /// The carbon copy recipients.
  final List<MailAddress> cc;

  /// The blind carbon copy recipients.
  final List<MailAddress> bcc;

  /// The addresses replies go to.
  final List<MailAddress> replyTo;

  /// Extra message headers.
  final Map<String, String> headers;
}

/// The body of a [Mailable] (Laravel's `Content`): HTML, plain text or
/// both, or [markdown] in the mail theme. Give a text alternative when you
/// can; mail clients and spam filters prefer messages that have one.
final class MailContent {
  /// The body: [html], [text], or [markdown] rendered with the mail theme.
  const MailContent({this.html, this.text, this.markdown, this.subcopy})
    : assert(
        html != null || text != null || markdown != null,
        'Give html, text, markdown or a combination.',
      );

  /// The HTML body.
  final String? html;

  /// The plain text body.
  final String? text;

  /// Laravel's `markdown:` view: rendered in the [MailTheme] (header,
  /// footer, inline styles) for the HTML part, and as text for the text
  /// part unless [text] is given. `<x-mail::button>` and
  /// `<x-mail::panel>` work as in Laravel.
  final String? markdown;

  /// Small print under a [markdown] body, above the footer.
  final String? subcopy;
}

/// An email (Laravel's `Mailable`):
///
/// ```dart
/// final class WelcomeMail extends Mailable {
///   WelcomeMail(this.user);
///   final User user;
///
///   @override
///   Envelope envelope() => const Envelope(subject: 'Welcome!');
///
///   @override
///   MailContent content() => MailContent(
///     html: '<h1>Hi ${escapeHtml(user.name)}</h1>',
///     text: 'Hi ${user.name}',
///   );
/// }
///
/// await Mail.to(user).send(WelcomeMail(user));
/// ```
abstract class Mailable {
  /// Mailables are plain classes; the data they show is in their fields.
  Mailable();

  /// The recipients, subject and headers.
  Envelope envelope();

  /// The body.
  MailContent content();

  /// Files attached to the message.
  List<MailAttachment> attachments() => const [];

  final List<MailAttachment> _embedded = [];

  /// Embeds [file] in the message and gives the address that shows it there,
  /// for an image in [content] (Laravel's `$message->embed()`):
  ///
  /// ```dart
  /// MailContent content() => MailContent(
  ///   html: '<img src="${embed(MailAttachment.file('assets/logo.png'))}">',
  /// );
  /// ```
  String embed(MailAttachment file) {
    final part = file.embedded();
    _embedded.add(part);
    return 'cid:${part.contentId}';
  }

  final List<MailAddress> _to = [];
  final List<MailAddress> _cc = [];
  final List<MailAddress> _bcc = [];

  /// The recipients of the last delivery only: those of `Mail.to(...)`, or
  /// the route of a notification.
  ({List<MailAddress> to, List<MailAddress> cc, List<MailAddress> bcc})
  _delivery = const (to: [], cc: [], bcc: []);

  /// Whether [_delivery] is for the next one, which has not begun.
  bool _addressed = false;

  /// The recipients: [Envelope.to], those added, and those of `Mail.to(...)`
  /// the last time it was sent.
  List<MailAddress> get to =>
      List.unmodifiable([...envelope().to, ..._to, ..._delivery.to]);

  /// Every carbon copy recipient, the envelope's and those added.
  List<MailAddress> get cc =>
      List.unmodifiable([...envelope().cc, ..._cc, ..._delivery.cc]);

  /// Every blind carbon copy recipient, the envelope's and those added.
  List<MailAddress> get bcc =>
      List.unmodifiable([...envelope().bcc, ..._bcc, ..._delivery.bcc]);

  /// Adds recipients, who get it each time it is sent.
  void addRecipients({
    List<MailAddress> to = const [],
    List<MailAddress> cc = const [],
    List<MailAddress> bcc = const [],
  }) {
    _to.addAll(to);
    _cc.addAll(cc);
    _bcc.addAll(bcc);
  }

  /// Addresses the next delivery, in place of the one before: a mailable that
  /// is sent to one person and then to another goes to each of them alone.
  @internal
  void deliverTo({
    List<MailAddress> to = const [],
    List<MailAddress> cc = const [],
    List<MailAddress> bcc = const [],
  }) {
    _delivery = (to: [...to], cc: [...cc], bcc: [...bcc]);
    _addressed = true;
  }

  /// Called as a delivery begins: one that nobody addressed has no recipients
  /// but the mailable's own, not those of the delivery before.
  @internal
  void beginDelivery() {
    if (!_addressed) {
      _delivery = const (to: [], cc: [], bcc: []);
    }
    _addressed = false;
  }

  /// Whether [email] is among the recipients.
  bool hasTo(String email) => _has(to, email);

  /// Whether [email] is among the carbon copy recipients.
  bool hasCc(String email) => _has(cc, email);

  /// Whether [email] is among the blind carbon copy recipients.
  bool hasBcc(String email) => _has(bcc, email);

  static bool _has(List<MailAddress> list, String email) =>
      list.any((a) => a.email.toLowerCase() == email.toLowerCase());

  /// The message to send, [defaultFrom] when the envelope names no sender.
  MailMessage build({required MailAddress defaultFrom, MailTheme? theme}) {
    final envelope = this.envelope();
    _embedded.clear();
    final content = this.content();
    final markdown = content.markdown;
    final style = theme ?? const MailTheme(appName: 'Daravel');
    return MailMessage(
      from: envelope.from ?? defaultFrom,
      to: to,
      cc: cc,
      bcc: bcc,
      replyTo: envelope.replyTo,
      subject: envelope.subject,
      html:
          content.html ??
          (markdown == null
              ? null
              : style.layout(style.render(markdown), subcopy: content.subcopy)),
      text:
          content.text ??
          (markdown == null
              ? null
              : markdownToText([markdown, ?content.subcopy].join('\n\n'))),
      attachments: [...attachments(), ..._embedded],
      headers: envelope.headers,
    );
  }
}
