#!/usr/bin/env bash
# UDPX SERVER - Menu avanzado de administracion
# Uso: sudo bash udpx-menu.sh

SERVICE_NAME="udpx-server"
UNIT="/etc/systemd/system/${SERVICE_NAME}.service"
INSTALL_DIR="/opt/udpx"
CONFIG_DIR="/etc/udpx"
KEY_FILE="${CONFIG_DIR}/server_key.json"
SCRIPT="${INSTALL_DIR}/udpx_server.py"
OVPN_INFO="${CONFIG_DIR}/openvpn.info"
CREDS_FILE="${CONFIG_DIR}/credentials.txt"
OVPN_FILE="${CONFIG_DIR}/udpx-client.ovpn"
OVPN_SERVICE=""
OVPN_PORT=""
# shellcheck disable=SC1090
[ -f "$OVPN_INFO" ] && . "$OVPN_INFO"

R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; B=$'\e[1m'; N=$'\e[0m'

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  echo "Ejecuta como root: sudo bash $0"; exit 1
fi
if [ ! -f "$UNIT" ]; then
  echo "No se encontro ${UNIT}. Ejecuta primero install.sh"; exit 1
fi

# ---------- helpers ----------
get_arg() {
  grep -m1 '^ExecStart=' "$UNIT" | awk -v f="$1" '{for(i=1;i<=NF;i++) if($i==f){print $(i+1); exit}}'
}
set_arg() {
  local flag="$1" value="$2"
  if grep -m1 '^ExecStart=' "$UNIT" | grep -q -- "${flag} "; then
    sed -i -E "/^ExecStart=/ s|(${flag} )[^ ]+|\1${value}|" "$UNIT"
  else
    sed -i -E "/^ExecStart=/ s|\$| ${flag} ${value}|" "$UNIT"
  fi
}
has_flag() { grep -m1 '^ExecStart=' "$UNIT" | grep -q -- " $1\( \|\$\)"; }

is_num()  { [[ "$1" =~ ^[0-9]+$ ]]; }
is_port() { is_num "$1" && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
pause()   { echo; read -rp "Enter para continuar..." _; }
confirm() { local a; read -rp "$1 [s/N]: " a; [[ "$a" =~ ^[sSyY]$ ]]; }

apply() {
  systemctl daemon-reload
  systemctl restart "$SERVICE_NAME"
  sleep 1
  if systemctl is-active --quiet "$SERVICE_NAME"; then
    echo "${G}Servicio reiniciado y activo.${N}"
  else
    echo "${R}El servicio no arranco.${N} Revisa: journalctl -u ${SERVICE_NAME} -n 30 --no-pager"
  fi
  refresh_ovpn >/dev/null 2>&1 || true
}

server_ip() {
  ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}'
}
pubkey() { python3 "$SCRIPT" --key-file "$KEY_FILE" --print-pubkey 2>/dev/null; }

ufw_active() { command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; }

state_label() {
  case "$1" in
    active)       echo "${G}ACTIVO${N}" ;;
    inactive)     echo "${Y}INACTIVO${N}" ;;
    failed)       echo "${R}FALLO${N}" ;;
    activating)   echo "${Y}INICIANDO${N}" ;;
    deactivating) echo "${Y}DETENIENDO${N}" ;;
    *)            echo "${R}${1:-DESCONOCIDO}${N}" ;;
  esac
}
udp_listening() { ss -ulnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$1\$"; }

# ---------- dashboard ----------
dashboard() {
  local state color up mode ovpn hs
  state="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null)"
  [ "$state" = "active" ] && color="$G" || color="$R"
  up="$(systemctl show "$SERVICE_NAME" -p ActiveEnterTimestamp --value 2>/dev/null)"
  has_flag --echo && mode="${Y}ECHO (pruebas)${N}" || mode="${G}Proxy -> upstream${N}"
  if ss -ulnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]$(get_arg --upstream-port)\$"; then
    ovpn="${G}escuchando${N}"
  else
    ovpn="${R}NADA escuchando en el puerto upstream${N}"
  fi
  hs="$(journalctl -u "$SERVICE_NAME" --since "$(systemctl show "$SERVICE_NAME" -p ActiveEnterTimestamp --value 2>/dev/null)" --no-pager 2>/dev/null | grep -c 'Handshake OK')"
  echo "${C}${B}=========== UDPX SERVER ===========${N}"
  echo " Estado         : $(state_label "$state")   (desde: ${up:-n/a})"
  echo " Modo           : ${mode}"
  echo " Escucha        : $(get_arg --listen):$(get_arg --port)/udp"
  echo " Upstream       : $(get_arg --upstream-host):$(get_arg --upstream-port)  [${ovpn}]"
  echo " Idle timeout   : $(get_arg --idle-timeout || true)s"
  echo " Handshakes     : ${hs:-0} desde el ultimo inicio"
  echo " IP del VPS     : $(server_ip)"
  echo " Clave publica  : $(pubkey)"
  echo "${C}${B}===================================${N}"
}

