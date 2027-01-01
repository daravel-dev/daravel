### Fixed

- `.idempotent()`: when the handler had taken long and the store then did not take its answer, the key was given up too early. The lock is extended for 30 times `lockFor` (or for the timeout of the request), and that time was counted from its beginning, while the server goes on trying to store the answer for as long after the handler. A repeat that came in between ran the handler again. The lock now lasts as long as the server tries.
- `.idempotent()`: one refresh of the lock that the store answered only after the lock's own time ended the extension, though later refreshes had gone through meanwhile: a repeat could run beside the handler `lockFor` later. It is asked again now.
