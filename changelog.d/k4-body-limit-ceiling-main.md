### Changed

- The limits of `BodyLimitsMiddleware` replace the engine's `HTTP_MAX_JSON_BODY` and `HTTP_MAX_FORM_BODY`, also with a larger value, and stay, as since 1.27.8, at or below `HTTP_MAX_BODY` (`ServeOptions.maxBodyBytes`): the smaller of its limit and `HTTP_MAX_BODY` applies.

### Fixed

- `dartisan doctor` shows the limits of `BodyLimitsMiddleware` as they apply, never above `HTTP_MAX_BODY`.

### Upgrade notes

- With `BodyLimitsMiddleware` as global middleware, the `413` for a declared `Content-Length` over the limit comes after the route lookup, as since 1.27.8. One case differs from 1.27.8: when `MethodOverrideMiddleware` itself refuses a form whose declared length is over the limit it reads the form under, the `413` goes through the exception handler, so `report` and `render` callbacks for `PayloadTooLargeHttpException` see it (1.27.8 answered that form directly, without those callbacks). The `413` goes through the exception handler too when a body without `Content-Length` turns out over the route's limit after routing; when a form was read under another route's larger `bodyLimit` and the matched route then refuses its declared length, the kernel answers directly and those callbacks do not run. On a route or a route group the middleware answers at once, as before.
