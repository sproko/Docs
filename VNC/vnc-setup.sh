#!/bin/bash
# VNC Remote Desktop Setup — CachyOS + Hyprland or i3
#
# Shares this box's live desktop over VNC, so you can reach it from another
# Linux box (TigerVNC `vncviewer`) or Windows (TigerVNC Viewer):
#   Hyprland (Wayland)  wayvnc
#   i3 / X11            x0vncserver (ships with tigervnc)
# A box with both desktops (e.g. cachyos's i3 couch session) gets both set up,
# and whichever session is running is the one served. Real RDP isn't an option:
# the Linux RDP servers either need GNOME/KDE or start a separate session
# instead of showing your desktop.
#
# Security: password login over an encrypted connection (wayvnc: username +
# password with RSA-AES or TLS; x0vncserver: VNC password inside TLS — only its first
# 8 characters count, a VNC protocol limit), and the firewall only lets the home
# LAN reach the port.
# Nothing is exposed to the internet; from outside, use an SSH tunnel:
#   ssh -L 5900:localhost:5900 <box>   then   vncviewer localhost
#
# Run as regular user (sudo is used where needed).
#
#   chmod +x vnc-setup.sh
#   ./vnc-setup.sh                 # menu (start here)
#   ./vnc-setup.sh --full          # packages, config, firewall, autostart, start
#   ./vnc-setup.sh --password      # set a new password and restart the server
#   ./vnc-setup.sh --start         # start (or restart) the server now
#   ./vnc-setup.sh --connect       # connect to another box with vncviewer
#   ./vnc-setup.sh --remmina       # connect with Remmina, scaled to fit this screen
#   ./vnc-setup.sh --remove        # stop, close the firewall, drop autostart
#   ./vnc-setup.sh --check-only    # health check, changes nothing
#
# Works over SSH too: --full / --start find the logged-in session's Wayland
# socket or X display, so you can set up a box you aren't sitting at.
#
# The passwords (~/.config/wayvnc/config, ~/.config/tigervnc/passwd) stay
# machine-local; keep them out of dotfiles. The autostart lines in hyprland.lua
# and the i3 config are safe to share: they only run on boxes that have the
# server installed and their own password file.
#
# Deliberately no `set -e`: checks should keep going and report, not die on
# the first failure.
set -uo pipefail

# Under sudo, $USER and $HOME are root's, so session detection finds no desktop
# and the Hyprland/wayvnc steps are silently skipped while the rest "passes".
if [ "$EUID" -eq 0 ]; then
    echo "Run this as your own user, not with sudo — it calls sudo itself where needed." >&2
    exit 1
fi

# ============================================================================
# FLAGS
# ============================================================================
MODE=""
for arg in "$@"; do
    case $arg in
        --full)       MODE="full" ;;
        --password)   MODE="password" ;;
        --start)      MODE="start" ;;
        --connect)    MODE="connect" ;;
        --remmina)    MODE="remmina" ;;
        --remove)     MODE="remove" ;;
        --check-only) MODE="check" ;;
    esac
done

# No arguments at a terminal: menu. Anything else unrecognised (--help, or no
# arguments from a pipe/script) prints the usage text below.
if [ $# -eq 0 ] && [ -t 0 ] && [ -t 1 ]; then
    echo ""
    echo "VNC remote desktop — $(hostname)"
    echo ""
    echo "  1) Set up this box (packages, config, firewall, autostart, start)"
    echo "  2) Change the password"
    echo "  3) Start / restart the VNC server now"
    echo "  4) Connect to another box"
    echo "  5) Check only (changes nothing)"
    echo "  6) Remove (stop, close firewall, drop autostart)"
    echo "  7) Connect with Remmina (scales a big desktop to fit this screen)"
    echo "  q) Quit"
    echo ""
    while [ -z "$MODE" ]; do
        read -r -p "  Choose [1-7, q]: " choice || exit 0
        case $choice in
            1)   MODE="full" ;;
            2)   MODE="password" ;;
            3)   MODE="start" ;;
            4)   MODE="connect" ;;
            5)   MODE="check" ;;
            6)   MODE="remove" ;;
            7)   MODE="remmina" ;;
            q|Q) exit 0 ;;
            *)   echo "  Please enter 1-7 or q." ;;
        esac
    done
