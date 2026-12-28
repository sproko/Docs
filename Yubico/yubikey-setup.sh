#!/bin/bash
# YubiKey Setup — CachyOS (Arch-based)
#
# Gets a box ready to use YubiKey 5 series keys for:
#   - FIDO2 / WebAuthn in browsers (Firefox, Zen, Chrome) — works once udev +
#     libfido2 are in place; nothing to configure per site here
#   - SSH to the home Linux boxes using resident ed25519-sk keys (the private
#     key handle lives ON the YubiKey, so any PC can pull it back with --restore)
#   - Optional: touch-to-sudo via pam_u2f (password still works as fallback)
#
# Run as regular user (sudo is used where needed).
#
#   chmod +x yubikey-setup.sh
#   ./yubikey-setup.sh                # menu (start here)
#   ./yubikey-setup.sh --full         # packages + PIN + SSH keys for each YubiKey
#   ./yubikey-setup.sh --packages     # packages + pcscd only
#   ./yubikey-setup.sh --pin          # set/check the FIDO2 PIN on each key
#   ./yubikey-setup.sh --ssh          # create a resident SSH key on each key
#   ./yubikey-setup.sh --restore      # new PC: pull resident SSH keys off a key
#   ./yubikey-setup.sh --connect      # let the YubiKey log in to another box from here
#                                     # (or --connect=[user@]host)
#   ./yubikey-setup.sh --sshd         # let other boxes SSH into this one
#   ./yubikey-setup.sh --join         # let every box you can reach reach the others
#   ./yubikey-setup.sh --list         # your boxes, and which are connected right now
#   ./yubikey-setup.sh --pam-sudo     # opt-in: touch YubiKey for sudo
#   ./yubikey-setup.sh --check-only   # health check, changes nothing
#
# Second PC, same YubiKey: use the menu's "Add this machine" (or --restore), not
# --ssh/--full. Those create keys; they skip a YubiKey that already has yours.
#
# Multiple keys (carry key + backups): the per-key steps loop, asking you to
# insert ONE key at a time. Do every key, backups included — a backup that
# was never enrolled isn't a backup.
#
# Deliberately no `set -e`: per-key loops and checks should keep going and
# report, not die on the first failure.
set -uo pipefail

# ============================================================================
# FLAGS
# ============================================================================
MODE=""
SSH_APP_ARG=""
CONNECT_ARG=""
CONNECT_GIVEN=0
for arg in "$@"; do
    case $arg in
        --full)        MODE="full" ;;
        --packages)    MODE="packages" ;;
        --pin)         MODE="pin" ;;
        --ssh)         MODE="ssh" ;;
        --restore)     MODE="restore" ;;
        --connect)     MODE="connect" ;;
        --connect=*)   MODE="connect"; CONNECT_ARG="${arg#*=}"; CONNECT_GIVEN=1 ;;
        --sshd)        MODE="sshd" ;;
        --join)        MODE="join" ;;
        --list)        MODE="list" ;;
        --pam-sudo)    MODE="pam" ;;
        --check-only)  MODE="check" ;;
        --ssh-app=*)   SSH_APP_ARG="${arg#*=}" ;;
    esac
done

# No arguments at a terminal: menu. Anything else unrecognised (--help, or no
# arguments from a pipe/script) still prints the usage text below.
if [ $# -eq 0 ] && [ -t 0 ] && [ -t 1 ]; then
    echo ""
    echo "YubiKey setup — $HOSTNAME"
    echo ""
    echo "  1) Add this machine to a YubiKey that is already set up"
    echo "     (packages, copy its SSH key here, check — creates nothing on the key)"
    echo "  2) Set up a new YubiKey (PIN, SSH key, check)"
    echo "  3) Touch for sudo"
    echo "  4) Check only (changes nothing)"
    echo "  5) Connect this machine to another box"
    echo "     (copy the public key there, test it, update ~/.ssh/config)"
    echo "  6) Let other boxes connect to this one (starts the SSH server)"
    echo "  7) Join all my boxes together"
    echo "     (sets up every box this one can reach, so each can reach the others)"
    echo "  8) List my boxes, and which are connected right now (changes nothing)"
    echo "  q) Quit"
    echo ""
    while [ -z "$MODE" ]; do
        read -r -p "  Choose [1-8, q]: " choice || exit 0
        case $choice in
            1)   MODE="add" ;;
            2)   MODE="new" ;;
            3)   MODE="pam" ;;
            4)   MODE="check" ;;
            5)   MODE="connect" ;;
            6)   MODE="sshd" ;;
            7)   MODE="join" ;;
            8)   MODE="list" ;;
            q|Q) exit 0 ;;
            *)   echo "  Please enter a number from 1 to 8, or q." ;;
        esac
    done
fi

if [ -z "$MODE" ]; then
    sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'
    echo ""
    echo "  --ssh-app=NAME   Label for resident SSH keys (default: ssh:\$USER)."
    echo "                   A label already on the YubiKey is skipped, never replaced."
    exit 1
fi

