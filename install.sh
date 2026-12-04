#!/usr/bin/env bash
set -euo pipefail

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  echo "Ejecuta como root: sudo bash $0"
  exit 1
fi

PORT="${PORT:-1707}"
UPSTREAM_HOST="${UPSTREAM_HOST:-127.0.0.1}"
UPSTREAM_PORT="${UPSTREAM_PORT:-1706}"
INSTALL_DIR="/opt/udpx"
CONFIG_DIR="/etc/udpx"
SERVICE_NAME="udpx-server"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || pwd)"

REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/JotchuaST/UDPX/main}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

fetch_file() {
  local name="$1" dest="$2"
  if [ -f "${SCRIPT_DIR}/${name}" ]; then
    cp "${SCRIPT_DIR}/${name}" "$dest"
    return 0
  fi
  case "$REPO_RAW" in
    *TU_USUARIO*) echo "Configura REPO_RAW con la URL raw de tu repo de GitHub."; return 1 ;;
  esac
  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y -q curl
    elif command -v yum >/dev/null 2>&1; then
      yum install -y -q curl
    fi
  fi
  echo "Descargando ${name}..."
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "${REPO_RAW}/${name}" -o "$dest" || return 1
  else
    wget -qO "$dest" "${REPO_RAW}/${name}" || return 1
  fi
  [ -s "$dest" ] || return 1
}

# ---- OpenVPN (servidor + archivo .ovpn del cliente) ----
INSTALL_OPENVPN="${INSTALL_OPENVPN:-1}"          # 0 = no instalar OpenVPN
VPN_USER="${VPN_USER:-udpx}"                     # usuario inicial
VPN_PASS="${VPN_PASS:-}"                         # vacio = se genera uno
VPN_SUBNET="${VPN_SUBNET:-10.8.0.0}"             # red interna del tunel (/24)
PUBLIC_HOST="${PUBLIC_HOST:-}"                   # host/IP que ira en el .ovpn
HWID="${HWID:-test-device-001}"                  # valor de # udpa-hwid
OVPN_DIR="${OVPN_DIR:-/etc/openvpn/udpx}"
OVPN_CLIENT_FILE="${CONFIG_DIR}/udpx-client.ovpn"
OVPN_INFO="${CONFIG_DIR}/openvpn.info"
CREDS_FILE="${CONFIG_DIR}/credentials.txt"

gen_pki() {
  mkdir -p "${OVPN_DIR}/private"
  chmod 755 "${OVPN_DIR}"
  chmod 700 "${OVPN_DIR}/private"

  if [ ! -f "${OVPN_DIR}/ca.crt" ]; then
    echo "Generando CA y certificado del servidor..."
    openssl genrsa -out "${OVPN_DIR}/private/ca.key" 2048 2>/dev/null
    openssl req -x509 -new -nodes -key "${OVPN_DIR}/private/ca.key" -sha256 -days 3650 \
      -subj "/CN=UDPX-CA" \
      -addext "basicConstraints=critical,CA:TRUE" \
      -addext "keyUsage=critical,keyCertSign,cRLSign" \
      -out "${OVPN_DIR}/ca.crt"

    openssl genrsa -out "${OVPN_DIR}/server.key" 2048 2>/dev/null
    chmod 600 "${OVPN_DIR}/server.key"
    openssl req -new -key "${OVPN_DIR}/server.key" -subj "/CN=udpx-server" \
      -out "${OVPN_DIR}/private/server.csr"
    cat > "${OVPN_DIR}/private/server.ext" <<EXT
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
EXT
    openssl x509 -req -in "${OVPN_DIR}/private/server.csr" \
      -CA "${OVPN_DIR}/ca.crt" -CAkey "${OVPN_DIR}/private/ca.key" \
      -CAcreateserial -CAserial "${OVPN_DIR}/private/ca.srl" \
      -out "${OVPN_DIR}/server.crt" -days 3650 -sha256 \
      -extfile "${OVPN_DIR}/private/server.ext" 2>/dev/null
  fi

  if [ ! -f "${OVPN_DIR}/dh.pem" ]; then
    echo "Generando parametros DH 2048 (puede tardar un momento)..."
    openssl dhparam -out "${OVPN_DIR}/dh.pem" 2048 2>/dev/null
  fi

  if [ ! -f "${OVPN_DIR}/ta.key" ]; then
    openvpn --genkey secret "${OVPN_DIR}/ta.key" >/dev/null 2>&1 \
      || openvpn --genkey --secret "${OVPN_DIR}/ta.key" >/dev/null 2>&1 \
      || {
        echo "-----BEGIN OpenVPN Static key V1-----"
        openssl rand -hex 256 | fold -w 32
        echo "-----END OpenVPN Static key V1-----"
      } > "${OVPN_DIR}/ta.key"
    chmod 600 "${OVPN_DIR}/ta.key"
  fi
}

