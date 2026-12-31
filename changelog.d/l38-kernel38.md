### Changed

- A request costs the framework about 14 % less of its own work: `GET /api/hello` on the native engine takes some 35,000 processor instructions where it took 41,000, and every other request that was measured is cheaper as well, on both engines. Nothing an application sees is different: the order of middleware and events, the headers of an answer and their order, request ids, log context and what a scope holds are as they were.