# ============================================================================
# CONFIGURATION
# ============================================================================
PACKAGES=(yubikey-manager libfido2 pcsclite ccid pam-u2f openssh)
SSH_DIR="$HOME/.ssh"
SSH_CONFIG="$SSH_DIR/config"
SSH_APP="${SSH_APP_ARG:-ssh:$USER}"
SSH_COMMENT="$USER@$HOSTNAME-yubikey"
U2F_DIR="$HOME/.config/Yubico"
U2F_KEYS="$U2F_DIR/u2f_keys"
PAM_ORIGIN="pam://$HOSTNAME"
PAM_SUDO="/etc/pam.d/sudo"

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

key_count() { ykman list --serials 2>/dev/null | grep -c . ; }

# Waits until exactly one YubiKey is plugged in; echoes its serial.
wait_for_single_key() {
    local n
    while true; do
        n=$(key_count)
        if [ "$n" -eq 1 ]; then
            ykman list --serials | head -1
            return 0
        fi
        if [ "$n" -eq 0 ]; then
            read -r -p "  Insert a YubiKey and press Enter (or q to stop) " r >&2
        else
            read -r -p "  $n keys detected — leave only ONE plugged in, then Enter (or q) " r >&2
        fi
        [ "${r:-}" = "q" ] && return 1
    done
}

wait_for_removal() {
    while [ "$(key_count)" -gt 0 ]; do
        read -r -p "  Remove the key and press Enter " _ >&2
    done
}

# Runs fn once per key the user inserts, until they say stop.
for_each_key() {
    local fn="$1" serial
    while true; do
        serial=$(wait_for_single_key) || break
        echo "  Key serial: $serial"
        "$fn" "$serial"
        wait_for_removal
        confirm "Do another key?" || break
    done
}

# ============================================================================
# STEPS
# ============================================================================
# Old package lists name files the mirrors have deleted (404). Refreshing the lists
# alone risks a half-updated Arch system, so the retry is a full update, asked first.
offer_update() {  # offer_update <box>
    warn "The install failed on $1. Its package lists are probably out of date (404 errors)."
    echo "  A full update usually fixes that. It updates every package on $1, asks"
    echo "  before it starts, and may need a reboot afterwards."
    confirm "Run the full update (sudo pacman -Syu) and try again?"
}

do_packages() {
    step "Installing packages: ${PACKAGES[*]}"
    if pacman -Q "${PACKAGES[@]}" &>/dev/null; then
        ok "Already installed"
    elif sudo pacman -S --needed --noconfirm "${PACKAGES[@]}" \
        || { offer_update "$HOSTNAME" && sudo pacman -Syu --needed "${PACKAGES[@]}"; }; then
        ok "Packages installed"
    else
        fail "The packages are not installed, so stopping here. Fix pacman, then run this again."
        return 1
    fi

    step "Enabling pcscd (needed for ykman PIV/OATH)"
    sudo systemctl enable --now pcscd.socket && ok "pcscd.socket enabled" \
        || fail "Could not enable pcscd.socket"

    # libfido2 ships the udev rules that give the logged-in user access to
    # the key's hidraw device. Reload so a key plugged in now is picked up.
    sudo udevadm control --reload-rules && sudo udevadm trigger
    ok "udev rules reloaded (replug any key that was already in)"
}

pin_for_key() {
    local serial="$1" info
    info=$(ykman --device "$serial" fido info 2>&1)
    if echo "$info" | grep -qi "PIN:.*not set"; then
        warn "No FIDO2 PIN set on $serial — setting one now (6+ chars; 8 wrong tries locks FIDO2)"
        ykman --device "$serial" fido access change-pin && ok "PIN set on $serial" \
            || fail "PIN not set on $serial"
    else
        ok "PIN already set on $serial ($(echo "$info" | grep -i 'PIN:' | sed 's/^ *//'))"
    fi
}

do_pin() {
    step "FIDO2 PIN for each YubiKey"
    for_each_key pin_for_key
}

# Is it safe to create a resident SSH key on this YubiKey? 0 = yes.
# A file check in ~/.ssh isn't enough: on a second PC the file is missing but the
# key is on the YubiKey, and creating it again with the same label replaces it.
ssh_slot_free() {
    local serial="$1" csv apps
    echo "  Checking $serial for existing SSH keys — ykman will ask for the PIN."
    csv=$(ykman --device "$serial" fido credentials list --csv) || csv=""
    # The header row is printed even with no credentials, so its absence means the
    # listing failed (wrong PIN, no PIN, old ykman), not that the key is empty.
    if [[ "$csv" != credential_id,rp_id,* ]]; then
        fail "Could not list the credentials on $serial — not creating an SSH key"
        return 1
    fi
    apps=$(echo "$csv" | tr -d '\r"' | cut -d, -f2 | grep '^ssh:')
    if echo "$apps" | grep -qxF -- "$SSH_APP"; then
        warn "YubiKey $serial already has an SSH key '$SSH_APP' — leaving it alone"
        echo "    To use it on this PC, run ./yubikey-setup.sh and pick"
        echo "    \"Add this machine to a YubiKey that is already set up\" (or use --restore)."
        return 1
    fi
    if [ -n "$apps" ]; then
        warn "YubiKey $serial already has other SSH keys: $(echo "$apps" | paste -sd' ')"
        confirm "Add a separate key '$SSH_APP' next to them?" || return 1
    fi
}