# ---------- servicio ----------
svc_menu() {
  while true; do
    clear; echo "${B}--- Control del servicio ---${N}"
    echo " 1) Iniciar"; echo " 2) Detener"; echo " 3) Reiniciar"
    echo " 4) Activar al arranque (enable)"; echo " 5) Desactivar al arranque (disable)"
    echo " 6) Ver systemctl status"; echo " 0) Volver"; echo
    read -rp "Opcion: " o; echo
    case "$o" in
      1) systemctl start "$SERVICE_NAME"; echo "Iniciado."; pause ;;
      2) systemctl stop "$SERVICE_NAME"; echo "Detenido."; pause ;;
      3) apply; pause ;;
      4) systemctl enable "$SERVICE_NAME" >/dev/null 2>&1; echo "Activado al arranque."; pause ;;
      5) systemctl disable "$SERVICE_NAME" >/dev/null 2>&1; echo "Desactivado del arranque."; pause ;;
      6) systemctl status "$SERVICE_NAME" --no-pager; pause ;;
      0) return ;;
      *) echo "Opcion invalida."; pause ;;
    esac
  done
}

# ---------- configuracion ----------
change_port() {
  local old new; old="$(get_arg --port)"
  read -rp "Nuevo puerto UDP [actual: ${old}]: " new
  is_port "$new" || { echo "Puerto invalido."; return; }
  set_arg --port "$new"
  if ufw_active; then
    ufw allow "${new}/udp" >/dev/null || true
    confirm "Cerrar el puerto anterior ${old}/udp en ufw?" && ufw delete allow "${old}/udp" >/dev/null 2>&1
  fi
  apply
}
change_listen() {
  local old new; old="$(get_arg --listen)"
  read -rp "Nueva IP de escucha [actual: ${old}] (0.0.0.0 = todas): " new
  [[ "$new" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { echo "IP invalida."; return; }
  set_arg --listen "$new"; apply
}
change_up_host() {
  local old new; old="$(get_arg --upstream-host)"
  read -rp "Nuevo host upstream [actual: ${old}]: " new
  { [ -z "$new" ] || [[ "$new" =~ [[:space:]] ]]; } && { echo "Host invalido."; return; }
  set_arg --upstream-host "$new"; apply
}
change_up_port() {
  local old new; old="$(get_arg --upstream-port)"
  read -rp "Nuevo puerto upstream [actual: ${old}]: " new
  is_port "$new" || { echo "Puerto invalido."; return; }
  set_arg --upstream-port "$new"; apply
}
change_idle() {
  local old new; old="$(get_arg --idle-timeout || true)"
  read -rp "Nuevo idle timeout en segundos [actual: ${old:-180}]: " new
  { is_num "$new" && [ "$new" -ge 1 ]; } || { echo "Valor invalido."; return; }
  set_arg --idle-timeout "$new"; apply
}
toggle_echo() {
  if has_flag --echo; then
    sed -i -E "/^ExecStart=/ s| --echo||" "$UNIT"; echo "Modo ECHO desactivado (vuelve a proxy)."
  else
    confirm "ECHO devuelve los paquetes y NO reenvia al upstream. Activar?" || return
    sed -i -E "/^ExecStart=/ s|\$| --echo|" "$UNIT"; echo "Modo ECHO activado."
  fi
  apply
}
cfg_menu() {
  while true; do
    clear; echo "${B}--- Configuracion ---${N}"
    echo " 1) Puerto de escucha"; echo " 2) IP de escucha"
    echo " 3) Host upstream"; echo " 4) Puerto upstream"
    echo " 5) Idle timeout"; echo " 6) Modo ECHO (on/off)"
    echo " 7) Ver linea ExecStart completa"; echo " 0) Volver"; echo
    read -rp "Opcion: " o; echo
    case "$o" in
      1) change_port; pause ;;  2) change_listen; pause ;;
      3) change_up_host; pause ;; 4) change_up_port; pause ;;
      5) change_idle; pause ;;  6) toggle_echo; pause ;;
      7) grep -m1 '^ExecStart=' "$UNIT"; pause ;;
      0) return ;;
      *) echo "Opcion invalida."; pause ;;
    esac
  done
}

