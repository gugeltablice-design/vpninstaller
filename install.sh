#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: sudo bash $0"
  exit 1
fi

require_cmd() { command -v "$1" >/dev/null 2>&1; }

get_default_iface() {
  ip route show default 0.0.0.0/0 | awk '{print $5}' | head -n1
}

get_public_ip() {
  if require_cmd curl; then
    curl -fsS https://api.ipify.org || true
  elif require_cmd wget; then
    wget -qO- https://api.ipify.org || true
  else
    echo ""
  fi
}

enable_ip_forward() {
  sysctl -w net.ipv4.ip_forward=1 >/dev/null
  if [[ -f /etc/sysctl.conf ]]; then
    if ! grep -q "^net.ipv4.ip_forward=1" /etc/sysctl.conf; then
      sed -i '/^net.ipv4.ip_forward/d' /etc/sysctl.conf || true
      echo "net.ipv4.ip_forward=1" >> /etc/sysctl.conf
    fi
  fi
}

ensure_ufw() {
  apt-get update -y
  apt-get install -y ufw
  ufw --force enable
}

backup_file() {
  local f="$1"
  if [[ -f "$f" ]]; then
    cp -a "$f" "${f}.bak.$(date +%Y%m%d%H%M%S)"
  fi
}

configure_ufw_nat() {
  local iface="$1"
  local vpn_cidr="$2"

  backup_file /etc/ufw/before.rules

  if ! grep -q "### VPN-INSTALLER NAT START" /etc/ufw/before.rules; then
    sed -i "1i\
### VPN-INSTALLER NAT START\
*nat\
:POSTROUTING ACCEPT [0:0]\
-A POSTROUTING -s ${vpn_cidr} -o ${iface} -j MASQUERADE\
COMMIT\
### VPN-INSTALLER NAT END\
" /etc/ufw/before.rules
  else
    sed -i "s|-A POSTROUTING -s .* -o .* -j MASQUERADE|-A POSTROUTING -s ${vpn_cidr} -o ${iface} -j MASQUERADE|g" /etc/ufw/before.rules
  fi

  backup_file /etc/default/ufw
  sed -i 's/^DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw || true

  ufw reload
}

install_wireguard() {
  apt-get update -y
  apt-get install -y wireguard qrencode

  iface="$(get_default_iface)"
  [[ -z "$iface" ]] && read -r -p "Interface: " iface

  wg_port="51820"
  wg_net="10.8.0.0/24"
  client_name="client1"

  read -r -p "WireGuard port [51820]: " v; wg_port="${v:-$wg_port}"
  read -r -p "Subnet [10.8.0.0/24]: " v; wg_net="${v:-$wg_net}"
  read -r -p "Client name [client1]: " v; client_name="${v:-$client_name}"

  pubip="$(get_public_ip)"
  endpoint="${pubip}"
  [[ -z "$endpoint" ]] && read -r -p "Endpoint (IP/domain): " endpoint

  enable_ip_forward
  ensure_ufw

  umask 077
  mkdir -p /etc/wireguard

  server_priv="$(wg genkey)"
  server_pub="$(printf "%s" "$server_priv" | wg pubkey)"
  client_priv="$(wg genkey)"
  client_pub="$(printf "%s" "$client_priv" | wg pubkey)"
  psk="$(wg genpsk)"

  base="${wg_net%/*}"
  server_ip="${base%.*}.1/24"
  client_ip="${base%.*}.2/32"

  cat > /etc/wireguard/wg0.conf <<EOF
[Interface]
Address = ${server_ip}
ListenPort = ${wg_port}
PrivateKey = ${server_priv}
PostUp = iptables -t nat -A POSTROUTING -s ${wg_net} -o ${iface} -j MASQUERADE
PostDown = iptables -t nat -D POSTROUTING -s ${wg_net} -o ${iface} -j MASQUERADE

[Peer]
PublicKey = ${client_pub}
PresharedKey = ${psk}
AllowedIPs = ${client_ip}
EOF

  mkdir -p /root/vpn-clients
  cat > /root/vpn-clients/${client_name}.conf <<EOF
[Interface]
PrivateKey = ${client_priv}
Address = ${client_ip}
DNS = 1.1.1.1

[Peer]
PublicKey = ${server_pub}
PresharedKey = ${psk}
Endpoint = ${endpoint}:${wg_port}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF

  ufw allow ${wg_port}/udp || true
  configure_ufw_nat "${iface}" "${wg_net}"

  systemctl enable wg-quick@wg0
  systemctl restart wg-quick@wg0

  qrencode -t ansiutf8 < /root/vpn-clients/${client_name}.conf || true
}

