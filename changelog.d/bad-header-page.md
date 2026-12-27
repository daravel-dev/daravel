### Fixed

- The error page for an answer whose header holds a control character goes out through the middleware, with the CORS and security headers, as any other error of a handler. It was made after them, so a browser hid the error from a page of another origin. The test client gives the same 500, where it gave the answer that no client could have got.