ssh_for_key() {
    local serial="$1" file="$SSH_DIR/id_ed25519_sk_$serial"
    if [ -f "$file" ]; then
        warn "$file already exists — skipping (delete it to regenerate)"
        return
    fi
    ssh_slot_free "$serial" || return
    echo "  Creating resident key '$SSH_APP' — enter the PIN, then touch the key when it blinks."
    if ssh-keygen -t ed25519-sk -O resident -O verify-required \
        -O application="$SSH_APP" -C "$SSH_COMMENT-$serial" -f "$file" -N ""; then
        ok "Created $file"
        echo "  Public key (add to ~/.ssh/authorized_keys on each home box):"
        echo "    $(cat "$file.pub")"
    else
        fail "ssh-keygen failed for $serial (PIN set? firmware 5.2.3+ needed for ed25519-sk)"
    fi
}

do_ssh() {
    step "Resident SSH keys (application: $SSH_APP)"
    mkdir -p "$SSH_DIR" && chmod 700 "$SSH_DIR"
    for_each_key ssh_for_key
    echo ""
    echo "  Next: ./yubikey-setup.sh --connect  (copies the public key to another box,"
    echo "  tests it and updates ~/.ssh/config)"
}

# Same SSH key? Compares public keys: the private files differ on every download.
same_pub() {
    [ -f "$1" ] && [ -f "$2" ] \
        && [ "$(awk '{print $1, $2; exit}' "$1")" = "$(awk '{print $1, $2; exit}' "$2")" ]
}

# Moves one downloaded key pair into ~/.ssh, never replacing a file unasked.
install_restored() {
    local f="$1" serial="$2" dest d
    local short="$SSH_DIR/id_ed25519_sk_$serial"
    local long="$SSH_DIR/$(basename "$f")_$serial"
    for d in "$short" "$long"; do
        if [ -e "$d" ] && same_pub "$f.pub" "$d.pub"; then
            ok "Already on this PC: $d"
            return
        fi
    done
    dest="$short"
    [ -e "$short" ] || [ -e "$short.pub" ] && dest="$long"
    if [ -e "$dest" ] || [ -e "$dest.pub" ]; then
        warn "$dest already exists and is a different key"
        confirm "Replace it? (the old files are kept as .bak-<date>)" \
            || { warn "Kept $dest — this key was not restored"; return; }
        local stamp; stamp=$(date +%Y%m%d%H%M%S)
        for d in "$dest" "$dest.pub"; do
            [ -e "$d" ] || continue
            mv "$d" "$d.bak-$stamp" || { fail "Could not back up $d"; return; }
        done
    fi
    if mv "$f" "$dest" && mv "$f.pub" "$dest.pub" && chmod 600 "$dest"; then
        ok "Restored $dest"
        echo "    To use it, run ./yubikey-setup.sh --connect"
    else
        fail "Could not write $dest"
    fi
}

do_restore() {
    step "Restoring resident SSH keys from a YubiKey onto this PC"
    mkdir -p "$SSH_DIR" && chmod 700 "$SSH_DIR"
    local serial
    serial=$(wait_for_single_key) || return
    # Without this check a failed mktemp would leave the keys in the current folder.
    local tmp; tmp=$(mktemp -d) && [ -d "$tmp" ] || { fail "Could not create a temporary folder"; return; }
    # ssh-keygen -K writes the handles into the current directory.
    if (cd "$tmp" && ssh-keygen -K -N ""); then
        local f found=0
        for f in "$tmp"/id_*_sk_rk*; do
            [[ "$f" == *.pub ]] || [ ! -f "$f" ] && continue
            found=1
            install_restored "$f" "$serial"
        done
        [ "$found" -eq 1 ] || fail "No resident SSH keys on $serial"
    else
        fail "Nothing restored (wrong PIN, or no resident keys on $serial)"
    fi
    rm -rf "$tmp"   # may still hold handles that were not installed
}

# These values go into commands and ~/.ssh/config, so allow only plain names.
valid_host() { local LC_ALL=C; [[ "$1" =~ ^[A-Za-z0-9:][A-Za-z0-9.:_-]*$ ]]; }
valid_user() { local LC_ALL=C; [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; }

# Sets KEYS to the YubiKey key files to use (several when there are backup keys).
choose_keys() {
    local f found=() i ans
    for f in "$SSH_DIR"/id_ed25519_sk_*; do
        [[ "$f" == *.pub || "$f" == *.bak-* ]] && continue
        [ -f "$f" ] && [ -f "$f.pub" ] && found+=("$f")
    done
    if [ "${#found[@]}" -eq 0 ]; then
        fail "No YubiKey SSH key files in $SSH_DIR — run option 1 (or --restore) first"
        return 1
    fi
    KEYS=("${found[@]}")
    [ "${#found[@]}" -eq 1 ] && return 0
    echo "  Several YubiKey SSH keys are on this PC:"
    for i in "${!found[@]}"; do echo "    $((i+1))) $(basename "${found[$i]}")"; done
    while true; do
        read -r -p "  Which one? [1-${#found[@]}, a = all, q]: " ans || return 1
        case $ans in
            a|A) return 0 ;;
            q|Q) return 1 ;;
        esac
        if [[ "$ans" =~ ^[1-9][0-9]?$ ]] && [ "$ans" -le "${#found[@]}" ]; then
            KEYS=("${found[$((ans-1))]}")
            return 0
        fi
    done
}

