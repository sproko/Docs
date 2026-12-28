#!/bin/bash
# VNC Remote Desktop Setup — CachyOS + Hyprland
#
# Shares this box's live Hyprland session over VNC using wayvnc, so you can
# reach it from another Linux box (TigerVNC `vncviewer`) or Windows (TigerVNC
# Viewer). Real RDP isn't an option here: the Linux RDP servers either need
# GNOME/KDE or start a separate X session instead of showing your desktop.
#
# Security: username + password, encrypted with RSA-AES (TigerVNC supports it
# on Linux and Windows), and the firewall only lets the home LAN reach the port.
# Nothing is exposed to the internet; from outside, use an SSH tunnel:
#   ssh -L 5900:localhost:5900 <box>   then   vncviewer localhost
#
# Run as regular user (sudo is used where needed).
#
#   chmod +x vnc-setup.sh
#   ./vnc-setup.sh                 # menu (start here)
#   ./vnc-setup.sh --full          # packages, config, firewall, autostart, start
#   ./vnc-setup.sh --password      # set a new password and restart wayvnc
#   ./vnc-setup.sh --start         # start (or restart) wayvnc now
#   ./vnc-setup.sh --connect       # connect to another box with vncviewer
#   ./vnc-setup.sh --remove        # stop, close the firewall, drop autostart
#   ./vnc-setup.sh --check-only    # health check, changes nothing
#
# Works over SSH too: --full / --start find the logged-in Hyprland session's
# Wayland socket, so you can set up a box you aren't sitting at.
#
# The config (~/.config/wayvnc/) holds the password and stays machine-local;
# keep it out of dotfiles. The autostart line in hyprland.lua is safe to share:
# it only runs on boxes that have wayvnc and their own config.
#
# Deliberately no `set -e`: checks should keep going and report, not die on
# the first failure.
set -uo pipefail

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
    echo "  q) Quit"
    echo ""
    while [ -z "$MODE" ]; do
        read -r -p "  Choose [1-6, q]: " choice || exit 0
        case $choice in
            1)   MODE="full" ;;
            2)   MODE="password" ;;
            3)   MODE="start" ;;
            4)   MODE="connect" ;;
            5)   MODE="check" ;;
            6)   MODE="remove" ;;
            q|Q) exit 0 ;;
            *)   echo "  Please enter 1-6 or q." ;;
        esac
    done
fi

if [ -z "$MODE" ]; then
    sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
fi

# ============================================================================
# CONFIGURATION
# ============================================================================
PACKAGES=(wayvnc tigervnc)
PORT=5900
CONF_DIR="$HOME/.config/wayvnc"
CONF="$CONF_DIR/config"
RSA_KEY="$CONF_DIR/rsa_key.pem"
HYPR_LUA="$HOME/.config/hypr/hyprland.lua"
HYPR_CONF="$HOME/.config/hypr/hyprland.conf"
UFW_COMMENT="wayvnc LAN"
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

is_listening() { ss -ltn "sport = :$PORT" | grep -q LISTEN; }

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

write_config() {  # write_config PASSWORD
    ( umask 077; cat > "$CONF" <<EOF
# wayvnc server config for $(hostname) — $MARKER.
# Machine-local: holds a password, keep out of dotfiles.
# RSA-AES encryption (rsa_private_key_file) works with TigerVNC on Linux and Windows.
address=0.0.0.0
port=$PORT
enable_auth=true
username=$USER
password=$1
rsa_private_key_file=$RSA_KEY
EOF
    )
}

