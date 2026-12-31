import 'dart:math';

import 'package:meta/meta.dart';

import '../foundation/clock.dart';
import '../foundation/container.dart';
import '../queue/job.dart';
import '../queue/queue_manager.dart';
import 'mail_config.dart';
import 'mailable.dart';
import 'theme.dart';
import 'message.dart';
import 'transport.dart';

/// The recipients of one delivery, beside those the mailable itself has.
typedef _Delivery = ({
  List<MailAddress> to,
  List<MailAddress> cc,
  List<MailAddress> bcc,
});

const _Delivery _ownOnly = (to: [], cc: [], bcc: []);

/// Renders mailables and hands them to the configured [MailTransport]
/// (the `Mail` facade).
final class Mailer {
  /// A mailer sending through [transport] with [config].
  Mailer(this.config, this.transport, {MailTheme? theme})
    : theme =
          theme ?? MailTheme(appName: config.appName, appUrl: config.appUrl);

  /// The mail settings.
  final MailConfig config;

  /// Delivers the messages.
  final MailTransport transport;

  /// The look of markdown and notification mail.
  final MailTheme theme;
  MailFake? _fake;

  /// Starts a message to [recipients] (addresses, `Name <address>`
  /// strings, or lists of them).
  PendingMail to(Object recipients) => PendingMail(this, addresses(recipients));

  /// Sends [mailable] to its own recipients ([Envelope.to] and
  /// [Mailable.addRecipients]), or queues it when it is [ShouldQueue] (then
  /// returns `null`).
  Future<SentMessage?> send(Mailable mailable) => _send(mailable, _ownOnly);

  Future<SentMessage?> _send(Mailable mailable, _Delivery delivery) async {
    if (mailable is ShouldQueue) {
      await _queue(mailable, delivery);
      return null;
    }
    final message = _build(mailable, delivery);
    final fake = _fake;
    if (fake != null) {
      final sent = _render(message);
      fake.sent.add((mailable: mailable, sent: sent));
      return sent;
    }
    return sendMessage(message);
  }

  MailMessage _build(Mailable mailable, _Delivery delivery) {
    final message = mailable.forDelivery(
      delivery,
      () => mailable.build(defaultFrom: config.from, theme: theme),
    );
    _checkRecipients(message);
    return message;
  }

  /// Sends an already built [message].
  Future<SentMessage> sendMessage(MailMessage message) async {
    _checkRecipients(message);
    final sent = _render(message);
    final fake = _fake;
    if (fake != null) {
      fake.sent.add((mailable: null, sent: sent));
      return sent;
    }
    await transport.send(message, sent.mime);
    return sent;
  }

  /// Renders [mailable] now and puts it on the queue (Laravel's
  /// `Mail::queue`); a worker sends it. The content is fixed at this point,
  /// so later changes to the models it shows are not in the mail. Without
  /// [queue], [connection] or [delay] it goes by what a [ShouldQueue]
  /// mailable says itself.
  Future<void> queue(
    Mailable mailable, {
    String? queue,
    String? connection,
    Duration? delay,
  }) => _queue(
    mailable,
    _ownOnly,
    queue: queue,
    connection: connection,
    delay: delay,
  );

  Future<void> _queue(
    Mailable mailable,
    _Delivery delivery, {
    String? queue,
    String? connection,
    Duration? delay,
  }) async {
    if (mailable is ShouldQueue) {
      final own = mailable as ShouldQueue;
      // They may go by whom it is for.
      mailable.forDelivery(delivery, () {
        queue ??= own.queue;
        connection ??= own.connection;
        delay ??= own.delay;
      });
    }
    final message = _build(mailable, delivery);
    final fake = _fake;
    if (fake != null) {
      fake.queued.add((mailable: mailable, message: message, delay: delay));
      return;
    }
    await Container.current.make<QueueManager>().push(
      SendQueuedMail(message),
      queue: queue,
      connection: connection,
      delay: delay,
    );
  }