gen_users() {
  if [ -f "${OVPN_DIR}/users" ]; then
    return 0
  fi
  if ! [[ "$VPN_USER" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    echo "VPN_USER invalido (solo letras, numeros, _ . -)"
    exit 1
  fi
  [ -n "$VPN_PASS" ] || VPN_PASS="$(openssl rand -hex 8)"
  local salt hash
  salt="$(openssl rand -hex 8)"
  hash="$(printf '%s%s' "$salt" "$VPN_PASS" | sha256sum | awk '{print $1}')"
  printf '%s:%s:%s\n' "$VPN_USER" "$salt" "$hash" > "${OVPN_DIR}/users"
  chown "root:${OVPN_GROUP}" "${OVPN_DIR}/users"
  chmod 640 "${OVPN_DIR}/users"

  mkdir -p "${CONFIG_DIR}"
  printf 'usuario=%s\npassword=%s\n' "$VPN_USER" "$VPN_PASS" > "${CREDS_FILE}"
  chmod 600 "${CREDS_FILE}"
}

write_auth_script() {
  cat > "${OVPN_DIR}/auth.sh" <<'AUTH'
#!/bin/bash
# Verifica usuario/password contra el archivo "users" (user:salt:sha256(salt+pass))
USERS_FILE="$(dirname "$0")/users"
[ -n "${username:-}" ] && [ -n "${password:-}" ] || exit 1
line="$(awk -F: -v u="$username" '$1==u {print; exit}' "$USERS_FILE")"
[ -n "$line" ] || exit 1
salt="$(echo "$line" | cut -d: -f2)"
hash="$(echo "$line" | cut -d: -f3)"
calc="$(printf '%s%s' "$salt" "$password" | sha256sum | awk '{print $1}')"
[ "$calc" = "$hash" ] && exit 0
exit 1
AUTH
  chmod 755 "${OVPN_DIR}/auth.sh"
}

write_server_conf() {
  if systemctl list-unit-files 2>/dev/null | grep -q '^openvpn-server@'; then
    OVPN_CONF="/etc/openvpn/server/udpx.conf"
    OVPN_SERVICE="openvpn-server@udpx"
  else
    OVPN_CONF="/etc/openvpn/udpx.conf"
    OVPN_SERVICE="openvpn@udpx"
  fi
  mkdir -p "$(dirname "$OVPN_CONF")"
  cat > "$OVPN_CONF" <<CONF
# OpenVPN servidor para UDPX (solo escucha en local; UDPX reenvia aqui)
local 127.0.0.1
port ${UPSTREAM_PORT}
proto udp
dev tun
topology subnet
server ${VPN_SUBNET} 255.255.255.0

ca ${OVPN_DIR}/ca.crt
cert ${OVPN_DIR}/server.crt
key ${OVPN_DIR}/server.key
dh ${OVPN_DIR}/dh.pem
tls-auth ${OVPN_DIR}/ta.key 0

verify-client-cert none
username-as-common-name
script-security 3
auth-user-pass-verify ${OVPN_DIR}/auth.sh via-env

auth SHA256
cipher AES-256-CBC
data-ciphers AES-256-CBC
data-ciphers-fallback AES-256-CBC
tls-version-min 1.2
reneg-sec 0

push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 1.1.1.1"
push "dhcp-option DNS 8.8.8.8"

keepalive 10 120
persist-key
persist-tun
user nobody
group ${OVPN_GROUP}
status /var/log/openvpn-udpx-status.log
verb 3
CONF
}

setup_nat() {
  local iface ipt
  iface="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
  ipt="$(command -v iptables || true)"

  echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-udpx.conf
  sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true

  if [ -z "$iface" ] || [ -z "$ipt" ]; then
    echo "AVISO: no se pudo configurar NAT (interfaz o iptables no encontrados)."
    return 0
  fi

  cat > /etc/systemd/system/udpx-nat.service <<NAT
[Unit]
Description=UDPX NAT para la red del tunel OpenVPN
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c '${ipt} -t nat -C POSTROUTING -s ${VPN_SUBNET}/24 -o ${iface} -j MASQUERADE 2>/dev/null || ${ipt} -t nat -A POSTROUTING -s ${VPN_SUBNET}/24 -o ${iface} -j MASQUERADE; ${ipt} -C FORWARD -s ${VPN_SUBNET}/24 -j ACCEPT 2>/dev/null || ${ipt} -I FORWARD 1 -s ${VPN_SUBNET}/24 -j ACCEPT; ${ipt} -C FORWARD -d ${VPN_SUBNET}/24 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || ${ipt} -I FORWARD 1 -d ${VPN_SUBNET}/24 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT'
ExecStop=/bin/sh -c '${ipt} -t nat -D POSTROUTING -s ${VPN_SUBNET}/24 -o ${iface} -j MASQUERADE 2>/dev/null || true; ${ipt} -D FORWARD -s ${VPN_SUBNET}/24 -j ACCEPT 2>/dev/null || true; ${ipt} -D FORWARD -d ${VPN_SUBNET}/24 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
NAT
  systemctl daemon-reload
  systemctl enable --now udpx-nat >/dev/null 2>&1 || true

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
    ufw route allow from "${VPN_SUBNET}/24" to any >/dev/null 2>&1 || true
  fi
}

build_client_ovpn() {
  local host
  host="${PUBLIC_HOST:-$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')}"
  [ -n "$host" ] || host="<IP_VPS>"
  mkdir -p "${CONFIG_DIR}"
  cat > "${OVPN_CLIENT_FILE}" <<OVPN
client
dev tun
proto udp
# udpa-hwid=${HWID}
# udpa-mode=secure
# udpa-decoy=dns
# udpa-port=${PORT}
# udpa-server-public-key=${PUBKEY}


remote ${host} ${UPSTREAM_PORT}

resolv-retry infinite
nobind
persist-key
persist-tun

remote-cert-tls server

auth-user-pass

auth SHA256
cipher AES-256-CBC
data-ciphers AES-256-CBC
data-ciphers-fallback AES-256-CBC

disable-dco

tun-mtu 1500
tun-mtu-extra 32
mssfix 1336

reneg-sec 0

rcvbuf 1048576
sndbuf 1048576

tls-client
tls-version-min 1.2
tls-cipher TLS-DHE-RSA-WITH-AES-128-GCM-SHA256

key-direction 1

connect-retry 10
fast-io

verb 3
mute 20

<ca>
$(cat "${OVPN_DIR}/ca.crt")
</ca>

<tls-auth>
$(cat "${OVPN_DIR}/ta.key")
</tls-auth>
OVPN
  chmod 600 "${OVPN_CLIENT_FILE}"
  if [ -d /root ]; then
    cp -f "${OVPN_CLIENT_FILE}" /root/udpx-client.ovpn
    chmod 600 /root/udpx-client.ovpn
  fi
}

install_openvpn() {
  if [ "$UPSTREAM_HOST" != "127.0.0.1" ] && [ "$UPSTREAM_HOST" != "localhost" ]; then
    echo "UPSTREAM_HOST=${UPSTREAM_HOST} no es local: se omite la instalacion de OpenVPN."
    return 0
  fi

  if ! command -v openvpn >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
    echo "Instalando OpenVPN..."
    if command -v apt-get >/dev/null 2>&1; then
      apt-get update -qq
      DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openvpn openssl iptables
    elif command -v dnf >/dev/null 2>&1; then
      dnf install -y -q epel-release || true
      dnf install -y -q openvpn openssl iptables-nft || dnf install -y -q openvpn openssl iptables
    elif command -v yum >/dev/null 2>&1; then
      yum install -y -q epel-release || true
      yum install -y -q openvpn openssl iptables
    else
      echo "No se pudo instalar OpenVPN: gestor de paquetes no soportado."
      return 1
    fi
  fi

  OVPN_GROUP="nogroup"
  getent group nogroup >/dev/null 2>&1 || OVPN_GROUP="nobody"

  gen_pki
  gen_users
  write_auth_script
  write_server_conf
  setup_nat
  build_client_ovpn

  cat > "${OVPN_INFO}" <<INFO
OVPN_SERVICE=${OVPN_SERVICE}
OVPN_PORT=${UPSTREAM_PORT}
OVPN_CONF=${OVPN_CONF}
OVPN_DIR=${OVPN_DIR}
OVPN_FILE=${OVPN_CLIENT_FILE}
INFO

  systemctl enable "${OVPN_SERVICE}" >/dev/null 2>&1 || true
  systemctl restart "${OVPN_SERVICE}" || true
  sleep 2
  if systemctl is-active --quiet "${OVPN_SERVICE}"; then
    OVPN_OK=1
  else
    OVPN_OK=0
  fi
}

# ---------------- UDPX ----------------

if ! fetch_file "udpx_server.py" "${TMP_DIR}/udpx_server.py"; then
  echo "No se pudo obtener udpx_server.py (ni local ni desde ${REPO_RAW})"
  exit 1
fi

if ! python3 -c "import cryptography" >/dev/null 2>&1; then
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3 python3-cryptography
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q python3 python3-cryptography
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q python3 python3-cryptography
  else
    python3 -m pip install --no-input cryptography
  fi
fi

mkdir -p "${INSTALL_DIR}" "${CONFIG_DIR}"
install -m 0755 "${TMP_DIR}/udpx_server.py" "${INSTALL_DIR}/udpx_server.py"

# Menu de administracion: comando "udpx-menu"
if fetch_file "udpx-menu.sh" "${TMP_DIR}/udpx-menu.sh"; then
  install -m 0755 "${TMP_DIR}/udpx-menu.sh" "${INSTALL_DIR}/udpx-menu.sh"
  ln -sf "${INSTALL_DIR}/udpx-menu.sh" /usr/local/bin/udpx-menu
else
  echo "AVISO: no se pudo obtener udpx-menu.sh; el menu no se instalo."
fi

PUBKEY="$(python3 "${INSTALL_DIR}/udpx_server.py" --key-file "${CONFIG_DIR}/server_key.json" --print-pubkey)"

cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=UDPX/UDPA Protocol Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/python3 ${INSTALL_DIR}/udpx_server.py --listen 0.0.0.0 --port ${PORT} --upstream-host ${UPSTREAM_HOST} --upstream-port ${UPSTREAM_PORT} --key-file ${CONFIG_DIR}/server_key.json
Restart=always
RestartSec=3
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
  ufw allow "${PORT}/udp" >/dev/null || true
fi

systemctl daemon-reload
systemctl enable --now "${SERVICE_NAME}"

OVPN_OK=""
if [ "$INSTALL_OPENVPN" = "1" ]; then
  install_openvpn
fi

SERVER_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' || hostname -I | awk '{print $1}')"

echo ""
echo "UDPX instalado y activo."
echo "Host       : ${SERVER_IP:-<IP_VPS>}"
echo "UDPA Port  : ${PORT}"
echo "Public Key : ${PUBKEY}"
echo "Upstream   : ${UPSTREAM_HOST}:${UPSTREAM_PORT}"
echo "Estado     : systemctl status ${SERVICE_NAME} --no-pager"
[ -x /usr/local/bin/udpx-menu ] && echo "Menu       : sudo udpx-menu"

if [ -f "${OVPN_CLIENT_FILE}" ]; then
  echo ""
  if [ "${OVPN_OK}" = "1" ]; then
    echo "OpenVPN instalado y activo (${OVPN_SERVICE}) en 127.0.0.1:${UPSTREAM_PORT}/udp"
  else
    echo "OpenVPN instalado pero NO arranco. Revisa: journalctl -u ${OVPN_SERVICE} -n 30 --no-pager"
  fi
  echo "Archivo OVPN: ${OVPN_CLIENT_FILE} (copia: /root/udpx-client.ovpn)"
  if [ -f "${CREDS_FILE}" ]; then
    echo "Usuario     : $(grep -m1 '^usuario=' "${CREDS_FILE}" | cut -d= -f2-)"
    echo "Password    : $(grep -m1 '^password=' "${CREDS_FILE}" | cut -d= -f2-)"
  fi
  echo ""
  echo "========== COPIAR PERFIL OVPN =========="
  cat "${OVPN_CLIENT_FILE}"
  echo ""
  echo "=========== FIN PERFIL OVPN ============"
fi
