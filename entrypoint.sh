#!/bin/sh
set -eu

PORT="${PORT:-8080}"
WS_PATH="${WS_PATH:-/ws}"

if [ -z "${UUID:-}" ]; then
  echo "ERROR: UUID environment variable is not set." >&2
  echo "Set UUID (and ideally a random WS_PATH) in NexaCloud > Environment Variables." >&2
  exit 1
fi

# --- Xray config: VLESS over XHTTP, loopback only ---
# TLS is terminated by NexaCloud at the public HTTPS domain, so the
# container itself speaks plain HTTP on $PORT. XHTTP packet-up is
# used instead of WebSocket: the platform edge (Cloudflare + Caddy)
# let plain requests through to Xray but WebSocket upgrades hung
# with no 101 response, while packet-up is ordinary HTTP POST/GET.
cat > /tmp/xray.json <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "listen": "127.0.0.1",
      "port": 10001,
      "protocol": "vless",
      "settings": {
        "clients": [ { "id": "${UUID}" } ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "xhttp",
        "xhttpSettings": { "path": "${WS_PATH}", "mode": "packet-up" }
      }
    }
  ],
  "outbounds": [
    { "protocol": "freedom", "tag": "direct" },
    { "protocol": "blackhole", "tag": "block" }
  ]
}
EOF

# --- nginx: public entry on $PORT ---
# Exact WS path -> Xray; everything else -> a plain static page,
# so health checks and casual visits get a normal 200.
cat > /tmp/nginx.conf <<EOF
# The platform runs the container as root with dropped capabilities
# (no CAP_CHOWN/CAP_SETUID, /run not writable). Alpine nginx defaults
# its worker to user "nginx" (uid 100) and dies chowning temp dirs
# to it; "user root" keeps the worker as the master user instead.
# Every path nginx writes to must live under /tmp.
user root;
worker_processes 1;
pid /tmp/nginx.pid;
error_log /dev/stderr warn;

events { worker_connections 1024; }

http {
  access_log off;
  client_max_body_size 64m;
  client_body_temp_path /tmp/client_body;
  proxy_temp_path /tmp/proxy;
  fastcgi_temp_path /tmp/fastcgi;
  uwsgi_temp_path /tmp/uwsgi;
  scgi_temp_path /tmp/scgi;

  # Reuse loopback connections across packet-up POSTs.
  upstream xray {
    server 127.0.0.1:10001;
    keepalive 8;
  }

  server {
    listen 0.0.0.0:${PORT};
    # Fixed loopback port so an optional Cloudflare Tunnel has a
    # stable origin regardless of the $PORT the platform injects.
    listen 127.0.0.1:18080;
    server_name _;

    # Prefix match: XHTTP requests go to ${WS_PATH} and sub-paths.
    location ${WS_PATH} {
      proxy_pass http://xray;
      proxy_http_version 1.1;
      proxy_set_header Connection "";
      proxy_set_header Host \$host;
      proxy_set_header X-Real-IP \$remote_addr;
      proxy_buffering off;
      proxy_request_buffering off;
      proxy_read_timeout 86400s;
      proxy_send_timeout 86400s;
    }

    location / {
      root /var/www/html;
      index index.html;
      try_files \$uri \$uri/ =404;
    }
  }
}
EOF

mkdir -p /tmp/client_body /tmp/proxy /tmp/fastcgi /tmp/uwsgi /tmp/scgi

/usr/local/bin/xray run -test -c /tmp/xray.json
nginx -t -c /tmp/nginx.conf -e /dev/stderr

/usr/local/bin/xray run -c /tmp/xray.json &
XRAY_PID=$!

nginx -c /tmp/nginx.conf -e /dev/stderr -g 'daemon off;' &
NGINX_PID=$!

# Optional: Cloudflare Tunnel (named tunnel only). Set TUNNEL_TOKEN
# and point the tunnel's public hostname at http://127.0.0.1:18080.
# Without the token this does nothing; the NexaCloud HTTPS domain
# already reaches the same nginx.
CF_PID=""
if [ -n "${TUNNEL_TOKEN:-}" ]; then
  if ! command -v cloudflared >/dev/null 2>&1; then
    echo "Downloading cloudflared (not baked into the image)..."
    curl -fsSL -o /tmp/cloudflared \
      https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64
    chmod +x /tmp/cloudflared
    PATH="/tmp:${PATH}"
  fi
  cloudflared tunnel --no-autoupdate run --token "${TUNNEL_TOKEN}" &
  CF_PID=$!
  echo "Cloudflare Tunnel enabled (origin http://127.0.0.1:18080)"
fi

# --- Optional SSH: dropbear on loopback, reached through the Xray
# tunnel itself (client requests 127.0.0.1:2222). Render free has no
# native SSH; OpenSSH privsep needs CAP_SETUID which PaaS containers
# often drop, dropbear as root+key does not. Best-effort: a failure
# here must never take the proxy down, hence every step has || true.
SSH_PID=""
if [ -n "${SSH_PUBKEY:-}" ] && command -v dropbear >/dev/null 2>&1; then
  mkdir -p /root/.ssh /etc/dropbear || true
  chmod 700 /root/.ssh || true
  printf '%s\n' "$SSH_PUBKEY" > /root/.ssh/authorized_keys || true
  chmod 600 /root/.ssh/authorized_keys || true
  dropbear -F -E -R -p 127.0.0.1:2222 -s &
  SSH_PID=$!
  echo "SSH (dropbear, key-only root) listening on 127.0.0.1:2222"
fi

trap 'kill ${XRAY_PID} ${NGINX_PID} ${CF_PID} ${SSH_PID} 2>/dev/null || true; exit 0' TERM INT

echo "Listening on 0.0.0.0:${PORT}, WS path ${WS_PATH}"

# If any process dies, exit so the platform restarts the container
# instead of serving the static page with a dead proxy behind it.
while kill -0 "${XRAY_PID}" 2>/dev/null && kill -0 "${NGINX_PID}" 2>/dev/null; do
  if [ -n "${CF_PID}" ] && ! kill -0 "${CF_PID}" 2>/dev/null; then
    break
  fi
  sleep 5
done

echo "ERROR: xray, nginx or cloudflared exited; shutting down." >&2
kill "${XRAY_PID}" "${NGINX_PID}" ${CF_PID} ${SSH_PID} 2>/dev/null || true
exit 1
