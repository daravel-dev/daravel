### Fixed

- `daravel_payments`: a notification of a gateway whose keys are not all in `.env` is answered 503 instead of 500, so that Midtrans sends it again four times rather than once, and the log line names the settings that are missing (`The stripe gateway needs STRIPE_WEBHOOK_SECRET in .env.`). `Payment.checkout` names them as well.

### Upgrade notes

- `PaymentManager.handleWebhook` throws a `ServiceUnavailableHttpException` for a gateway without its keys, with the `ConfigException` as its `cause`, where it threw the `ConfigException` itself.
