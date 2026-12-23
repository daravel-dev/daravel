### Fixed

- `Mail.to(...).cc(user)` and `.bcc(user)` take a model with an `email`, or a list of them, as the guide says; they threw an `ArgumentError`.
- SMTP: `MAIL_TIMEOUT` covers the whole reply of a step, not each part of it, and a reply of more than 64 KiB is refused. A server that went on sending without ending its reply held the send, and its job, without a limit in time or memory.
- SMTP: the login is sent only to a server that offers `AUTH`, as in Laravel. A server that offers none, such as a local relay or a mail catcher, now gets the message without a login even when `MAIL_USERNAME` is set.
- `mailButton`, `<x-mail::button>` and `MailTheme.button` escape the `color` as they do the label and the URL.
- `MailAddress` refuses an address with a control character, as it did one with a line break.

### Upgrade notes

- Breaking: SMTP no longer logs in on a server that does not list `AUTH`, with a method, in its answer to `EHLO` (over TLS, its answer after `STARTTLS`). A server that wants a login and does not say so refuses the message now (often `530`): correct its settings, or give `withMailTransport` a transport of your own.
