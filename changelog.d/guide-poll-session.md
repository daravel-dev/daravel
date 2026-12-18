### Changed

- `docs/guide/upgrading.md`: item 4 of "Upgrading to 1.29" warns that a route mounted in the `web` group that reads the session through a middleware of the application, such as a poll, also runs the group's session middleware, which saves the session after each request, so a poll that ends after a logout can bring the old session back; it names `.withoutMiddleware(['session', 'csrf'])` on the `GET` route and `then:` as the ways out, in English and Indonesian.