# ---------- claves ----------
regen_key() {
  echo "${Y}Al regenerar la clave, TODOS los clientes deben actualizar la clave publica.${N}"
  confirm "Regenerar clave del servidor?" || return
  cp -a "$KEY_FILE" "${KEY_FILE}.bak.$(date +%Y%m%d-%H%M%S)"
  rm -f "$KEY_FILE"
  local pk; pk="$(pubkey)"
  [ -z "$pk" ] && { echo "${R}Error generando clave.${N}"; return; }
  echo "Nueva clave publica: ${G}${pk}${N}"
  apply
}
key_menu() {
  while true; do
    clear; echo "${B}--- Claves ---${N}"
    echo " 1) Ver clave publica"; echo " 2) Regenerar clave (con backup)"
    echo " 3) Ver info para el cliente"; echo " 0) Volver"; echo
    read -rp "Opcion: " o; echo
    case "$o" in
      1) echo "$(pubkey)"; pause ;;
      2) regen_key; pause ;;
      3) echo "Host                    : $(server_ip)"
         echo "# udpa-port             = $(get_arg --port)"
         echo "# udpa-server-public-key= $(pubkey)"
         echo "Upstream (OpenVPN)      : $(get_arg --upstream-host):$(get_arg --upstream-port)/udp"
         pause ;;
      0) return ;;
      *) echo "Opcion invalida."; pause ;;
    esac
  done
}

# ---------- logs ----------
log_menu() {
  while true; do
    clear; echo "${B}--- Logs ---${N}"
    echo " 1) En vivo (Ctrl+C para salir)"; echo " 2) Ultimas 50 lineas"
    echo " 3) Solo handshakes"; echo " 4) Solo errores/warnings"
    echo " 5) Sesiones expiradas"; echo " 0) Volver"; echo
    read -rp "Opcion: " o; echo
    case "$o" in
      1) journalctl -u "$SERVICE_NAME" -f -n 20 --no-pager ;;
      2) journalctl -u "$SERVICE_NAME" -n 50 --no-pager; pause ;;
      3) journalctl -u "$SERVICE_NAME" --no-pager | grep 'Handshake OK' | tail -40; pause ;;
      4) journalctl -u "$SERVICE_NAME" -p warning --no-pager | tail -40; pause ;;
      5) journalctl -u "$SERVICE_NAME" --no-pager | grep 'Expired idle' | tail -40; pause ;;
      0) return ;;
      *) echo "Opcion invalida."; pause ;;
    esac
  done
}