  static void _checkRecipients(MailMessage message) {
    if (message.recipients.isEmpty) {
      throw ArgumentError(
        'The message "${message.subject}" has no recipients.',
      );
    }
  }

  SentMessage _render(MailMessage message) {
    final random = Random.secure();
    final id =
        '${List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}'
        '@${message.from.domain}';
    return SentMessage(
      message,
      id,
      message.toMime(messageId: id, date: Clock.now()),
    );
  }

  /// Records messages instead of sending them (`Mail.fake()`).
  MailFake fake() => _fake = MailFake();

  /// Undoes `fake()`.
  void restore() => _fake = null;

  /// The fake in place, or null.
  @internal
  MailFake? get faked => _fake;

  /// Puts [fake] in place, one that was there before (`refreshDatabase`).
  @internal
  set faked(MailFake? fake) => _fake = fake;

  /// [recipients] as addresses: a [MailAddress], an address or
  /// `Name <address>` string, or an iterable of those.
  static List<MailAddress> addresses(Object? recipients) =>
      switch (recipients) {
        null => const [],
        final MailAddress address => [address],
        final String text => [MailAddress.parse(text)],
        final Iterable<Object?> list => [
          for (final item in list) ...addresses(item),
        ],
        _ => throw ArgumentError.value(
          recipients,
          'recipients',
          'Not an address, a string or a list of them',
        ),
      };
}

/// The job that sends a queued message (`daravel:mail`, registered by the
/// framework). Its payload is the rendered message.
final class SendQueuedMail extends Job {
  /// A job sending [message] from the queue.
  SendQueuedMail(this.message);

  /// The job name in the payload.
  static const String name = 'daravel:mail';

  /// The definition to list in `bootstrap/jobs.dart`.
  static final JobDefinition definition = JobDefinition(
    name,
    (json) => SendQueuedMail(
      MailMessage.fromJson((json['message']! as Map).cast<String, Object?>()),
    ),
  );

  /// The message sent.
  final MailMessage message;

  @override
  String get jobName => name;

  @override
  String get displayName => 'Mail "${message.subject}"';

  /// A busy or briefly unreachable SMTP server is retried.
  @override
  int get tries => 3;

  @override
  List<Duration> get backoff => const [
    Duration(seconds: 10),
    Duration(minutes: 1),
  ];

  @override
  Map<String, Object?> toJson() => {'message': message.toJson()};

  @override
  Future<void> handle(JobContext ctx) async {
    await Container.current.make<Mailer>().sendMessage(message);
  }
}

/// `Mail.to(...).cc(...).bcc(...).send(mailable)`.
final class PendingMail {
  /// A message on its way to the recipients given to `Mail.to`; [addresses]
  /// reads those of [cc] and [bcc] ([Mailer.addresses] by default, which
  /// takes no models).
  PendingMail(this._mailer, this._to, {this._addresses = Mailer.addresses});

  final Mailer _mailer;
  final List<MailAddress> Function(Object recipients) _addresses;
  final List<MailAddress> _to;
  final List<MailAddress> _cc = [];
  final List<MailAddress> _bcc = [];

  /// Adds carbon copy recipients: an address, a model with `email` (from
  /// `Mail.to`), or a list.
  PendingMail cc(Object recipients) {
    _cc.addAll(_addresses(recipients));
    return this;
  }

  /// Adds blind carbon copy recipients, as [cc].
  PendingMail bcc(Object recipients) {
    _bcc.addAll(_addresses(recipients));
    return this;
  }

  /// Sends now; a [ShouldQueue] mailable is queued (and `null` returned).
  Future<SentMessage?> send(Mailable mailable) =>
      _mailer._send(mailable, _delivery);

  /// Queues [mailable] (Laravel's `Mail::to()->queue()`): on [queue] and
  /// [connection], or those that a [ShouldQueue] mailable names itself, after
  /// the delay that it names.
  Future<void> queue(Mailable mailable, {String? queue, String? connection}) =>
      _mailer._queue(mailable, _delivery, queue: queue, connection: connection);

