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
for arg in "$@"; do
    case $arg in
        --full)        MODE="full" ;;
        --packages)    MODE="packages" ;;
        --pin)         MODE="pin" ;;
        --ssh)         MODE="ssh" ;;
        --restore)     MODE="restore" ;;
        --pam-sudo)    MODE="pam" ;;
        --check-only)  MODE="check" ;;
        --ssh-app=*)   SSH_APP_ARG="${arg#*=}" ;;
    esac
done

# No arguments at a terminal: menu. Anything else unrecognised (--help, or no
# arguments from a pipe/script) still prints the usage text below.
if [ $# -eq 0 ] && [ -t 0 ] && [ -t 1 ]; then
    echo ""
    echo "YubiKey setup — $(hostname)"
    echo ""
    echo "  1) Add this machine to a YubiKey that is already set up"
    echo "     (packages, copy its SSH key here, check — creates nothing on the key)"
    echo "  2) Set up a new YubiKey (PIN, SSH key, check)"
    echo "  3) Touch for sudo"
    echo "  4) Check only (changes nothing)"
    echo "  q) Quit"
    echo ""
    while [ -z "$MODE" ]; do
        read -r -p "  Choose [1-4, q]: " choice || exit 0
        case $choice in
            1)   MODE="add" ;;
            2)   MODE="new" ;;
            3)   MODE="pam" ;;
            4)   MODE="check" ;;
            q|Q) exit 0 ;;
            *)   echo "  Please enter 1, 2, 3, 4 or q." ;;
        esac
    done
fi

if [ -z "$MODE" ]; then
    sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'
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
SSH_APP="${SSH_APP_ARG:-ssh:$USER}"
SSH_COMMENT="$USER@$(hostname)-yubikey"
U2F_DIR="$HOME/.config/Yubico"
U2F_KEYS="$U2F_DIR/u2f_keys"
PAM_ORIGIN="pam://$(hostname)"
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
do_packages() {
    step "Installing packages: ${PACKAGES[*]}"
    sudo pacman -S --needed --noconfirm "${PACKAGES[@]}" && ok "Packages installed" \
        || fail "pacman failed"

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
    echo "  Next: copy each .pub to the home boxes, e.g."
    echo "    ssh-copy-id -i $SSH_DIR/id_ed25519_sk_<serial>.pub user@host"
    echo "  Add an IdentityFile line per key in ~/.ssh/config so any key works."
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
        echo "    To use it, add to ~/.ssh/config:  IdentityFile $dest"
    else
        fail "Could not write $dest"
    fi
}

do_restore() {
    step "Restoring resident SSH keys from a YubiKey onto this PC"
    mkdir -p "$SSH_DIR" && chmod 700 "$SSH_DIR"
    local serial
    serial=$(wait_for_single_key) || return
    local tmp; tmp=$(mktemp -d)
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
    full)     do_packages; do_pin; do_ssh; do_check ;;
    # add must stay free of do_pin/do_ssh: it only reads from the YubiKey.
    add)      do_packages; do_restore; do_check ;;
    new)      command -v ykman >/dev/null || do_packages
              do_pin; do_ssh; do_check ;;
    packages) do_packages ;;
    pin)      do_pin ;;
    ssh)      do_ssh ;;
    restore)  do_restore ;;
    pam)      do_pam ;;
    check)    do_check ;;
esac

exit $(( FAILURES > 0 ))
