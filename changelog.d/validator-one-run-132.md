### Fixed

- A `Validator` whose `run`, `passes`, `fails` or `validate` is called while an earlier call is still waiting for the database throws a `StateError`. Both runs shared one answer, so one could be given the errors of the other.

### Upgrade notes

- Breaking: one `Validator` no longer runs twice at once. Await the first run, or make a validator for each. Form requests and `request.validate` do so already.