fi

if [ -z "$MODE" ]; then
    sed -n '2,41p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
fi

# ============================================================================
# CONFIGURATION
# ============================================================================
PORT=5900
CONF_DIR="$HOME/.config/wayvnc"
CONF="$CONF_DIR/config"
RSA_KEY="$CONF_DIR/rsa_key.pem"
TLS_KEY="$CONF_DIR/tls_key.pem"
TLS_CERT="$CONF_DIR/tls_cert.pem"
REMMINA_DIR="$HOME/.local/share/remmina"
X11_DIR="$HOME/.config/tigervnc"
X11_PASSWD="$X11_DIR/passwd"
HYPR_LUA="$HOME/.config/hypr/hyprland.lua"
HYPR_CONF="$HOME/.config/hypr/hyprland.conf"
I3_CONF="$HOME/.config/i3/config"
UFW_COMMENT="VNC LAN"
# Marks lines this script added, so --remove takes out only its own.
MARKER="added by vnc-setup.sh"

# ============================================================================
# HELPERS
# ============================================================================
RED=$'\e[31m'; GRN=$'\e[32m'; YLW=$'\e[33m'; BLU=$'\e[34m'; RST=$'\e[0m'
step() { echo ""; echo "${BLU}==> $*${RST}"; }
ok()   { echo "  ${GRN}✓${RST} $*"; }
warn() { echo "  ${YLW}!${RST} $*"; }
fail() { echo "  ${RED}✗${RST} $*"; FAILURES=$((FAILURES+1)); }
FAILURES=0

confirm() {  # confirm "question" -> 0 for yes
    local ans; read -r -p "  $1 [y/N] " ans
    [[ "$ans" =~ ^[Yy]$ ]]
}

# The LAN this box sits on, from the default route's interface (e.g. 192.168.1.0/24).
lan_subnet() {
    local dev; dev=$(ip -o -4 route show default | awk '{print $5; exit}')
    [ -n "$dev" ] && ip -o -4 route show dev "$dev" scope link | awk '{print $1; exit}'
}

lan_ip() { ip -o -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="src") print $(i+1)}'; }

firewall_kind() {
    if systemctl is-active --quiet ufw; then echo ufw
    elif systemctl is-active --quiet firewalld; then echo firewalld
    else echo none; fi
}

# Reads /proc rather than ss: ss needs the tcp_diag module, which can't load after a
# kernel upgrade until reboot (the running kernel's module tree is gone), so ss
# reported "not listening" while wayvnc was up. State 0A = LISTEN, port in hex.
is_listening() {
    local hexport
    hexport=$(printf '%04X' "$PORT")
    awk -v p=":$hexport" 'NR>1 && $4=="0A" && substr($2, length($2)-4)==p {f=1} END {exit !f}' \
        /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

# Which desktops this box has a config for. Decides what setup prepares, so a
# box that boots into either one works whichever it's in.
has_hyprland() { [ -f "$HYPR_LUA" ] || [ -f "$HYPR_CONF" ]; }
# i3 also needs to be installed: dotfiles carry an i3 config onto boxes that never run it.
has_i3()       { [ -f "$I3_CONF" ] && command -v i3 >/dev/null; }

# The desktop running right now, which decides which server --start launches.
running_session() {
    if pgrep -u "$USER" -x Hyprland >/dev/null; then echo wayland
    elif pgrep -u "$USER" -x 'i3|openbox|xfwm4|bspwm|awesome|dwm|qtile' >/dev/null; then echo x11
    else echo none; fi
}

wanted_packages() {
    local p=(tigervnc)  # viewer everywhere, and x0vncserver for X11
    has_hyprland && p+=(wayvnc)
    echo "${p[@]}"
}

stop_servers() {
    local s
    for s in wayvnc x0vncserver; do
        pgrep -u "$USER" -x "$s" >/dev/null && pkill -u "$USER" -x "$s" && ok "Stopped the running $s"
    done
    sleep 1
}

# Over SSH there's no WAYLAND_DISPLAY; borrow the logged-in session's socket so
# wayvnc can attach to the live desktop.
find_wayland_env() {
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    if [ -z "${WAYLAND_DISPLAY:-}" ]; then
        WAYLAND_DISPLAY=$(find "$XDG_RUNTIME_DIR" -maxdepth 1 -name 'wayland-[0-9]' -type s \
            -printf '%f\n' 2>/dev/null | sort | head -1)
        export WAYLAND_DISPLAY
    fi
    [ -n "$WAYLAND_DISPLAY" ] && [ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]
}

# Same for X11. Take DISPLAY and XAUTHORITY from the running window manager:
# the cookie's location depends on the login manager (SDDM on cachyos uses
# /tmp/xauth_*), and the lowest /tmp/.X11-unix socket may be gamescope's
# nested X server rather than the desktop.
find_x11_env() {
    local pid line
    pid=$(pgrep -u "$USER" -x 'i3|openbox|xfwm4|bspwm|awesome|dwm|qtile' | head -1)
    if [ -n "$pid" ] && [ -r "/proc/$pid/environ" ]; then
        while IFS= read -r -d '' line; do
            case $line in
                DISPLAY=*)    export DISPLAY="${line#DISPLAY=}" ;;
                XAUTHORITY=*) export XAUTHORITY="${line#XAUTHORITY=}" ;;
            esac
        done < "/proc/$pid/environ"
    fi
    [ -n "${DISPLAY:-}" ]
}