# ---------- diagnostico ----------
diag_menu() {
  while true; do
    clear; echo "${B}--- Diagnostico ---${N}"
    echo " 1) Puertos UDP en escucha (ss)"; echo " 2) Comprobar OpenVPN en el upstream"
    echo " 3) Estado del firewall (ufw)"; echo " 4) Uso de CPU/RAM del proceso"
    echo " 0) Volver"; echo
    read -rp "Opcion: " o; echo
    case "$o" in
      1) ss -ulnp | grep -E "$(get_arg --port)|$(get_arg --upstream-port)|State"; pause ;;
      2) local up; up="$(get_arg --upstream-port)"
         if ss -ulnH | awk '{print $4}' | grep -qE "[:.]${up}\$"; then
           echo "${G}Hay un servicio UDP escuchando en el puerto ${up}.${N}"
           ss -ulnp | grep -E "[:.]${up}\s" 
         else
           echo "${R}Nada escucha en UDP ${up}. Instala/configura OpenVPN (proto udp, port ${up}).${N}"
         fi; pause ;;
      3) if command -v ufw >/dev/null 2>&1; then ufw status verbose; else echo "ufw no instalado."; fi; pause ;;
      4) local pid; pid="$(systemctl show "$SERVICE_NAME" -p MainPID --value)"
         [ "${pid:-0}" -gt 0 ] && ps -o pid,pcpu,pmem,rss,etime,cmd -p "$pid" || echo "Servicio no esta corriendo."
         pause ;;
      0) return ;;
      *) echo "Opcion invalida."; pause ;;
    esac
  done
}

# ---------- mantenimiento ----------
backup_cfg() {
  local f="/root/udpx-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
  tar -czf "$f" "$UNIT" "$CONFIG_DIR" 2>/dev/null && echo "Backup creado: ${G}${f}${N}"
}
uninstall() {
  echo "${R}Esto elimina el servicio y los archivos de UDPX.${N}"
  confirm "Desinstalar udpx-server?" || return
  local port; port="$(get_arg --port)"
  systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1
  rm -f "$UNIT"; systemctl daemon-reload
  rm -rf "$INSTALL_DIR"
  confirm "Borrar tambien las claves en ${CONFIG_DIR}?" && rm -rf "$CONFIG_DIR"
  ufw_active && ufw delete allow "${port}/udp" >/dev/null 2>&1
  echo "Desinstalado."; exit 0
}
maint_menu() {
  while true; do
    clear; echo "${B}--- Mantenimiento ---${N}"
    echo " 1) Backup de configuracion y claves"; echo " 2) Desinstalar"
    echo " 0) Volver"; echo
    read -rp "Opcion: " o; echo
    case "$o" in
      1) backup_cfg; pause ;;
      2) uninstall; pause ;;
      0) return ;;
      *) echo "Opcion invalida."; pause ;;
    esac
  done
}

# ---------- OVPN del cliente ----------
refresh_ovpn() {
  [ -f "$OVPN_FILE" ] || return 1
  local port up_port pk hw mode decoy ip tmp
  port="$(get_arg --port)"
  up_port="$(get_arg --upstream-port)"
  ip="$(server_ip)"; : "${ip:=<IP_VPS>}"
  pk="$(pubkey)"
  [ -n "$pk" ] || { echo "${R}No se pudo leer la clave publica.${N}"; return 1; }
  hw="$(sed -n 's/^# udpa-hwid=//p' "$OVPN_FILE" | head -1)";    : "${hw:=test-device-001}"
  mode="$(sed -n 's/^# udpa-mode=//p' "$OVPN_FILE" | head -1)";  : "${mode:=secure}"
  decoy="$(sed -n 's/^# udpa-decoy=//p' "$OVPN_FILE" | head -1)"; : "${decoy:=dns}"
  tmp="$(mktemp)"
  awk -v hw="$hw" -v mode="$mode" -v decoy="$decoy" -v port="$port" -v pk="$pk" -v ip="$ip" -v up_port="$up_port" '
    function emit() {
      print "# udpa-hwid=" hw
      print "# udpa-mode=" mode
      print "# udpa-decoy=" decoy
      print "# udpa-port=" port
      print "# udpa-server-public-key=" pk
      done = 1
    }
    /^# udpa-/ { next }
    /^remote / && !r_done { print "remote " ip " " up_port; r_done = 1; next }
    { print }
    /^proto udp$/ && !done { emit() }
    END {
      if (!done) emit()
      if (!r_done) print "remote " ip " " up_port
    }
  ' "$OVPN_FILE" > "$tmp" && cat "$tmp" > "$OVPN_FILE"
  rm -f "$tmp"
  if [ -d /root ]; then
    cp -f "$OVPN_FILE" /root/udpx-client.ovpn
    chmod 600 /root/udpx-client.ovpn
  fi
}

