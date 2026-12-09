#!/usr/bin/env bash
# Dijalankan DI SERVER TARGET (via SSH dari GitHub Actions runner).
# Pemakaian: bash -s -- <IMAGE_URI> <VERSION> <SIMULATE_BROKEN:true|false> <DEPLOYED_BY>
# Strategi: Blue/Green di belakang Nginx (zero-downtime) + Auto-Rollback.
#   - Versi baru dinyalakan di port slot yang menganggur (8081 atau 8082, hanya localhost)
#   - Setelah lolos healthcheck, upstream Nginx dialihkan lalu `nginx -s reload`
#   - Container lama dimatikan HANYA setelah lalu lintas berpindah dengan sukses
set -euo pipefail

IMAGE="$1"
VERSION="$2"
SIMULATE_BROKEN="${3:-false}"
DEPLOYED_BY="${4:-Praktikan-MK40-UNDIKNAS}"

UPSTREAM_CONF="/etc/nginx/conf.d/upstream.conf"
LEGACY_NAME="campus-room-prod"   # container peninggalan Tahap 3 (port 8080)
NGINX_BIN="/usr/sbin/nginx"

LAST_CODE="000"

http_code() {
  curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$1" || true
}

wait_for_200() {
  local url="$1" tries="${2:-20}" code="000"
  for i in $(seq 1 "$tries"); do
    code="$(http_code "$url")"
    echo "  percobaan $i/$tries -> HTTP $code"
    if [ "$code" = "200" ]; then LAST_CODE="$code"; return 0; fi
    sleep 2
  done
  LAST_CODE="$code"
  return 1
}

write_upstream() { # port
  printf 'upstream campus_room {\n    server 127.0.0.1:%s;\n}\n' "$1" > "$UPSTREAM_CONF"
}

# --- Tentukan slot aktif dan slot baru ------------------------------------
ACTIVE_PORT=""
if [ -f "$UPSTREAM_CONF" ]; then
  ACTIVE_PORT="$(grep -oE '127\.0\.0\.1:[0-9]+' "$UPSTREAM_CONF" | head -n1 | cut -d: -f2 || true)"
fi
if [ "$ACTIVE_PORT" = "8081" ]; then NEW_PORT=8082; else NEW_PORT=8081; fi
NEW_NAME="campus-room-$NEW_PORT"
OLD_NAME="campus-room-${ACTIVE_PORT:-none}"

echo "==> [1/6] Menarik image: $IMAGE"
docker pull "$IMAGE"
echo "    Slot aktif sekarang : ${ACTIVE_PORT:-<belum ada>}"
echo "    Slot untuk rilis ini: $NEW_PORT ($NEW_NAME)"

echo "==> [2/6] Menyalakan kandidat di 127.0.0.1:$NEW_PORT"
docker rm -f "$NEW_NAME" > /dev/null 2>&1 || true
docker run -d \
  --name "$NEW_NAME" \
  --restart unless-stopped \
  -p "127.0.0.1:$NEW_PORT:8080" \
  -e APP_VERSION="$VERSION" \
  -e DEPLOYED_BY="$DEPLOYED_BY" \
  -e SIMULATE_BROKEN_RELEASE="$SIMULATE_BROKEN" \
  "$IMAGE" > /dev/null

echo "==> [3/6] Healthcheck kandidat: http://localhost:$NEW_PORT/healthz"
if ! wait_for_200 "http://localhost:$NEW_PORT/healthz" 20; then
  echo "[AUTO-ROLLBACK TRIGGERED] Kandidat baru gagal healthcheck (HTTP $LAST_CODE)!"
  echo "--- log kandidat ---"
  docker logs --tail 30 "$NEW_NAME" || true
  docker rm -f "$NEW_NAME" > /dev/null 2>&1 || true
  echo "Versi produksi lama tetap berjalan (Nginx tidak diubah)."
  exit 1
fi
echo "    Kandidat sehat."

echo "==> [4/6] Mengalihkan upstream Nginx ke port $NEW_PORT"
cp -f "$UPSTREAM_CONF" /tmp/upstream.conf.bak 2>/dev/null || true
write_upstream "$NEW_PORT"
if ! sudo -n "$NGINX_BIN" -t; then
  echo "[AUTO-ROLLBACK TRIGGERED] Konfigurasi Nginx baru tidak valid!"
  cp -f /tmp/upstream.conf.bak "$UPSTREAM_CONF" 2>/dev/null || true
  docker rm -f "$NEW_NAME" > /dev/null 2>&1 || true
  exit 1
fi
echo "--- isi $UPSTREAM_CONF ---"
cat "$UPSTREAM_CONF"
sudo -n "$NGINX_BIN" -s reload
echo "    nginx -s reload selesai."

echo "==> [5/6] Verifikasi lewat Nginx: http://localhost/healthz"
if ! wait_for_200 "http://localhost/healthz" 10; then
  echo "[AUTO-ROLLBACK TRIGGERED] Produksi lewat Nginx gagal (HTTP $LAST_CODE)!"
  if [ -f /tmp/upstream.conf.bak ]; then
    cp -f /tmp/upstream.conf.bak "$UPSTREAM_CONF"
    sudo -n "$NGINX_BIN" -s reload || true
    echo "Upstream dikembalikan ke konfigurasi sebelumnya."
  fi
  docker rm -f "$NEW_NAME" > /dev/null 2>&1 || true
  exit 1
fi

echo "==> [6/6] Mematikan container versi lama (lalu lintas sudah pindah)"
if [ -n "$ACTIVE_PORT" ]; then
  docker rm -f "$OLD_NAME" > /dev/null 2>&1 || true
fi
docker rm -f "$LEGACY_NAME" > /dev/null 2>&1 || true

echo "==> Deploy sukses. Respons produksi (via Nginx port 80):"
curl -s "http://localhost/healthz"
echo
echo "==> Container aktif:"
docker ps --filter "name=campus-room" --format 'table {{.Names}}\t{{.Image}}\t{{.Ports}}\t{{.Status}}'

echo "==> Pembersihan disk: hapus image tidak terpakai (lebih dari 24 jam)"
docker image prune -af --filter "until=24h"
echo "==> Image yang tersisa di server:"
docker images
echo "==> Penggunaan disk:"
df -h /