# Reads a password twice (hidden); empty input means "generate one". Echoes it.
read_password() {
    local p1 p2
    while true; do
        read -r -s -p "  New VNC password (Enter = generate a random one): " p1 >&2; echo >&2
        if [ -z "$p1" ]; then
            p1=$(head -c 24 /dev/urandom | base64 | tr -d '/+=' | cut -c1-16)
            echo "  Generated password: $p1" >&2
            echo "$p1"; return
        fi
        # wayvnc's config is key=value lines; whitespace would be silently trimmed.
        if [[ "$p1" =~ [[:space:]] ]]; then echo "  No spaces, please." >&2; continue; fi
        if [ ${#p1} -lt 8 ]; then echo "  At least 8 characters, please." >&2; continue; fi
        read -r -s -p "  Again: " p2 >&2; echo >&2
        [ "$p1" = "$p2" ] && { echo "$p1"; return; }
        echo "  They didn't match, try again." >&2
    done
}

write_x11_passwd() {  # write_x11_passwd PASSWORD
    mkdir -p "$X11_DIR" && chmod 700 "$X11_DIR"
    ( umask 077; printf '%s\n' "$1" | vncpasswd -f > "$X11_PASSWD" )
}

write_config() {  # write_config PASSWORD
    ( umask 077; cat > "$CONF" <<EOF
# wayvnc server config for $(hostname) — $MARKER.
# Machine-local: holds a password, keep out of dotfiles.
# RSA-AES (rsa_private_key_file) and TLS (certificate_file) are both offered:
# Remmina only speaks TLS; RealVNC on a phone needs RSA-AES.
address=0.0.0.0
port=$PORT
enable_auth=true
username=$USER
password=$1
rsa_private_key_file=$RSA_KEY
private_key_file=$TLS_KEY
certificate_file=$TLS_CERT
EOF
    )
}

# ============================================================================
# STEPS
# ============================================================================
do_packages() {
    step "Packages"
    if ! command -v pacman >/dev/null; then
        warn "No pacman here — install $(wanted_packages) with this distro's package manager"
        return
    fi
    local missing=() p
    for p in $(wanted_packages); do pacman -Q "$p" &>/dev/null || missing+=("$p"); done
    if [ ${#missing[@]} -eq 0 ]; then ok "All packages already installed"; return; fi
    sudo pacman -S --needed "${missing[@]}" && ok "Installed ${missing[*]}" \
        || fail "pacman failed for ${missing[*]}"
}

ensure_rsa_key() {
    mkdir -p "$CONF_DIR" && chmod 700 "$CONF_DIR"
    [ -f "$RSA_KEY" ] && return
    ssh-keygen -q -m pem -t rsa -b 3072 -N "" -f "$RSA_KEY" -C wayvnc \
        && rm -f "$RSA_KEY.pub" && ok "Created encryption key"
}

# Clients check the name they connected to against the certificate, so it lists
# every name this box is likely to be reached by.
ensure_tls_cert() {
    mkdir -p "$CONF_DIR" && chmod 700 "$CONF_DIR"
    [ -s "$TLS_KEY" ] && [ -s "$TLS_CERT" ] && return
    local h ip san
    h=$(hostname -s 2>/dev/null || hostname); ip=$(lan_ip)
    san="DNS:$h,DNS:$h.local,DNS:$h.localdomain,DNS:localhost,IP:127.0.0.1${ip:+,IP:$ip}"
    ( umask 077; openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:secp384r1 -sha384 \
        -days 3650 -nodes -keyout "$TLS_KEY" -out "$TLS_CERT" \
        -subj "/CN=$h" -addext "subjectAltName=$san" 2>/dev/null ) \
        && ok "Created TLS certificate for $h"
}

# For configs written before TLS was added.
add_tls_to_config() {
    grep -q '^certificate_file=' "$CONF" && return
    [ -z "$(tail -c1 "$CONF")" ] || echo >> "$CONF"
    printf 'private_key_file=%s\ncertificate_file=%s\n' "$TLS_KEY" "$TLS_CERT" >> "$CONF" \
        && ok "Added TLS to the existing wayvnc config"
}

cert_fingerprint() { openssl x509 -in "$1" -noout -fingerprint -sha256 | cut -d= -f2; }

# Both servers share one password, so a box with both desktops has one login.
# An existing wayvnc password is reused for X11 rather than asking again.
do_config() {
    step "Server config"
    local pw=""
    if has_hyprland || ! has_i3; then
        ensure_rsa_key || { fail "Could not create $RSA_KEY"; return; }
        ensure_tls_cert || { fail "Could not create $TLS_CERT"; return; }
        if [ -f "$CONF" ] && grep -q '^password=' "$CONF"; then
            ok "wayvnc config already exists — keeping its password (menu 2 changes it)"
            add_tls_to_config || fail "Could not add TLS to $CONF"
        else
            pw=$(read_password)
            write_config "$pw" && ok "Wrote wayvnc config (user: $USER)"
        fi
    fi
    if has_i3; then
        if [ -s "$X11_PASSWD" ]; then
            ok "X11 password file already exists — keeping it (menu 2 changes it)"
        else
            command -v vncpasswd >/dev/null || { fail "vncpasswd missing — install tigervnc"; return; }
            [ -z "$pw" ] && [ -f "$CONF" ] && pw=$(sed -n 's/^password=//p' "$CONF")
            [ -z "$pw" ] && pw=$(read_password)
            write_x11_passwd "$pw" && ok "Wrote X11 password file (same password; first 8 characters count)"
        fi
    fi
}

do_password() {
    step "Change password"
    local pw; pw=$(read_password)
    if has_hyprland || [ -f "$CONF" ]; then
        ensure_rsa_key && ensure_tls_cert && write_config "$pw" && ok "wayvnc password updated"
    fi
    if has_i3 || [ -f "$X11_PASSWD" ]; then
        write_x11_passwd "$pw" && ok "X11 password updated (first 8 characters count)"
    fi
    if pgrep -u "$USER" -x 'wayvnc|x0vncserver' >/dev/null; then do_start; fi
}

do_firewall() {
    step "Firewall"
    local subnet kind; subnet=$(lan_subnet); kind=$(firewall_kind)
    if [ -z "$subnet" ]; then fail "Couldn't work out the LAN subnet"; return; fi
    case $kind in
        ufw)
            if sudo ufw status | grep -qE "^$PORT/tcp +ALLOW +$subnet"; then
                ok "ufw already allows $subnet → port $PORT"
            else
                sudo ufw allow from "$subnet" to any port "$PORT" proto tcp comment "$UFW_COMMENT" \
                    && ok "ufw: allowed $subnet → port $PORT" || fail "ufw rule failed"
            fi ;;
        firewalld)
            local rule="rule family=ipv4 source address=$subnet port port=$PORT protocol=tcp accept"
            if sudo firewall-cmd --permanent --query-rich-rule="$rule" &>/dev/null; then
                ok "firewalld already allows $subnet → port $PORT"
            else
                sudo firewall-cmd --permanent --add-rich-rule="$rule" >/dev/null \
                    && sudo firewall-cmd --reload >/dev/null \
                    && ok "firewalld: allowed $subnet → port $PORT" || fail "firewalld rule failed"
            fi ;;
        none) warn "No active firewall (ufw/firewalld) — port $PORT is open to anything that can reach this box" ;;
    esac
}

do_autostart() {
    step "Autostart"
    local added=0
    if has_hyprland; then autostart_hyprland && added=1; fi
    if has_i3; then autostart_i3 && added=1; fi
    if ! has_hyprland && ! has_i3; then
        warn "No Hyprland or i3 config found — start the VNC server from your session's autostart yourself"
    fi
    [ "$added" -eq 1 ] && warn "Desktop configs are in dotfiles — commit them if you want the other boxes to get them"
}

# Returns 0 only when it added a line, so do_autostart knows to mention dotfiles.
autostart_i3() {
    if grep -q x0vncserver "$I3_CONF"; then ok "i3 config already starts x0vncserver"; return 1; fi
    # No -display: x0vncserver takes $DISPLAY from the session, and a literal $ in
    # an i3 config would be read as an i3 variable.
    cat >> "$I3_CONF" <<EOF

# Remote desktop ($MARKER). Guarded so boxes without x0vncserver or its
# machine-local password file just skip it.
exec --no-startup-id [ -f ~/.config/tigervnc/passwd ] && command -v x0vncserver >/dev/null && x0vncserver -rfbport $PORT -rfbauth ~/.config/tigervnc/passwd -SecurityTypes TLSVnc
EOF
    ok "Added x0vncserver to the i3 config"
}

autostart_hyprland() {
    if [ -f "$HYPR_LUA" ]; then
        if grep -q wayvnc "$HYPR_LUA"; then ok "hyprland.lua already starts wayvnc"; return 1; fi
        cat >> "$HYPR_LUA" <<EOF

-- Remote desktop ($MARKER). Guarded so boxes without wayvnc or its
-- machine-local config just skip it.
hl.on("hyprland.start", function()
    hl.exec_cmd("command -v wayvnc >/dev/null && [ -f ~/.config/wayvnc/config ] && wayvnc")
end)
EOF
        ok "Added wayvnc to hyprland.lua"
    elif [ -f "$HYPR_CONF" ]; then
        if grep -q wayvnc "$HYPR_CONF"; then ok "hyprland.conf already starts wayvnc"; return 1; fi
        printf '\n# Remote desktop (%s)\nexec-once = wayvnc\n' "$MARKER" >> "$HYPR_CONF"
        ok "Added wayvnc to hyprland.conf"
    fi
}

do_start() {
    local session; session=$(running_session)
    case $session in
        wayland)
            step "Start wayvnc (Hyprland session)"
            command -v wayvnc >/dev/null || { fail "wayvnc isn't installed"; return; }
            [ -f "$CONF" ] || { fail "No wayvnc config yet — run setup first"; return; }
            find_wayland_env || { fail "Can't find the Hyprland session's Wayland socket"; return; }
            stop_servers
            setsid -f wayvnc >/dev/null 2>&1
            wait_listening wayvnc "wayvnc -v" ;;
        x11)
            step "Start x0vncserver (X11 session)"
            command -v x0vncserver >/dev/null || { fail "x0vncserver isn't installed (tigervnc)"; return; }
            [ -s "$X11_PASSWD" ] || { fail "No X11 password file yet — run setup first"; return; }
            find_x11_env || { fail "Can't find the X display"; return; }
            stop_servers
            setsid -f x0vncserver -rfbport "$PORT" -rfbauth "$X11_PASSWD" -SecurityTypes TLSVnc >/dev/null 2>&1
            wait_listening x0vncserver "x0vncserver -rfbport $PORT -rfbauth $X11_PASSWD -SecurityTypes TLSVnc" ;;
        none)
            step "Start"
            fail "No Hyprland or X11 desktop session running — log in first" ;;
    esac
}

