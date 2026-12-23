### Fixed

- `Mail.to(...).cc(user)` and `.bcc(user)` take a model with an `email`, or a list of them, as the guide says; they threw an `ArgumentError`.
