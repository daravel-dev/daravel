### Fixed

- `dart:io`: a server that stops on a machine under load answers the requests that had arrived when `drainGrace` is over, though it has not read them yet. It took their connections for idle and reset them: in some stops with twice as many busy processes as cores, up to two thirds of the clients that had connected heard nothing. A stop without such requests takes some 5 ms longer.