wait_listening() {  # wait_listening NAME DEBUG_CMD
    local i
    for i in 1 2 3 4 5; do is_listening && break; sleep 1; done
    is_listening && ok "$1 is listening on port $PORT" \
        || fail "$1 didn't start — run '$2' in a terminal to see why"
}

do_connect() {
    step "Connect to another box"
    command -v vncviewer >/dev/null || { fail "vncviewer missing — install tigervnc (menu 1)"; return; }
    local host; read -r -p "  Host (e.g. cachyos.local or 192.168.1.x): " host
    [ -n "$host" ] || return
    echo "  Log in with that box's VNC password (Hyprland boxes also ask for its username)."
    echo "  Opens full screen — F8 for the menu (leave full screen, disconnect)."
    # AlwaysCursor: some servers send an invisible cursor, and the viewer then
    # hides the local mouse too. Full screen because TigerVNC can't scale.
    setsid -f vncviewer -FullScreen -AlwaysCursor -CursorType=System "$host" >/dev/null 2>&1 \
        && ok "Opened vncviewer → $host"
}

# Prints the certificate a VNC server presents, without logging in.
# Exit 3: reachable, but its TLS doesn't use a certificate (x0vncserver).
# Exit 4: reachable, but no TLS at all (wayvnc set up before TLS was added).
fetch_vnc_cert() {  # fetch_vnc_cert HOST
    python3 - "$1" "$PORT" <<'EOF'
import socket, ssl, sys

def read(s, n):
    data = b""
    while len(data) < n:
        chunk = s.recv(n - len(data))
        if not chunk:
            sys.exit(1)
        data += chunk
    return data

try:
    s = socket.create_connection((sys.argv[1], int(sys.argv[2])), 5)
    read(s, 12)
    s.sendall(b"RFB 003.008\n")
    if 19 not in read(s, read(s, 1)[0]):          # VeNCrypt
        sys.exit(4)
    s.sendall(b"\x13")
    read(s, 2)
    s.sendall(b"\x00\x02")
    if read(s, 1) != b"\x00":
        sys.exit(1)
    raw = read(s, 4 * read(s, 1)[0])
    subtypes = [int.from_bytes(raw[i:i+4], "big") for i in range(0, len(raw), 4)]
    x509 = [t for t in subtypes if t in (260, 261, 262)]
    if not x509:
        sys.exit(3)
    s.sendall(x509[0].to_bytes(4, "big"))
    if read(s, 1) != b"\x01":
        sys.exit(1)
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE               # the user checks the fingerprint
    with ctx.wrap_socket(s) as t:
        print(ssl.DER_cert_to_PEM_cert(t.getpeercert(True)), end="")
except OSError as e:
    print(e, file=sys.stderr)
    sys.exit(1)
EOF
}