  /// Queues [mailable] to be sent after [delay] (`Mail::to()->later()`).
  Future<void> later(
    Duration delay,
    Mailable mailable, {
    String? queue,
    String? connection,
  }) => _mailer._queue(
    mailable,
    _delivery,
    queue: queue,
    connection: connection,
    delay: delay,
  );

  _Delivery get _delivery => (to: [..._to], cc: [..._cc], bcc: [..._bcc]);
}

/// What `Mail.fake()` recorded, with Laravel's assertions.
final class MailFake {
  /// The messages sent while faked.
  final List<({Mailable? mailable, SentMessage sent})> sent = [];

  /// The mailables queued while faked.
  final List<({Mailable mailable, MailMessage message, Duration? delay})>
  queued = [];

  /// Whether [where] holds for [mail] with the recipients of [message].
  static bool _matches<M extends Mailable>(
    M mail,
    MailMessage message,
    bool Function(M mail)? where,
  ) => where == null || mail.asRecorded(message, () => where(mail));

  /// The sent mailables of type [M] (matching [where]).
  List<M> sentMailables<M extends Mailable>([bool Function(M mail)? where]) => [
    for (final entry in sent)
      if (entry.mailable case final M mail
          when _matches(mail, entry.sent.message, where))
        mail,
  ];

  /// The queued mailables of type [M] (matching [where]).
  List<M> queuedMailables<M extends Mailable>([bool Function(M mail)? where]) =>
      [
        for (final entry in queued)
          if (entry.mailable case final M mail
              when _matches(mail, entry.message, where))
            mail,
      ];

  /// The rendered messages, mailables or not.
  List<SentMessage> get messages => [for (final e in sent) e.sent];

  /// Fails unless a mailable of type [M] (matching [where]) was sent.
  void assertSent<M extends Mailable>([bool Function(M mail)? where]) {
    if (sentMailables<M>(where).isEmpty) {
      throw StateError(
        'Expected mailable [$M] to be sent; it was not'
        '${queuedMailables<M>(where).isEmpty ? '' : ' (it was queued)'}.',
      );
    }
  }

  /// Fails unless a mailable of type [M] was sent [times] times.
  void assertSentTimes<M extends Mailable>(int times) {
    final count = sentMailables<M>().length;
    if (count != times) {
      throw StateError('Expected [$M] sent $times time(s); it was $count.');
    }
  }

  /// Fails if a mailable of type [M] (matching [where]) was sent.
  void assertNotSent<M extends Mailable>([bool Function(M mail)? where]) {
    if (sentMailables<M>(where).isNotEmpty) {
      throw StateError('Expected mailable [$M] not to be sent; it was.');
    }
  }

  /// Fails if anything was sent.
  void assertNothingSent() {
    if (sent.isNotEmpty) {
      throw StateError(
        'Expected no mail; got ${sent.map((e) => '"${e.sent.message.subject}"').join(', ')}.',
      );
    }
  }

  /// Fails unless a mailable of type [M] (matching [where]) was queued.
  void assertQueued<M extends Mailable>([bool Function(M mail)? where]) {
    if (queuedMailables<M>(where).isEmpty) {
      throw StateError(
        'Expected mailable [$M] to be queued; it was not'
        '${sentMailables<M>(where).isEmpty ? '' : ' (it was sent)'}.',
      );
    }
  }

  /// Fails if a mailable of type [M] (matching [where]) was queued.
  void assertNotQueued<M extends Mailable>([bool Function(M mail)? where]) {
    if (queuedMailables<M>(where).isNotEmpty) {
      throw StateError('Expected mailable [$M] not to be queued; it was.');
    }
  }

  /// Fails if anything was queued.
  void assertNothingQueued() {
    if (queued.isNotEmpty) {
      throw StateError(
        'Expected no queued mail; got ${queued.map((e) => '"${e.message.subject}"').join(', ')}.',
      );
    }
  }

  /// Neither sent nor queued (Laravel's `assertNothingOutgoing`).
  void assertNothingOutgoing() {
    assertNothingSent();
    assertNothingQueued();
  }
}
