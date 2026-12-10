### Fixed

- Pulse, Horizon, Reverb and log viewer dashboards no longer stay empty when an htmx-boosted link (`hx-boost`) or any other htmx request opens them: htmx swapped the page's body into the linking page, which left its style (in the head) behind, and under the linking page's Content-Security-Policy, which lacks the dashboard's nonce, its script never ran. An htmx request (`HX-Request: true`) for a dashboard page that is enabled and authorized now gets `204` with `HX-Redirect` to the same path and query, and htmx loads it as a whole page; other requests and the JSON APIs are unchanged (#670).

### Upgrade notes

- An htmx request for a dashboard page (Pulse, Horizon, Reverb, log viewer) gets `204` with `HX-Redirect` instead of the page, so htmx navigates to it as a whole page wherever it was asked to swap it. New public name in `package:daravel`: `DashboardGate.htmxFullPageLoad`, a static member of an existing class, so no import can clash.