# TigerVNC's viewer can't scale; Remmina can. It won't accept a self-signed
# certificate without a local copy, so fetch it once and pin it, as ssh does.
do_remmina() {
    step "Connect with Remmina"
    local p missing=()
    for p in remmina libvncserver python openssl; do  # libvncserver: Remmina's VNC plugin needs it
        pacman -Q "$p" &>/dev/null || missing+=("$p")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        sudo pacman -S --needed "${missing[@]}" || { fail "pacman failed for ${missing[*]}"; return; }
    fi

    local host user new rc cert profile
    read -r -p "  Host (e.g. cachyos-i5): " host
    [ -n "$host" ] || return
    [[ "$host" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { fail "Just a host name or IP address, please"; return; }
    cert="$REMMINA_DIR/vnc-$host.pem"; profile="$REMMINA_DIR/vnc-$host.remmina"

    new=$(fetch_vnc_cert "$host"); rc=$?
    case $rc in
        0) pin_cert "$new" "$cert" || return ;;
        3) cert="" ;;
        4) fail "$host doesn't offer TLS yet — run this script's setup (menu 1) on $host first"; return ;;
        *) fail "Couldn't reach a VNC server on $host port $PORT"; return ;;
    esac

    mkdir -p "$REMMINA_DIR"
    if [ -f "$profile" ]; then
        ok "Using the existing Remmina profile"
    else
        read -r -p "  Username on $host [$USER]: " user
        ( umask 077; cat > "$profile" <<EOF
[remmina]
name=$host
protocol=VNC
server=$host:$PORT
username=${user:-$USER}
cacert=$cert
scale=1
quality=9
colordepth=32
EOF
        ) && ok "Wrote Remmina profile $profile"
    fi
    [ -n "$cert" ] && echo "  If Remmina asks for certificate files, only the CA certificate is needed: $cert"
    setsid -f remmina -c "$profile" >/dev/null 2>&1 && ok "Opened Remmina → $host"
}