install_openvpn() {
  apt-get update -y
  apt-get install -y openvpn easy-rsa

  iface="$(get_default_iface)"
  [[ -z "$iface" ]] && read -r -p "Interface: " iface

  ovpn_port="1194"
  ovpn_proto="udp"
  client_name="client1"

  read -r -p "Port [1194]: " v; ovpn_port="${v:-$ovpn_port}"
  read -r -p "Protocol [udp]: " v; ovpn_proto="${v:-$ovpn_proto}"
  read -r -p "Client name [client1]: " v; client_name="${v:-$client_name}"

  pubip="$(get_public_ip)"
  endpoint="${pubip}"
  [[ -z "$endpoint" ]] && read -r -p "Endpoint (IP/domain): " endpoint

  enable_ip_forward
  ensure_ufw

  mkdir -p /etc/openvpn/easy-rsa
  cp -r /usr/share/easy-rsa/* /etc/openvpn/easy-rsa/
  cd /etc/openvpn/easy-rsa

  ./easyrsa init-pki
  EASYRSA_BATCH=1 ./easyrsa build-ca nopass
  EASYRSA_BATCH=1 ./easyrsa gen-dh
  EASYRSA_BATCH=1 ./easyrsa build-server-full server nopass
  EASYRSA_BATCH=1 ./easyrsa build-client-full ${client_name} nopass
  openvpn --genkey --secret ta.key

  mkdir -p /etc/openvpn/server
  cp pki/ca.crt pki/dh.pem ta.key pki/issued/server.crt pki/private/server.key /etc/openvpn/server/

  cat > /etc/openvpn/server/server.conf <<EOF
port ${ovpn_port}
proto ${ovpn_proto}
dev tun
ca ca.crt
cert server.crt
key server.key
dh dh.pem
server 10.9.0.0 255.255.255.0
push "redirect-gateway def1"
push "dhcp-option DNS 1.1.1.1"
tls-auth ta.key 0
cipher AES-256-GCM
auth SHA256
verb 3
EOF

  ufw allow ${ovpn_port}/${ovpn_proto} || true
  configure_ufw_nat "${iface}" "10.9.0.0/24"

  systemctl enable openvpn-server@server
  systemctl restart openvpn-server@server

  mkdir -p /root/vpn-clients
  cat > /root/vpn-clients/${client_name}.ovpn <<EOF
client
dev tun
proto ${ovpn_proto}
remote ${endpoint} ${ovpn_port}
persist-key
persist-tun
cipher AES-256-GCM
auth SHA256
remote-cert-tls server
verb 3
<ca>
$(cat pki/ca.crt)
</ca>
<cert>
$(sed -ne '/BEGIN CERTIFICATE/,$p' pki/issued/${client_name}.crt)
</cert>
<key>
$(cat pki/private/${client_name}.key)
</key>
<tls-auth>
$(cat ta.key)
</tls-auth>
key-direction 1
EOF
}

echo "1) WireGuard"
echo "2) OpenVPN"
read -r -p "Choose [1-2]: " c
case "$c" in
  1) install_wireguard ;;
  2) install_openvpn ;;
  *) echo "Invalid choice"; exit 1 ;;
esac
