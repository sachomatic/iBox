#!/bin/sh
# Installs the iBox relay on a Debian/Ubuntu home server (run as root, from this folder):
#   sudo sh install.sh
# Then in iBox: Settings > Conversion server = http://<this server's LAN address>:8097
set -e
cd "$(dirname "$0")"
command -v ffmpeg >/dev/null || { apt-get update && apt-get install -y ffmpeg; }
id ibox-relay >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin ibox-relay
mkdir -p /opt/ibox-relay
install -m 755 ibox-relay.py /opt/ibox-relay/
install -m 644 ibox-relay.service ibox-curate.service ibox-curate.timer /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now ibox-relay.service ibox-curate.timer
systemctl start ibox-curate.service &
ip=$(hostname -I 2>/dev/null | awk '{print $1}')
echo "iBox relay running. In iBox: Settings > Conversion server = http://${ip:-<server address>}:8097"
echo "The cleaned channel list is being built (a few minutes): http://${ip:-<server address>}:8097/playlist/fr.m3u"