pin_cert() {  # pin_cert PEM FILE
    local tmp; tmp=$(mktemp) || return 1
    printf '%s\n' "$1" > "$tmp"
    if [ -f "$2" ] && [ "$(cert_fingerprint "$tmp")" = "$(cert_fingerprint "$2")" ]; then
        rm -f "$tmp"; return 0
    fi
    [ -f "$2" ] && warn "The certificate has CHANGED since last time. Expected only if that box was set up again."
    echo "  Certificate fingerprint (compare with menu 5 on that box):"
    echo "    $(cert_fingerprint "$tmp")"
    if confirm "Trust it?"; then
        mkdir -p "$(dirname "$2")" && install -m 600 "$tmp" "$2"
    else
        rm -f "$tmp"; return 1
    fi
    rm -f "$tmp"
}

do_remove() {
    step "Remove"
    confirm "Stop the VNC server, close the firewall rule and drop the autostart lines?" || return
    stop_servers
    local subnet kind; subnet=$(lan_subnet); kind=$(firewall_kind)
    case $kind in
        ufw) sudo ufw delete allow from "$subnet" to any port "$PORT" proto tcp >/dev/null 2>&1 \
                 && ok "Removed ufw rule" || warn "No matching ufw rule" ;;
        firewalld) sudo firewall-cmd --permanent --remove-rich-rule="rule family=ipv4 source address=$subnet port port=$PORT protocol=tcp accept" >/dev/null 2>&1 \
                 && sudo firewall-cmd --reload >/dev/null && ok "Removed firewalld rule" || warn "No matching firewalld rule" ;;
    esac
    # Only lines this script appended. A wayvnc line added by hand (or shared via
    # dotfiles) is left alone; it's guarded, so it's harmless without the config.
    if [ -f "$HYPR_LUA" ] && grep -q "$MARKER" "$HYPR_LUA"; then
        sed -i "/-- Remote desktop ($MARKER)/,/^end)$/d" "$HYPR_LUA" && ok "Removed autostart from hyprland.lua"
    elif [ -f "$HYPR_CONF" ] && grep -q "$MARKER" "$HYPR_CONF"; then
        sed -i "/# Remote desktop ($MARKER)/,/^exec-once = wayvnc$/d" "$HYPR_CONF" && ok "Removed autostart from hyprland.conf"
    elif has_hyprland && grep -qs wayvnc "$HYPR_LUA" "$HYPR_CONF"; then
        warn "Hyprland's wayvnc line wasn't added by this script — left in place (it's guarded)"
    fi
    if has_i3 && grep -q "$MARKER" "$I3_CONF"; then
        sed -i "/# Remote desktop ($MARKER)/,/x0vncserver -rfbport/d" "$I3_CONF" && ok "Removed autostart from the i3 config"
    elif has_i3 && grep -q x0vncserver "$I3_CONF"; then
        warn "i3's x0vncserver line wasn't added by this script — left in place (it's guarded)"
    fi
    # The appended blocks start with a blank line; drop it again if it's now trailing.
    local f
    for f in "$HYPR_LUA" "$HYPR_CONF" "$I3_CONF"; do
        [ -f "$f" ] && sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$f"
    done
    if [ -d "$CONF_DIR" ] && confirm "Also delete $CONF_DIR (wayvnc password + key)?"; then
        rm -rf "$CONF_DIR" && ok "Deleted $CONF_DIR"
    fi
    # Only the password file: the viewer keeps its own settings in the same folder.
    if [ -f "$X11_PASSWD" ] && confirm "Also delete $X11_PASSWD?"; then
        rm -f "$X11_PASSWD" && ok "Deleted $X11_PASSWD"
    fi
}