show_app_fields() {
  local user pass hw mode decoy
  user="$(grep -m1 '^usuario=' "$CREDS_FILE" 2>/dev/null | cut -d= -f2-)"
  pass="$(grep -m1 '^password=' "$CREDS_FILE" 2>/dev/null | cut -d= -f2-)"
  hw="$(sed -n 's/^# udpa-hwid=//p' "$OVPN_FILE" 2>/dev/null | head -1)";    : "${hw:=test-device-001}"
  mode="$(sed -n 's/^# udpa-mode=//p' "$OVPN_FILE" 2>/dev/null | head -1)";  : "${mode:=secure}"
  decoy="$(sed -n 's/^# udpa-decoy=//p' "$OVPN_FILE" 2>/dev/null | head -1)"; : "${decoy:=dns}"
  echo "${C}${B}--- Campos para poner en la App ---${N}"
  echo " Remote Host       : $(server_ip)"
  echo " UDPA Port         : $(get_arg --port)"
  echo " Server Public Key : $(pubkey)"
  echo " HWID              : ${hw}"
  echo " Mode              : ${mode}"
  echo " Decoy             : ${decoy}"
  echo " Username          : ${user:-n/d}"
  echo " Password          : ${pass:-n/d}"
  echo " Archivo OVPN      : ${OVPN_FILE}"
  [ -f /root/udpx-client.ovpn ] && echo " Copia en /root    : /root/udpx-client.ovpn"
}

edit_ovpn_udpa() {
  [ -f "$OVPN_FILE" ] || { echo "${R}No existe ${OVPN_FILE}.${N}"; return; }
  local hw mode decoy cur_hw cur_mode cur_decoy tmp
  cur_hw="$(sed -n 's/^# udpa-hwid=//p' "$OVPN_FILE" | head -1)";    : "${cur_hw:=test-device-001}"
  cur_mode="$(sed -n 's/^# udpa-mode=//p' "$OVPN_FILE" | head -1)";  : "${cur_mode:=secure}"
  cur_decoy="$(sed -n 's/^# udpa-decoy=//p' "$OVPN_FILE" | head -1)"; : "${cur_decoy:=dns}"
  read -rp "HWID [${cur_hw}]: " hw; : "${hw:=$cur_hw}"
  read -rp "Modo (secure/fast) [${cur_mode}]: " mode; : "${mode:=$cur_mode}"
  read -rp "Decoy (dns/none) [${cur_decoy}]: " decoy; : "${decoy:=$cur_decoy}"
  tmp="$(mktemp)"
  awk -v hw="$hw" -v mode="$mode" -v decoy="$decoy" '
    /^# udpa-hwid=/ { print "# udpa-hwid=" hw; next }
    /^# udpa-mode=/ { print "# udpa-mode=" mode; next }
    /^# udpa-decoy=/ { print "# udpa-decoy=" decoy; next }
    { print }
  ' "$OVPN_FILE" > "$tmp" && cat "$tmp" > "$OVPN_FILE"
  rm -f "$tmp"
  refresh_ovpn
  echo "${G}Directivas UDPX actualizadas en ${OVPN_FILE}.${N}"
}

