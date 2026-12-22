### Fixed

- A worker that crashed while the coordinator was behind no longer comes back after it was forgotten: a call of it that was put off was served afterwards, so `/metrics` and the Pulse dashboard went on showing its last numbers, and a presence channel a member who had left, until the next worker of that name reported (for the member: until the server restarted). Its calls are dealt with before it is forgotten now (#993).
