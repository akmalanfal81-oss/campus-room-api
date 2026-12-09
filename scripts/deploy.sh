#!/usr/bin/env bash
# Dijalankan DI SERVER TARGET (via SSH dari GitHub Actions runner).
# Pemakaian: bash -s -- <IMAGE_URI> <VERSION> <SIMULATE_BROKEN:true|false> <DEPLOYED_BY>
# Strategi: Health-Gated Swap + Auto-Rollback.
set -euo pipefail

IMAGE="$1"
VERSION="$2"
SIMULATE_BROKEN="${3:-false}"
DEPLOYED_BY="${4:-Praktikan-MK40-UNDIKNAS}"

PROD_NAME="campus-room-prod"
CAND_NAME="campus-room-candidate"
PROD_PORT=8080
CAND_PORT=8081

http_code() {
  curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$1" || true
}

wait_for_200() {
  local url="$1" tries="${2:-20}" code="000"
  for i in $(seq 1 "$tries"); do
    code="$(http_code "$url")"
    echo "  percobaan $i/$tries -> HTTP $code"
    if [ "$code" = "200" ]; then return 0; fi
    sleep 2
  done
  LAST_CODE="$code"
  return 1
}

run_container() { # name host_port image version simulate
  docker run -d \
    --name "$1" \
    --restart unless-stopped \
    -p "$2:8080" \
    -e APP_VERSION="$4" \
    -e DEPLOYED_BY="$DEPLOYED_BY" \
    -e SIMULATE_BROKEN_RELEASE="$5" \
    "$3" > /dev/null
}

echo "==> [1/5] Menarik image: $IMAGE"
docker pull "$IMAGE"

# Simpan image produksi saat ini (untuk rollback pasca-swap)
PREV_IMAGE="$(docker inspect -f '{{.Config.Image}}' "$PROD_NAME" 2>/dev/null || true)"
PREV_VERSION="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$PROD_NAME" 2>/dev/null | sed -n 's/^APP_VERSION=//p' || true)"
echo "    Image produksi saat ini: ${PREV_IMAGE:-<belum ada>} (versi: ${PREV_VERSION:-n/a})"

echo "==> [2/5] Menyalakan kandidat di port $CAND_PORT"
docker rm -f "$CAND_NAME" > /dev/null 2>&1 || true
run_container "$CAND_NAME" "$CAND_PORT" "$IMAGE" "$VERSION" "$SIMULATE_BROKEN"

echo "==> [3/5] Healthcheck kandidat: http://localhost:$CAND_PORT/healthz"
LAST_CODE="000"
if ! wait_for_200 "http://localhost:$CAND_PORT/healthz" 20; then
  echo "[AUTO-ROLLBACK TRIGGERED] Kandidat baru gagal healthcheck (HTTP $LAST_CODE)!"
  echo "--- log kandidat ---"
  docker logs --tail 30 "$CAND_NAME" || true
  docker rm -f "$CAND_NAME" > /dev/null 2>&1 || true
  echo "Versi produksi lama tetap berjalan: ${PREV_IMAGE:-<tidak ada>}"
  exit 1
fi
echo "    Kandidat sehat."

echo "==> [4/5] Swap: kandidat -> produksi (port $PROD_PORT)"
docker rm -f "$CAND_NAME" > /dev/null 2>&1 || true
docker rm -f "$PROD_NAME" > /dev/null 2>&1 || true
run_container "$PROD_NAME" "$PROD_PORT" "$IMAGE" "$VERSION" "false"

echo "==> [5/5] Verifikasi produksi: http://localhost:$PROD_PORT/healthz"
LAST_CODE="000"
if ! wait_for_200 "http://localhost:$PROD_PORT/healthz" 20; then
  echo "[AUTO-ROLLBACK TRIGGERED] Produksi baru gagal setelah swap (HTTP $LAST_CODE)!"
  docker rm -f "$PROD_NAME" > /dev/null 2>&1 || true
  if [ -n "$PREV_IMAGE" ]; then
    echo "Mengembalikan versi sebelumnya: $PREV_IMAGE"
    run_container "$PROD_NAME" "$PROD_PORT" "$PREV_IMAGE" "${PREV_VERSION:-previous}" "false"
  fi
  exit 1
fi

echo "==> Deploy sukses. Respons produksi:"
curl -s "http://localhost:$PROD_PORT/healthz"
echo
echo "==> Container aktif:"
docker ps --filter "name=campus-room" --format 'table {{.Names}}\t{{.Image}}\t{{.Ports}}\t{{.Status}}'

echo "==> Pembersihan disk: hapus image tidak terpakai (lebih dari 24 jam)"
docker image prune -af --filter "until=24h"
echo "==> Image yang tersisa di server:"
docker images
echo "==> Penggunaan disk:"
df -h /