#!/usr/bin/env bash
# Dijalankan SEKALI di server target sebagai root (Latihan Mandiri 1: Nginx).
# Memasang Nginx di port 80, membuat berkas upstream, dan memberi user 'deployer'
# izin terbatas (hanya `nginx -t` dan `nginx -s reload`).
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

echo "==> Memasang Nginx"
apt-get update -qq
apt-get install -y nginx

echo "==> Menulis konfigurasi"
rm -f /etc/nginx/sites-enabled/default

cat > /etc/nginx/conf.d/campus-room.conf <<'CONF'
server {
    listen 80 default_server;
    server_name _;

    location / {
        proxy_pass http://campus_room;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_connect_timeout 3s;
    }
}
CONF

if [ ! -f /etc/nginx/conf.d/upstream.conf ]; then
  printf 'upstream campus_room {\n    server 127.0.0.1:8081;\n}\n' > /etc/nginx/conf.d/upstream.conf
fi
# deployer boleh mengubah isi berkas upstream (tanpa sudo)
chown deployer:deployer /etc/nginx/conf.d/upstream.conf

echo "==> Izin sudo terbatas untuk deployer"
cat > /etc/sudoers.d/deployer-nginx <<'SUDO'
deployer ALL=(root) NOPASSWD: /usr/sbin/nginx -s reload, /usr/sbin/nginx -t
SUDO
chmod 440 /etc/sudoers.d/deployer-nginx
visudo -cf /etc/sudoers.d/deployer-nginx

echo "==> Firewall: buka port 80"
ufw allow 80/tcp

echo "==> Menjalankan Nginx"
nginx -t
systemctl enable --now nginx
systemctl reload nginx

echo "==> Selesai. Status:"
systemctl is-active nginx
cat /etc/nginx/conf.d/upstream.conf
ufw status