# ============================================================================
# STEPS
# ============================================================================
do_packages() {
    step "Packages"
    if ! command -v pacman >/dev/null; then
        warn "No pacman here — install wayvnc and tigervnc with this distro's package manager"
        return
    fi
    local missing=() p
    for p in "${PACKAGES[@]}"; do pacman -Q "$p" &>/dev/null || missing+=("$p"); done
    if [ ${#missing[@]} -eq 0 ]; then ok "All packages already installed"; return; fi
    sudo pacman -S --needed "${missing[@]}" && ok "Installed ${missing[*]}" \
        || fail "pacman failed for ${missing[*]}"
}

do_config() {
    step "Server config ($CONF)"
    mkdir -p "$CONF_DIR" && chmod 700 "$CONF_DIR"
    if [ -f "$RSA_KEY" ]; then
        ok "Encryption key already exists"
    else
        ssh-keygen -q -m pem -t rsa -b 3072 -N "" -f "$RSA_KEY" -C wayvnc \
            && rm -f "$RSA_KEY.pub" && ok "Created encryption key" \
            || { fail "Could not create $RSA_KEY"; return; }
    fi
    if [ -f "$CONF" ] && grep -q '^password=' "$CONF"; then
        ok "Config already exists — keeping its password (menu 2 changes it)"
        return
    fi
    write_config "$(read_password)" && ok "Wrote config (user: $USER)"
}

do_password() {
    step "Change password"
    [ -f "$RSA_KEY" ] || { do_config; return; }
    write_config "$(read_password)" && ok "Password updated"
    if pgrep -x wayvnc >/dev/null; then do_start; fi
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
    step "Autostart with Hyprland"
    if [ -f "$HYPR_LUA" ]; then
        if grep -q wayvnc "$HYPR_LUA"; then ok "hyprland.lua already starts wayvnc"; return; fi
        cat >> "$HYPR_LUA" <<EOF

-- Remote desktop ($MARKER). Guarded so boxes without wayvnc or its
-- machine-local config just skip it.
hl.on("hyprland.start", function()
    hl.exec_cmd("command -v wayvnc >/dev/null && [ -f ~/.config/wayvnc/config ] && wayvnc")
end)
EOF
        ok "Added wayvnc to hyprland.lua"
    elif [ -f "$HYPR_CONF" ]; then
        if grep -q wayvnc "$HYPR_CONF"; then ok "hyprland.conf already starts wayvnc"; return; fi
        printf '\n# Remote desktop (%s)\nexec-once = wayvnc\n' "$MARKER" >> "$HYPR_CONF"
        ok "Added wayvnc to hyprland.conf"
    else
        warn "No Hyprland config found — start wayvnc from your session's autostart yourself"
        return
    fi
    warn "hyprland config is in dotfiles — commit it if you want the other boxes to get it"
}

do_start() {
    step "Start wayvnc"
    command -v wayvnc >/dev/null || { fail "wayvnc isn't installed"; return; }
    [ -f "$CONF" ] || { fail "No config yet — run setup first"; return; }
    find_wayland_env || { fail "No Wayland session found — log in to Hyprland first"; return; }
    if pgrep -x wayvnc >/dev/null; then
        pkill -x wayvnc; sleep 1
        ok "Stopped the running wayvnc"
    fi
    setsid -f wayvnc >/dev/null 2>&1
    local i
    for i in 1 2 3 4 5; do is_listening && break; sleep 1; done
    is_listening && ok "wayvnc is listening on port $PORT" \
        || fail "wayvnc didn't start — run 'wayvnc -v' in a terminal to see why"
}

do_connect() {
    step "Connect to another box"
    command -v vncviewer >/dev/null || { fail "vncviewer missing — install tigervnc (menu 1)"; return; }
    local host; read -r -p "  Host (e.g. cachyos.local or 192.168.1.x): " host
    [ -n "$host" ] || return
    echo "  Log in as that box's user with its VNC password."
    setsid -f vncviewer "$host" >/dev/null 2>&1 && ok "Opened vncviewer → $host"
}

do_remove() {
    step "Remove"
    confirm "Stop wayvnc, close the firewall rule and drop the autostart line?" || return
    pgrep -x wayvnc >/dev/null && pkill -x wayvnc && ok "Stopped wayvnc"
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
    else
        warn "Autostart line wasn't added by this script — left in place (it's guarded by the config check)"
    fi
    if [ -d "$CONF_DIR" ] && confirm "Also delete $CONF_DIR (password + key)?"; then
        rm -rf "$CONF_DIR" && ok "Deleted $CONF_DIR"
    fi
}

do_check() {
    step "Health check"
    local p
    for p in "${PACKAGES[@]}"; do
        pacman -Q "$p" &>/dev/null && ok "$p installed" || fail "$p missing"
    done
    if [ -f "$CONF" ]; then
        [ "$(stat -c %a "$CONF")" = "600" ] && ok "Config present, private (600)" \
            || warn "Config readable by others — chmod 600 $CONF"
        grep -q '^enable_auth=true' "$CONF" && ok "Password login enabled" || fail "enable_auth isn't true"
        [ -f "$RSA_KEY" ] && ok "Encryption key present" || fail "Encryption key missing"
    else
        fail "No config at $CONF"
    fi

    local subnet kind; subnet=$(lan_subnet); kind=$(firewall_kind)
    case $kind in
        ufw) sudo ufw status | grep -qE "^$PORT/tcp +ALLOW +$subnet" \
                 && ok "ufw allows $subnet → port $PORT" || fail "No ufw rule for port $PORT" ;;
        firewalld) sudo firewall-cmd --list-rich-rules | grep -q "port=\"$PORT\"" \
                 && ok "firewalld allows port $PORT" || fail "No firewalld rule for port $PORT" ;;
        none) warn "No active firewall" ;;
    esac

    { grep -qs wayvnc "$HYPR_LUA" || grep -qs wayvnc "$HYPR_CONF"; } \
        && ok "Starts with Hyprland" || warn "Not in Hyprland autostart"
    is_listening && ok "Listening on port $PORT" || fail "Not listening on port $PORT"

    echo ""
    echo "  Connect from Linux:   vncviewer $(hostname).local     (or $(lan_ip))"
    echo "  Connect from Windows: TigerVNC Viewer → $(lan_ip)"
    echo "  Login: $USER + the password in $CONF"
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
    remove)   do_remove ;;
    check)    do_check ;;
esac

exit $(( FAILURES > 0 ))
