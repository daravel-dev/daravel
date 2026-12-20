### Fixed

- `dartisan doctor --production` failed on every redeploy where the server being replaced still listened on `APP_PORT`, as in the VPS recipe of the deployment guide, which runs it before `systemctl restart`: a port in use was a warning, and `--production` fails on any warning. A port already in use (`EADDRINUSE`) is now a notice (*Port host:port is in use*): expected while the server being replaced still runs, otherwise another program holds it. Doctor cannot tell the two apart; a program that holds the port alone makes the new `serve` fail at its bind, and on Linux one that binds with `SO_REUSEPORT`, as `serve` does, lets the new server start beside it. Any other bind error (an `APP_HOST` the machine does not have, a port it may not bind) is a warning (*Port host:port cannot be bound*) with the system's message, and still fails `--production`. A free port is still reported as free.

### Upgrade notes

- New public function `addressInUse` in `package:dartisan_cli`: an application function of that name and the barrel import give an ambiguous-import error; `hide` it or rename yours.
