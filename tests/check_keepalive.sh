#!/bin/sh
set -eu

# Run from the repo root in an isolated test container with nginx and curl.
# Use a second nginx server in place of Xray to report requests per socket.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n "s|/tmp/|$tmp/|g; /^cat > .*nginx.conf <<EOF$/,/^EOF$/p" entrypoint.sh > "$tmp/render"
WS_PATH=/ws PORT=18089 sh -eu "$tmp/render"
sed -i '/^http {/a\
  server { listen 127.0.0.1:10001; return 200 "$connection_requests\\n"; }
' "$tmp/nginx.conf"
nginx -c "$tmp/nginx.conf" -e /dev/stderr -g 'daemon off;' &
pid=$!
trap 'kill "$pid" || :; wait "$pid" || :; rm -rf "$tmp"' EXIT
counts=$(curl -qfsS --fail-early --noproxy '*' --retry 2 --retry-connrefused --max-time 5 \
  -d packet 'http://127.0.0.1:18080/ws/session/[0-2]')
printf '%s\n' "$counts"
[ "$counts" = "1
2
3" ]