ovpn_menu() {
  while true; do
    clear; echo "${B}--- Perfil OVPN para la App ---${N}"
    if [ ! -f "$OVPN_FILE" ]; then
      echo "${R}No existe ${OVPN_FILE}.${N}"
      echo "Ejecuta install.sh para instalar OpenVPN y generarlo."
      pause; return
    fi
    refresh_ovpn || { pause; return; }
    show_app_fields
    echo
    echo " 1) Imprimir perfil OVPN completo (sin limpiar pantalla)"
    echo " 2) Imprimir perfil OVPN con pausas (pantalla por pantalla)"
    echo " 3) Mostrar perfil OVPN en Base64 (1 linea)"
    echo " 4) Editar HWID / modo / decoy del OVPN"
    echo " 0) Volver"
    echo
    read -rp "Opcion: " o; echo
    case "$o" in
      1) echo "========== COPIAR PERFIL OVPN =========="
         cat "$OVPN_FILE"
         echo
         echo "=========== FIN PERFIL OVPN ============"
         pause ;;
      2) cat "$OVPN_FILE" | less -R ;;
      3) echo "========== OVPN BASE64 =========="
         base64 -w0 "$OVPN_FILE" 2>/dev/null || base64 "$OVPN_FILE" | tr -d '\n'
         echo
         echo "================================="
         pause ;;
      4) edit_ovpn_udpa; pause ;;
      0) return ;;
      *) echo "Opcion invalida."; pause ;;
    esac
  done
}

# ---------- Estado UDP / OpenVPN ----------
status_screen() {
  local s1 p1 s2 p2 problems=0 echo_mode=0
  has_flag --echo && echo_mode=1
  s1="$(systemctl is-active "$SERVICE_NAME" 2>/dev/null)"
  p1="$(get_arg --port)"

  echo "${B}--- Estado UDP / OpenVPN ---${N}"
  echo
  echo "${B}UDPX (${SERVICE_NAME})${N}"
  echo "  Servicio     : $(state_label "$s1")"
  [ "$s1" = "active" ] || problems=1
  if udp_listening "$p1"; then
    echo "  UDP ${p1}  : ${G}escuchando${N}"
  else
    echo "  UDP ${p1}  : ${R}NO escucha${N}"; problems=1
  fi
  echo

  p2="${OVPN_PORT:-$(get_arg --upstream-port)}"
  echo "${B}OpenVPN (upstream)${N}"
  if [ -n "$OVPN_SERVICE" ]; then
    s2="$(systemctl is-active "$OVPN_SERVICE" 2>/dev/null)"
    echo "  Servicio     : $(state_label "$s2")  (${OVPN_SERVICE})"
    [ "$echo_mode" = 1 ] || { [ "$s2" = "active" ] || problems=1; }
  else
    echo "  Servicio     : ${Y}no instalado por install.sh${N}"
  fi
  if udp_listening "$p2"; then
    echo "  UDP ${p2}  : ${G}escuchando${N}"
  elif [ "$echo_mode" = 1 ]; then
    echo "  UDP ${p2}  : ${Y}sin escuchar (modo ECHO, no se usa)${N}"
  else
    echo "  UDP ${p2}  : ${R}NO escucha${N}"; problems=1
  fi
  echo

  if [ "$s1" = "failed" ]; then
    echo "${R}Ultimos logs de ${SERVICE_NAME}:${N}"
    journalctl -u "$SERVICE_NAME" -n 10 --no-pager
    echo
  fi
  if [ -n "$OVPN_SERVICE" ] && [ "$s2" = "failed" ]; then
    echo "${R}Ultimos logs de ${OVPN_SERVICE}:${N}"
    journalctl -u "$OVPN_SERVICE" -n 10 --no-pager
    echo
  fi

  if [ "$problems" = 0 ]; then
    echo "${G}Resultado: todo activo.${N}"
  else
    echo "${R}Resultado: hay problemas (ver arriba).${N}"
  fi
}

# ---------- principal ----------
while true; do
  clear
  dashboard
  echo " 1) Control del servicio"
  echo " 2) Configuracion"
  echo " 3) Claves / info del cliente"
  echo " 4) Logs"
  echo " 5) Diagnostico"
  echo " 6) Mantenimiento"
  echo " 7) Datos del OVPN (+ lineas UDPX)"
  echo " 8) Estado UDP / OpenVPN"
  echo " 0) Salir"
  echo
  read -rp "Opcion: " opt
  case "$opt" in
    1) svc_menu ;; 2) cfg_menu ;; 3) key_menu ;;
    4) log_menu ;; 5) diag_menu ;; 6) maint_menu ;;
    7) ovpn_menu ;;
    8) clear; status_screen; pause ;;
    0) exit 0 ;;
    *) ;;
  esac
done
