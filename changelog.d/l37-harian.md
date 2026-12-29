### Upgrade notes

- `migrate:rollback` and `migrate:reset` leave the `notifications` table when it has rows, and say so with the statement that drops it. They dropped it with everything in it. `migrate:refresh` therefore keeps the notifications too; `migrate:fresh` drops every table, as before.
- A mailable that is sent more than once keeps the recipients of `Mail.to(...).cc(...).bcc(...)`, or of the notification, only until it is sent again. So `hasTo`, also in `assertSent` of `Mail.fake()`, sees those of the last time; `Mail.fake().messages` has each message with its own. What `addRecipients` was given stays, as before.
- The `to`, `cc`, `bcc`, `replyTo` and `attachments` of a `MailMessage` cannot be changed any more, as its `headers` could not: `message.to.add(...)` throws. Give the constructor all of them.

### Fixed

- Rolling back `CreateNotificationsTable()` dropped a `notifications` table that Laravel had made, with every notification in it: the migration leaves such a table as it is when it runs, and its rollback did not ask whose the table was. Now the rollback drops the table only when it is empty.
- A mailable that was sent to one person and then to another also went to the first one again, whose address the second one saw: in a loop of `Mail.to(...)`, and from a notification whose `toMail` returns a mailable it holds, sent at once or queued. Now each goes only to the recipients of its own `Mail.to(...)` or notification. In Laravel a mailable has to be made anew for each recipient.
- A `MailMessage` kept the lists it was made with. An application that changed one of them while `sendMessage` waited for the SMTP server had the message, already written to one person, delivered to another. The message has copies now.
- An SMTP reply of several lines counted by its last one, so `550-Message rejected` and then `250 OK` was a message sent. Now a refusal in any of the lines is one, with its code, and a line that does not begin with three digits and a space, a `-` or its end is a malformed reply (`250XOK` was an acceptance).
- An SMTP server that accepted a message just after `MAIL_TIMEOUT` had it sent again by the queue: its answer came while the connection said goodbye, and was taken for the reply to `QUIT`. The reply to the message itself now has the two seconds that the goodbye had, and when none comes the error says that the server may have accepted the message.
