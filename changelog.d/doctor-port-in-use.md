### Fixed

- `dartisan doctor --production` failed on every redeploy where the server being replaced still listened on `APP_PORT`, as in the VPS recipe of the deployment guide, which runs it before `systemctl restart`: a port in use was a warning, and `--production` fails on any warning. It is now a notice (*Port host:port is in use*) that says it is expected while the server being replaced still runs and otherwise means another program holds the port, which `serve` then reports when it cannot bind. A free port is still reported as free.
