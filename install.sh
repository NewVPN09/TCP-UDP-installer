#!/usr/bin/env bash
# Universal OpenVPN Installer (FIXED & MODERN)
# OpenVPN TCP 1194 + UDP 110 + stunnel 443 + Squid 8080 + WebSocket 80
# PAM authentication (Linux users)
# Debian / Ubuntu (OpenVPN >= 2.5)

set -euo pipefail

# ================= COLORS =================
GREEN="\033[1;32m"
WHITE="\033[1;37m"
RED="\033[1;31m"
NC="\033[0m"

msg() { echo -e "${GREEN}==>${NC} $1"; }
die() { echo -e "${RED}ERROR:${NC} $1"; exit 1; }

# ================= ROOT =================
[[ $EUID -eq 0 ]] || die "Run as root"

# ================= TIMEZONE =================
ln -sf /usr/share/zoneinfo/Asia/Manila /etc/localtime

# ================= NIC DETECT =================
NIC=$(ip route get 8.8.8.8 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}')
[[ -n "${NIC:-}" ]] || die "Cannot detect network interface"
msg "NIC: $NIC"

# ================= PACKAGES =================
export DEBIAN_FRONTEND=noninteractive
apt update -y
apt install -y \
  openvpn easy-rsa stunnel4 squid \
  python3 screen iptables-persistent \
  fail2ban curl net-tools lsof \
  apache2 php

# ================= PAM PLUGIN =================
for p in \
  /usr/lib/openvpn/openvpn-plugin-auth-pam.so \
  /usr/lib/x86_64-linux-gnu/openvpn/plugins/openvpn-plugin-auth-pam.so \
  /usr/lib/aarch64-linux-gnu/openvpn/plugins/openvpn-plugin-auth-pam.so
do [[ -f "$p" ]] && PLUGIN="$p" && break; done

[[ -n "${PLUGIN:-}" ]] || die "PAM plugin not found"
msg "PAM plugin: $PLUGIN"

# ================= IP =================
MYIP=$(curl -s ipv4.icanhazip.com || echo 0.0.0.0)
msg "Public IP: $MYIP"

# ================= DIRECTORIES =================
mkdir -p /etc/openvpn/{server,keys,log,login,script}

# ================= CERTIFICATES =================
msg "Installing certificates"

cat >/etc/openvpn/keys/ca.crt <<'EOF'
PASTE_YOUR_CA_CERT_HERE
EOF

cat >/etc/openvpn/keys/server.crt <<'EOF'
PASTE_YOUR_SERVER_CERT_HERE
EOF

cat >/etc/openvpn/keys/server.key <<'EOF'
PASTE_YOUR_SERVER_KEY_HERE
EOF

cat >/etc/openvpn/keys/dh2048.pem <<'EOF'
PASTE_YOUR_DH_HERE
EOF

chmod 600 /etc/openvpn/keys/server.key

# ================= OPENVPN TCP =================
cat >/etc/openvpn/server/server.conf <<EOF
port 1194
proto tcp
dev tun
server 172.20.0.0 255.255.0.0
duplicate-cn
keepalive 10 180
persist-key
persist-tun
ca /etc/openvpn/keys/ca.crt
cert /etc/openvpn/keys/server.crt
key /etc/openvpn/keys/server.key
dh /etc/openvpn/keys/dh2048.pem
verify-client-cert none
username-as-common-name
plugin $PLUGIN login
push "redirect-gateway def1"
push "dhcp-option DNS 8.8.8.8"
cipher AES-128-CBC
status /var/log/openvpn-status-tcp.log
log-append /var/log/openvpn-tcp.log
verb 3
EOF

# ================= OPENVPN UDP =================
cat >/etc/openvpn/server/server1.conf <<EOF
port 110
proto udp
dev tun
server 172.30.0.0 255.255.0.0
duplicate-cn
keepalive 10 180
persist-key
persist-tun
ca /etc/openvpn/keys/ca.crt
cert /etc/openvpn/keys/server.crt
key /etc/openvpn/keys/server.key
dh /etc/openvpn/keys/dh2048.pem
verify-client-cert none
username-as-common-name
plugin $PLUGIN login
push "redirect-gateway def1"
push "dhcp-option DNS 8.8.8.8"
cipher AES-128-CBC
status /var/log/openvpn-status-udp.log
log-append /var/log/openvpn-udp.log
verb 3
EOF

# ================= SYSCTL =================
msg "Applying sysctl"
cat >/etc/sysctl.d/99-openvpn.conf <<EOF
net.ipv4.ip_forward=1
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
sysctl --system

# ================= FIREWALL =================
msg "Configuring firewall"
iptables -t nat -A POSTROUTING -s 172.20.0.0/16 -o "$NIC" -j MASQUERADE
iptables -t nat -A POSTROUTING -s 172.30.0.0/16 -o "$NIC" -j MASQUERADE
iptables-save > /etc/iptables/rules.v4

# ================= SQUID =================
cat >/etc/squid/squid.conf <<EOF
http_port 8080
acl local src $MYIP/32
http_access allow local
http_access deny all
EOF
systemctl enable --now squid

# ================= STUNNEL =================
sed -i 's/ENABLED=0/ENABLED=1/' /etc/default/stunnel4

cat >/etc/stunnel/stunnel.conf <<EOF
cert=/etc/stunnel/stunnel.pem
client=no
[openvpn]
accept=443
connect=127.0.0.1:1194
EOF

systemctl enable --now stunnel4

# ================= WEBSOCKET =================
install -m 755 /dev/stdin /usr/local/bin/wsproxy <<'PY'
#!/usr/bin/env python3
import socket,select
s=socket.socket();s.bind(('0.0.0.0',80));s.listen(5)
while True:
 c,_=s.accept();t=socket.socket();t.connect(('127.0.0.1',1194))
 c.send(b'HTTP/1.1 101 Switching Protocols\r\n\r\n')
 while True:
  r,_ ,_=select.select([c,t],[],[])
  for x in r:
   d=x.recv(4096)
   if not d: exit()
   (t if x is c else c).send(d)
PY

screen -dmS ws python3 /usr/local/bin/wsproxy

# ================= APACHE =================
sed -i 's/^Listen 80$/Listen 81/' /etc/apache2/ports.conf
systemctl restart apache2

# ================= CLIENT OVPN =================
cat >/var/www/html/client.ovpn <<EOF
client
dev tun
proto tcp
remote $MYIP 1194
auth-user-pass
cipher AES-128-CBC
<ca>
$(cat /etc/openvpn/keys/ca.crt)
</ca>
EOF

# ================= ENABLE =================
systemctl enable openvpn-server@server
systemctl enable openvpn-server@server1
systemctl restart openvpn-server@server
systemctl restart openvpn-server@server1

msg "INSTALLATION COMPLETE"
msg "Run: menu (optional)"
