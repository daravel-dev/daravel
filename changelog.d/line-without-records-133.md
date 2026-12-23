### Changed

- A request that waits in line for its handler (`HTTP_MAX_CONCURRENCY`) costs about 10,000 instructions less, 3 to 7 % of those of a request with a query or two, or an insert. The queue held records, whose type the runtime checks each time one is added; it holds objects of a class now, and so does the queue of log lines.
