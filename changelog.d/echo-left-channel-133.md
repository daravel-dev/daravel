### Fixed

- `daravel_reverb_client`: a channel that is left and joined again at once no longer gets the events (and on a presence channel the `joining` and `leaving`) that were on their way to the subscription before. A channel hears nothing before the server has confirmed its subscription.
