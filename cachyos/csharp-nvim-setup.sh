#!/bin/bash
# Neovim C# setup for CachyOS - reproduces the cachyos-stevep config (LazyVim + Roslyn LSP).
# Installs the packages, drops the config snapshot from ./nvim into ~/.config/nvim, restores
# every plugin to the commit in lazy-lock.json, and installs the Mason tools.
# Safe to re-run: every step checks before it changes anything.
# Background and rationale: ../neovim-csharp-roslyn-cachyos.md
#
#   chmod +x csharp-nvim-setup.sh
#   ./csharp-nvim-setup.sh

set -e  # Exit on error

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SNAPSHOT="$SCRIPT_DIR/nvim"
NVIM_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/nvim"
MASON_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/nvim/mason"

# go, nodejs/npm and unzip are here for Mason: gopls & co. build with `go install`,
# markdownlint-cli2/markdown-toc come from npm, and most other packages unpack with unzip.
PACKAGES="neovim git gcc unzip curl ripgrep fd fzf lazygit nodejs npm go dotnet-sdk-bin aspnet-runtime-bin"

# Everything in ~/.local/share/nvim/mason/packages on the source machine. roslyn resolves
# through the Crashdummyy registry that lua/plugins/csharp.lua adds.
MASON_TOOLS="roslyn csharpier netcoredbg fantomas fsautocomplete gopls goimports gofumpt delve golangci-lint lua-language-server stylua shfmt marksman markdownlint-cli2 markdown-toc gitui tree-sitter-cli"

# Binary names differ from package names for delve, roslyn and tree-sitter-cli.
VERIFY_BINS="roslyn-language-server csharpier netcoredbg fantomas fsautocomplete gopls goimports gofumpt dlv golangci-lint lua-language-server stylua shfmt marksman markdownlint-cli2 markdown-toc gitui tree-sitter"

if [ ! -f "$SNAPSHOT/lua/plugins/csharp.lua" ]; then
    echo "!!  Config snapshot not found at $SNAPSHOT - run this from a checkout of the Docs repo."
    exit 1
fi

# ============================================================================
# STEP 1: System packages
# ============================================================================
echo "==> System packages"
needed=""
for pkg in $PACKAGES; do
    pacman -Q "$pkg" >/dev/null 2>&1 || needed="$needed $pkg"
done
if [ -z "$needed" ]; then
    echo "    all installed"
else
    echo "    installing:$needed"
    # shellcheck disable=SC2086  # word-splitting the list is the point
    sudo pacman -S --needed --noconfirm $needed
fi
echo "    nvim   $(nvim --version | head -1)"
echo "    dotnet $(dotnet --version)"

# ============================================================================
# STEP 2: Config
# ============================================================================
# Compared against the snapshot's own file list rather than the whole directory, so stray
# files in an existing config (LICENSE, README from the starter) don't count as a difference.
echo "==> Config ($NVIM_DIR)"
same=1
while IFS= read -r -d '' f; do
    rel="${f#"$SNAPSHOT"/}"
    cmp -s "$f" "$NVIM_DIR/$rel" || { same=0; break; }
done < <(find "$SNAPSHOT" -type f -print0)

if [ "$same" -eq 1 ]; then
    echo "    already matches the snapshot"
else
    if [ -e "$NVIM_DIR" ]; then
        backup="$NVIM_DIR.bak.$(date +%Y%m%d-%H%M%S)"
        mv "$NVIM_DIR" "$backup"
        echo "    existing config moved to $backup"
    fi
    mkdir -p "$NVIM_DIR"
    cp -a "$SNAPSHOT/." "$NVIM_DIR/"
    echo "    installed"
fi

# ============================================================================
# STEP 3: Plugins at the locked commits
# ============================================================================
# restore, not sync: sync would move plugins to their latest commits and rewrite
# lazy-lock.json, which defeats "exactly like the source machine".
#
# Two passes, with the lockfile put back in between: on a machine with no plugins yet, the
# bootstrap install clones several at their latest commit and rewrites lazy-lock.json to
# match, so a single restore pins to the wrong commits and reports nothing.
echo "==> Restoring plugins from lazy-lock.json (headless)"
(cd /tmp && nvim --headless "+Lazy! restore" +qa >/dev/null 2>&1) || echo "    Lazy restore reported errors - check :Lazy in nvim"
cp "$SNAPSHOT/lazy-lock.json" "$NVIM_DIR/lazy-lock.json"
(cd /tmp && nvim --headless "+Lazy! restore" +qa >/dev/null 2>&1) || echo "    Lazy restore reported errors - check :Lazy in nvim"
if cmp -s "$SNAPSHOT/lazy-lock.json" "$NVIM_DIR/lazy-lock.json"; then
    echo "    plugins pinned to the snapshot's commits"
else
    echo "!!  lazy-lock.json changed during restore - plugins may not match the snapshot"
fi

# ============================================================================
# STEP 4: Mason tools
# ============================================================================
# Only what is missing: MasonInstall on an installed package upgrades it to latest.
# Mason is lazy-loaded, so :MasonInstall only exists after loading it explicitly.
echo "==> Mason tools"
missing_tools=""
for tool in $MASON_TOOLS; do
    [ -d "$MASON_DIR/packages/$tool" ] || missing_tools="$missing_tools $tool"
done
if [ -z "$missing_tools" ]; then
    echo "    all installed"
else
    echo "    installing:$missing_tools"
    echo "    (the Go tools compile from source - this takes a few minutes)"
    (cd /tmp && nvim --headless -c "Lazy! load mason.nvim" -c "MasonInstall$missing_tools" -c qa >/dev/null 2>&1) \
        || echo "    MasonInstall reported errors - check :Mason in nvim"
fi

# ============================================================================
# VERIFY
# ============================================================================
echo "==> Verify"
missing=0
for bin in $VERIFY_BINS; do
    if [ -x "$MASON_DIR/bin/$bin" ]; then
        echo "    ok       $bin"
    else
        echo "    MISSING  $bin"
        missing=1
    fi
done

if [ "$missing" -ne 0 ]; then
    echo "!!  Some tools are missing. Open nvim and run :Mason to see why."
    exit 1
fi
echo "Done. Start nvim once to let treesitter parsers finish installing, then open a .cs file"
echo "inside a solution: :checkhealth vim.lsp should show roslyn attached and no omnisharp."
