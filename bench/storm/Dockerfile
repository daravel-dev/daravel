# The container the server, the driver and the load generator run in, and in
# which the application is built (Debian trixie). Same lines as the runner of
# our other benches, so one build serves both.
FROM dart:3.14.2@sha256:5785392039a40391f13e9c437676e9801b2457e9345d62d262e00b4ac6c4b591
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends python3 gcc libc6-dev >/dev/null && rm -rf /var/lib/apt/lists/*