do_check() {
    step "Health check"
    local p
    for p in $(wanted_packages); do
        pacman -Q "$p" &>/dev/null && ok "$p installed" || fail "$p missing"
    done
    if has_hyprland; then
        if [ -f "$CONF" ]; then
            [ "$(stat -c %a "$CONF")" = "600" ] && ok "wayvnc config present, private (600)" \
                || warn "wayvnc config readable by others — chmod 600 $CONF"
            grep -q '^enable_auth=true' "$CONF" && ok "wayvnc password login enabled" || fail "enable_auth isn't true"
            [ -f "$RSA_KEY" ] && ok "wayvnc encryption key present" || fail "wayvnc encryption key missing"
            if grep -q '^certificate_file=' "$CONF" && [ -s "$TLS_CERT" ]; then
                ok "wayvnc TLS certificate present"
                echo "      fingerprint: $(cert_fingerprint "$TLS_CERT")"
            else
                warn "wayvnc has no TLS certificate, so Remmina can't connect — menu 1 adds it"
            fi
        else
            fail "No wayvnc config at $CONF"
        fi
    fi
    if has_i3; then
        if [ -s "$X11_PASSWD" ]; then
            [ "$(stat -c %a "$X11_PASSWD")" = "600" ] && ok "X11 password file present, private (600)" \
                || warn "X11 password file readable by others — chmod 600 $X11_PASSWD"
        else
            fail "No X11 password file at $X11_PASSWD"
        fi
    fi

    local subnet kind; subnet=$(lan_subnet); kind=$(firewall_kind)
    case $kind in
        ufw) sudo ufw status | grep -qE "^$PORT/tcp +ALLOW +$subnet" \
                 && ok "ufw allows $subnet → port $PORT" || fail "No ufw rule for port $PORT" ;;
        firewalld) sudo firewall-cmd --list-rich-rules | grep -q "port=\"$PORT\"" \
                 && ok "firewalld allows port $PORT" || fail "No firewalld rule for port $PORT" ;;
        none) warn "No active firewall" ;;
    esac

    if has_hyprland; then
        { grep -qs wayvnc "$HYPR_LUA" || grep -qs wayvnc "$HYPR_CONF"; } \
            && ok "wayvnc starts with Hyprland" || warn "wayvnc not in Hyprland autostart"
    fi
    if has_i3; then
        grep -q x0vncserver "$I3_CONF" && ok "x0vncserver starts with i3" || warn "x0vncserver not in i3 autostart"
    fi
    local server; server=$(pgrep -u "$USER" -x 'wayvnc|x0vncserver' -l | awk '{print $2; exit}')
    is_listening && ok "Listening on port $PORT${server:+ ($server, $(running_session) session)}" \
        || fail "Not listening on port $PORT (session: $(running_session))"

    echo ""
    echo "  Connect from Linux:   vncviewer $(hostname).local     (or $(lan_ip))"
    echo "  Connect from Windows: TigerVNC Viewer → $(lan_ip)"
    has_hyprland && echo "  Hyprland login: $USER + the password in $CONF"
    has_i3 && echo "  i3 login: the same password (only its first 8 characters count)"
    echo ""
    [ "$FAILURES" -eq 0 ] && echo "${GRN}All checks passed.${RST}" \
        || echo "${RED}$FAILURES check(s) failed.${RST}"
}

# ============================================================================
# MAIN
# ============================================================================
case $MODE in
    full)     do_packages; do_config; do_firewall; do_autostart; do_start; do_check ;;
    password) do_password ;;
    start)    do_start ;;
    connect)  do_connect ;;
    remmina)  do_remmina ;;
    remove)   do_remove ;;
    check)    do_check ;;
esac

exit $(( FAILURES > 0 ))