# Does a Host line in ~/.ssh/config name this box? (exact names, not wildcards)
host_in_config() {
    [ -f "$SSH_CONFIG" ] && awk -v h="$1" '
        { sub(/^[ \t]+/, ""); sub(/\r$/, "") }
        tolower($0) ~ /^host[ \t=]/ {
            sub(/^[A-Za-z]+[ \t]*=?[ \t]*/, ""); gsub(/"/, "")
            n = split($0, a, /[ \t]+/)
            for (i = 1; i <= n; i++) if (tolower(a[i]) == tolower(h)) found = 1
        }
        END { exit !found }' "$SSH_CONFIG"
}

config_block() {  # config_block <host> <user> [address] [port], uses KEYS
    local k
    echo "Host $1"
    [ -n "${3:-}" ] && [ "$3" != "$1" ] && echo "    HostName $3"
    [ -n "${4:-}" ] && [ "$4" != 22 ] && echo "    Port $4"
    echo "    User $2"
    for k in "${KEYS[@]}"; do echo "    IdentityFile ~/.ssh/$(basename "$k")"; done
    echo "    IdentitiesOnly yes"
}

# ssh uses the first value it finds, so an earlier "Host *" can beat our block.
check_config() {  # check_config <host> <user>
    local host="$1" user="$2" got k bad=0
    got=$(ssh -G "$host" 2>/dev/null)
    echo "$got" | grep -qxF "user $user" || bad=1
    echo "$got" | grep -qxF "identitiesonly yes" || bad=1
    for k in "${KEYS[@]}"; do
        echo "$got" | grep -qxF -e "identityfile ~/.ssh/$(basename "$k")" -e "identityfile $k" || bad=1
    done
    return $bad
}

append_config() {  # append_config <text>: backs up, then adds at the end
    local bak existed=0
    if [ -e "$SSH_CONFIG" ]; then
        existed=1
        bak="$SSH_CONFIG.bak-$(date +%Y%m%d%H%M%S)"
        # Two runs in one second: keep the first backup, it is the older content.
        [ -e "$bak" ] || cp -pL "$SSH_CONFIG" "$bak" \
            || { fail "Could not back up $SSH_CONFIG — not changed"; return 1; }
        ok "Backup: $bak"
    fi
    # >> rather than replacing the file: a symlinked config stays a symlink.
    {
        if [ "$existed" -eq 1 ] && [ -s "$SSH_CONFIG" ]; then
            [ -n "$(tail -c1 "$SSH_CONFIG")" ] && echo ""
            echo ""
        fi
        echo "$1"
    } >> "$SSH_CONFIG" && chmod 600 "$SSH_CONFIG" || { fail "Could not write $SSH_CONFIG"; return 1; }
}

update_config() {  # update_config <host> <user>
    local host="$1" user="$2" block
    block=$(config_block "$host" "$user")
    if host_in_config "$host"; then
        if check_config "$host" "$user"; then
            ok "$SSH_CONFIG is already set up for $host"
        else
            warn "$SSH_CONFIG already has a Host entry for $host — not changing it"
            echo "  To use the YubiKey there, edit that entry to match:"
            echo ""
            echo "$block" | sed 's/^/    /'
        fi
        return
    fi
    echo ""
    echo "  To make 'ssh $host' use the YubiKey, this goes at the end of $SSH_CONFIG:"
    echo ""
    echo "$block" | sed 's/^/    /'
    echo ""
    confirm "Add it?" || { warn "Config not changed"; return; }

    append_config "$block" || return

    if check_config "$host" "$user"; then
        ok "Added — from now on: ssh $host"
    else
        warn "Added, but an earlier entry in your SSH config overrides part of it."
        echo "    'ssh -G $host' shows what ssh will use; move the new block above that entry."
    fi
}

connect_box() {  # connect_box <host> <user>
    local host="$1" user="$2" k args=()
    echo ""
    echo "  If ssh asks whether to trust $host, compare the fingerprint with what this"
    echo "  prints on $host, then answer yes:"
    echo "    ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"
    echo "  Copying normally asks for $user's login password on $host."
    for k in "${KEYS[@]}"; do
        args+=(-i "$k")
        if ssh-copy-id -i "$k.pub" "$user@$host"; then
            ok "$host has the public key $(basename "$k").pub"
        else
            fail "Could not copy the key to $host"
            echo "    Is it on, and is its SSH server running? (option 6 or --sshd, run on $host)"
            return
        fi
    done

    step "Testing $user@$host — enter the YubiKey PIN, then touch it when it blinks"
    # Only the YubiKey may log in here, or the test proves nothing: no password, no
    # already-open connection, and no other keys from the config (-F none) unless the
    # box has its own entry, which may hold an address or port we need.
    host_in_config "$host" || args+=(-F none)
    if ssh -n "${args[@]}" -o IdentitiesOnly=yes -o PreferredAuthentications=publickey \
        -o ControlPath=none "$user@$host" true; then
        ok "Logged in to $host with the YubiKey"
    else
        fail "Test login to $host failed — $SSH_CONFIG not changed"
        return
    fi
    update_config "$host" "$user"
}

do_connect() {
    step "Connect this machine to another box"
    echo "  Uses the SSH key you already have. It creates no key and changes nothing"
    echo "  on the YubiKey, so options 1 and 2 don't need to be run again."
    KEYS=()
    choose_keys || return
    local host user
    if [ "$CONNECT_GIVEN" -eq 1 ]; then
        host="${CONNECT_ARG##*@}"; user="$USER"
        [[ "$CONNECT_ARG" == *@* ]] && user="${CONNECT_ARG%@*}"
        if ! valid_host "$host" || ! valid_user "$user"; then
            fail "Not a valid [user@]host: '$CONNECT_ARG'"
            return
        fi
        connect_box "$host" "$user"
        echo ""
        confirm "Connect to another box?" || return
    fi
    while true; do
        while true; do
            read -r -p "  Box name or IP address (q to stop): " host || return
            [ "$host" = "q" ] && return
            valid_host "$host" && break
            echo "  Letters, digits, dots, dashes, underscores and colons only."
        done
        while true; do
            read -r -p "  Username on $host [$USER]: " user || return
            user="${user:-$USER}"
            valid_user "$user" && break
            echo "  Letters, digits, dots, dashes and underscores only."
        done
        connect_box "$host" "$user"
        echo ""
        confirm "Connect to another box?" || return
    done
}

# --- option 7 -----------------------------------------------------------------

# Boxes in ~/.ssh/config that log in with a YubiKey key; one "name user address port" per line.
yubikey_boxes() {
    local h got
    [ -f "$SSH_CONFIG" ] || return
    awk '{ sub(/^[ \t]+/, ""); sub(/\r$/, "") }
         tolower($0) ~ /^host[ \t=]/ {
             sub(/^[A-Za-z]+[ \t]*=?[ \t]*/, ""); gsub(/"/, "")
             n = split($0, a, /[ \t]+/); for (i = 1; i <= n; i++) if (!seen[a[i]]++) print a[i] }' "$SSH_CONFIG" |
    while read -r h; do
        valid_host "$h" && [ "$h" != "$HOSTNAME" ] || continue   # also drops wildcards
        got=$(ssh -G "$h" 2>/dev/null </dev/null)
        echo "$got" | grep -q '^identityfile .*/id_ed25519_sk_' || continue
        echo "$got" | awk -v h="$h" '$1=="user"{u=$2} $1=="hostname"{a=$2} $1=="port"{p=$2}
            END { if (u != "git") print h, u, a, p }'
    done
}

authorize_key() {  # authorize_key <pub file>: let that key log in to this box
    local auth="$SSH_DIR/authorized_keys" blob
    blob=$(awk '{print $2; exit}' "$1")
    [ -n "$blob" ] || return 1
    grep -qsF -- "$blob" "$auth" && return 0
    { [ -s "$auth" ] && [ -n "$(tail -c1 "$auth")" ] && echo ""; cat "$1"; } >> "$auth" \
        && chmod 600 "$auth" && ok "$HOSTNAME now accepts $(basename "$1" .pub)"
}

# Runs ON each box, sent over ssh by join_payload. Installs the key files that came
# along (FILES: name, private, public in base64) and adds PEERS to its SSH config.
join_here() {
    local i name priv pub dest text="" host user addr port
    mkdir -p "$SSH_DIR" && chmod 700 "$SSH_DIR" || { fail "Could not create $SSH_DIR"; return; }
    umask 077
    KEYS=()
    for ((i = 0; i < ${#FILES[@]}; i += 3)); do
        name="${FILES[i]}"; dest="$SSH_DIR/$name"
        priv=$(mktemp) && pub=$(mktemp) || { fail "Could not create a temporary file"; return; }
        echo "${FILES[i+1]}" | base64 -d > "$priv"; echo "${FILES[i+2]}" | base64 -d > "$pub"
        if [ -e "$dest" ] && same_pub "$pub" "$dest.pub"; then
            ok "Key file already there: $name"; KEYS+=("$dest")
        elif [ -e "$dest" ] || { [ -e "$dest.pub" ] && ! same_pub "$pub" "$dest.pub"; }; then
            fail "A different $name is already there — left alone"
        elif cp "$priv" "$dest" && cp "$pub" "$dest.pub" && chmod 600 "$dest"; then
            ok "Key file copied: $name"; KEYS+=("$dest")
        else
            fail "Could not write $dest"
        fi
        rm -f "$priv" "$pub"
    done
    [ "${#KEYS[@]}" -gt 0 ] || return
    for i in "${KEYS[@]}"; do authorize_key "$i.pub"; done

    while read -r host user addr port; do
        [ -n "$host" ] || continue
        if host_in_config "$host"; then
            check_config "$host" "$user" && ok "Already set up for $host" \
                || warn "Already has its own SSH config entry for $host — left alone"
        else
            text+="${text:+$'\n\n'}$(config_block "$host" "$user" "$addr" "$port")"
        fi
    done <<< "$PEERS"
    if [ -n "$text" ]; then
        append_config "$text" || return
        while read -r host user addr port; do
            [[ "$text" == *"Host $host"$'\n'* ]] || continue
            check_config "$host" "$user" && ok "Added $host" \
                || warn "Added $host, but an earlier entry in the SSH config overrides part of it"
        done <<< "$PEERS"
    fi
    while read -r host user addr port; do
        [ -n "$host" ] || continue
        timeout 5 bash -c "exec 3<>/dev/tcp/$addr/$port" 2>/dev/null \
            || warn "Can't reach $host from here (off, name not found, or its firewall blocks SSH)"
    done <<< "$PEERS"
}

join_payload() {  # join_payload <peers>: prints the script that a box runs
    local PEERS="$1" FILES=() k
    for k in "${KEYS[@]}"; do
        FILES+=("$(basename "$k")" "$(base64 -w0 "$k")" "$(base64 -w0 "$k.pub")")
    done
    echo 'set -uo pipefail; FAILURES=0; HOSTNAME=${HOSTNAME:-$(uname -n)}'
    echo 'SSH_DIR="$HOME/.ssh"; SSH_CONFIG="$SSH_DIR/config"'
    declare -p RED GRN YLW RST PEERS FILES
    declare -f ok warn fail same_pub host_in_config config_block check_config \
        append_config authorize_key join_here
    echo 'join_here; exit $(( FAILURES > 0 ))'
}

join_box() {  # join_box <name> <peers> <socket>; 0 = done, 1 = problem, 2 = no connection
    local box="$1" peers="$2" sock="$3" rc=0
    echo "  Enter the PIN and touch the YubiKey when asked."
    # One login, reused for every step below, then closed.
    ssh -fN -o ControlMaster=yes -o ControlPath="$sock" -o ControlPersist=no \
        -o ConnectTimeout=8 "$box" || return 2
    local mux=(ssh -o ControlMaster=no -o ControlPath="$sock")
    if ! "${mux[@]}" -n "$box" "pacman -Q ${PACKAGES[*]} >/dev/null 2>&1"; then
        if confirm "$box is missing YubiKey packages. Install them? (asks for the sudo password there)"; then
            local after="systemctl enable --now pcscd.socket && udevadm control --reload-rules && udevadm trigger"
            if "${mux[@]}" -t "$box" "sudo sh -c 'pacman -S --needed --noconfirm ${PACKAGES[*]} && $after'" \
                || { offer_update "$box" && "${mux[@]}" -t "$box" "sudo sh -c 'pacman -Syu --needed ${PACKAGES[*]} && $after'"; }; then
                ok "Packages installed"
            else
                fail "The packages are not installed on $box"; rc=1
            fi
        else
            warn "Skipped — the YubiKey won't work when plugged into $box until they are installed"
            rc=1
        fi
    fi
    join_payload "$peers" | "${mux[@]}" "$box" bash -s || rc=1
    "${mux[@]}" -O exit "$box" 2>/dev/null
    return $rc
}

do_join() {
    step "Join all my boxes together"
    KEYS=()
    choose_keys || return
    local boxes=() line
    while read -r line; do [ -n "$line" ] && boxes+=("$line"); done < <(yubikey_boxes)
    if [ "${#boxes[@]}" -eq 0 ]; then
        fail "No boxes in $SSH_CONFIG use the YubiKey yet — run option 5 for each one first"
        return
    fi
    echo "  Boxes: $HOSTNAME (this one)"
    for line in "${boxes[@]}"; do echo "         ${line%% *}"; done
    echo ""
    echo "  This will:"
    echo "    - let your YubiKey log in to $HOSTNAME"
    echo "    - on each other box: copy the YubiKey key file, install the YubiKey packages"
    echo "      if they're missing (asks first), and add the other boxes to ~/.ssh/config"
    echo "  It creates no key and changes nothing on the YubiKey. Existing SSH config"
    echo "  entries and different key files are left alone."
    confirm "Go ahead?" || return

    if ! systemctl is-active --quiet sshd; then
        warn "The SSH server isn't running here, so the others can't reach $HOSTNAME yet (option 6)"
    fi
    local k
    for k in "${KEYS[@]}"; do authorize_key "$k.pub" || fail "Could not update $SSH_DIR/authorized_keys"; done

    local tmp; tmp=$(mktemp -d) && [ -d "$tmp" ] || { fail "Could not create a temporary folder"; return; }
    local i j name peers done_=() problem=() skipped=()
    for i in "${!boxes[@]}"; do
        name="${boxes[$i]%% *}"
        peers="$HOSTNAME $USER $HOSTNAME 22"
        for j in "${!boxes[@]}"; do [ "$i" = "$j" ] || peers+=$'\n'"${boxes[$j]}"; done
        step "$name"
        join_box "$name" "$peers" "$tmp/$i"
        case $? in
            0) done_+=("$name") ;;
            2) warn "Could not connect to $name — skipped"; skipped+=("$name") ;;
            *) problem+=("$name") ;;
        esac
    done
    rm -rf "$tmp"

    step "Summary"
    [ "${#done_[@]}" -gt 0 ] && ok "Joined: ${done_[*]}"
    [ "${#problem[@]}" -gt 0 ] && fail "Needs a look (see above): ${problem[*]}"
    [ "${#skipped[@]}" -gt 0 ] && fail "Not reached: ${skipped[*]} — switch on, then run this again"
    echo "  The first time one box connects to another, ssh asks whether to trust it."
    echo "  New box later: option 6 on it, option 5 from here, then this again."
}

# --- option 8 -----------------------------------------------------------------

# Prints "place name user state ips" for one box. Only opens the port, so no login.
probe_box() {  # probe_box <place> <name> <user> <address> <port>
    local state=off ips
    timeout 3 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$4" "$5" 2>/dev/null && state=on
    ips=$(timeout 3 getent ahosts "$4" 2>/dev/null | awk '{print $1}' | sort -u | paste -sd,)
    echo "$1 $2 $3 $state ${ips:-$4}"
}

# Reads peer addresses, prints one line per machine: its name if known, and how many.
show_peers() {  # show_peers <probe_box lines>
    local n ip name found=0
    while read -r n ip; do
        found=1
        name=$(awk -v ip="$ip" '{ k = split($5, a, ","); for (i = 1; i <= k; i++) if (a[i] == ip) { print $2; exit } }' <<< "$1")
        [ -n "$name" ] || name=$(timeout 2 getent hosts "$ip" 2>/dev/null | awk '{print $2; exit}')
        [ "$n" -gt 1 ] && n=" — $n connections" || n=""
        echo "    ${name:-$ip}${name:+ ($ip)}$n"
    done < <(sort | uniq -c)
    [ "$found" -eq 1 ] || echo "    none"
}

do_list() {
    step "Boxes set up on $HOSTNAME"
    local boxes=() line i probes="" name user state ports=22
    while read -r line; do [ -n "$line" ] && boxes+=("$line"); done < <(yubikey_boxes)
    if [ "${#boxes[@]}" -eq 0 ]; then
        warn "None yet — option 5 (--connect) adds one"
    else
        # shellcheck disable=SC2086  # each line is "name user address port"
        probes=$(for i in "${!boxes[@]}"; do probe_box "$i" ${boxes[$i]} & done; wait)
        probes=$(sort -n <<< "$probes")
        while read -r _ name user state _; do
            line=$(printf '%-20s user %-12s' "$name" "$user")
            [ "$state" = on ] && ok "$line SSH is on" || warn "$line not answering"
        done <<< "$probes"
        for line in "${boxes[@]}"; do ports+=" ${line##* }"; done
    fi

    step "SSH connections open right now"
    local open
    open=$(ss -Htn state established 2>/dev/null) || { fail "Could not list connections (ss)"; return; }
    # Lines become "local-port peer-port peer-address". Incoming means port 22 here:
    # reading a custom sshd port needs root.
    open=$(awk '{ l = $3; p = $4; a = p; sub(/.*:/, "", l); sub(/.*:/, "", p); sub(/:[^:]*$/, "", a)
                  gsub(/[][]/, "", a); sub(/%.*/, "", a); sub(/^::ffff:/, "", a); print l, p, a }' <<< "$open")
    echo "  From $HOSTNAME to:"
    awk -v ports="$ports" 'BEGIN { n = split(ports, x, " "); for (i = 1; i <= n; i++) want[x[i]] }
                           $2 in want && $1 != 22 { print $3 }' <<< "$open" | show_peers "$probes"
    echo "  To $HOSTNAME from:"
    awk '$1 == 22 { print $3 }' <<< "$open" | show_peers "$probes"
}

do_sshd() {
    step "Let other boxes connect to this one"
    command -v sshd >/dev/null || { fail "openssh is not installed — run option 1 or --packages first"; return; }
    if systemctl is-active --quiet sshd && systemctl is-enabled --quiet sshd; then
        ok "The SSH server is already running and starts at boot"
    else
        echo "  This starts the SSH server now and at every boot. Its settings, including"
        echo "  password login, stay as they are."
        confirm "Start it?" || return
        sudo systemctl enable --now sshd
        systemctl is-active --quiet sshd && ok "The SSH server is running" \
            || { fail "The SSH server is not running (see: systemctl status sshd)"; return; }
    fi
    if systemctl is-active --quiet ufw; then
        warn "ufw is active. If other boxes can't connect:  sudo ufw allow ssh"
    fi
    if systemctl is-active --quiet firewalld; then
        warn "firewalld is active. If other boxes can't connect:"
        echo "    sudo firewall-cmd --permanent --add-service=ssh && sudo firewall-cmd --reload"
    fi
    echo "  Next: on the box you want to connect FROM, run option 5 (--connect)."
}

pam_for_key() {
    local serial="$1" line
    echo "  Touch the key when it blinks."
    if [ ! -s "$U2F_KEYS" ]; then
        line=$(pamu2fcfg -o "$PAM_ORIGIN" -i "$PAM_ORIGIN") || { fail "pamu2fcfg failed"; return; }
        echo "$line" > "$U2F_KEYS"
    else
        # -n: no username prefix, so it appends to the existing user's line
        line=$(pamu2fcfg -n -o "$PAM_ORIGIN" -i "$PAM_ORIGIN") || { fail "pamu2fcfg failed"; return; }
        sed -i "1 s|\$|$line|" "$U2F_KEYS"
    fi
    chmod 600 "$U2F_KEYS"
    ok "Registered $serial for sudo"
}

do_pam() {
    step "Touch-to-sudo with pam_u2f"
    warn "Keep a second terminal open with 'sudo -s' until you've tested this."
    confirm "Continue?" || return
    mkdir -p "$U2F_DIR"
    for_each_key pam_for_key
    [ -s "$U2F_KEYS" ] || { fail "No keys registered — not touching $PAM_SUDO"; return; }

    if sudo grep -q pam_u2f.so "$PAM_SUDO"; then
        ok "$PAM_SUDO already uses pam_u2f"
    else
        sudo cp "$PAM_SUDO" "$PAM_SUDO.bak-$(date +%Y%m%d%H%M%S)"
        # 'sufficient' = touch the key OR fall through to the normal password.
        sudo sed -i "0,/^auth/s|^auth|auth       sufficient   pam_u2f.so cue origin=$PAM_ORIGIN appid=$PAM_ORIGIN\nauth|" "$PAM_SUDO"
        ok "Added pam_u2f to $PAM_SUDO (backup saved beside it)"
    fi
    echo "  Test in a NEW terminal: sudo -k && sudo true"
}

do_check() {
    step "Health check"
    local p
    for p in "${PACKAGES[@]}"; do
        pacman -Q "$p" &>/dev/null && ok "$p installed" || fail "$p missing"
    done
    systemctl is-enabled --quiet pcscd.socket && ok "pcscd.socket enabled" \
        || fail "pcscd.socket not enabled"

    local n; n=$(key_count)
    if [ "$n" -eq 0 ]; then
        warn "No YubiKey plugged in — skipping per-key checks"
    else
        local s
        for s in $(ykman list --serials); do
            ok "Key $s: $(ykman --device "$s" info 2>/dev/null | grep -i 'Firmware' | sed 's/^ *//')"
            ykman --device "$s" fido info 2>/dev/null | grep -qi "PIN:.*not set" \
                && fail "Key $s has no FIDO2 PIN" || ok "Key $s has a FIDO2 PIN"
            [ -f "$SSH_DIR/id_ed25519_sk_$s" ] && ok "SSH key file for $s present" \
                || warn "No SSH key file for $s on this PC (--ssh or --restore)"
        done
    fi

    if [ -s "$U2F_KEYS" ]; then
        local count; count=$(head -1 "$U2F_KEYS" | tr ':' '\n' | grep -c ',')
        ok "pam_u2f: $count key(s) registered in $U2F_KEYS"
        sudo grep -q pam_u2f.so "$PAM_SUDO" && ok "sudo uses pam_u2f" \
            || warn "u2f_keys exists but $PAM_SUDO doesn't use pam_u2f"
    fi

    echo ""
    [ "$FAILURES" -eq 0 ] && echo "${GRN}All checks passed.${RST}" \
        || echo "${RED}$FAILURES check(s) failed.${RST}"
}

# ============================================================================
# MAIN
# ============================================================================
case $MODE in
    full)     do_packages && { do_pin; do_ssh; do_check; } ;;
    # add must stay free of do_pin/do_ssh: it only reads from the YubiKey.
    add)      do_packages && { do_restore; do_check; }
              [ "$FAILURES" -eq 0 ] && echo "  Next: option 5 (--connect) to reach another box from here." ;;
    new)      { command -v ykman >/dev/null || do_packages; } && { do_pin; do_ssh; do_check; } ;;
    packages) do_packages ;;
    pin)      do_pin ;;
    ssh)      do_ssh ;;
    restore)  do_restore ;;
    connect)  do_connect ;;
    sshd)     do_sshd ;;
    join)     do_join ;;
    list)     do_list ;;
    pam)      do_pam ;;
    check)    do_check ;;
esac

exit $(( FAILURES > 0 ))
