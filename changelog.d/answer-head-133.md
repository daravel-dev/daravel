### Changed

- The headers that Daravel adds to an answer by itself (its content type, `X-Content-Type-Options`, `Referrer-Policy` and the like) are not checked character by character for every request, and Daravel's own native core (`DARAVEL_ENGINE=native`, `HTTP_NATIVE_BACKEND=core`) writes them as whole lines. What an application sets is checked as before, and the bytes that go out are the same.
