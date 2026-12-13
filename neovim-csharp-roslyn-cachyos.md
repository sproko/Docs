# Neovim C# Setup — Roslyn LSP on CachyOS

The working C# setup on `cachyos-stevep` as of December 2026: LazyVim with the `dotnet` extra,
OmniSharp switched off, and the Roslyn language server (the one VS Code's C# extension uses)
in its place.

This supersedes the OmniSharp instructions in
[neovim-csharp-setup-guide.md](neovim-csharp-setup-guide.md). That guide is still the reference
for building Neovim from source on Debian; its sections 3, 4 and 11 (OmniSharp via Mason) no
longer describe what is in use.

The config itself lives in the dotfiles repo (`~/.config/nvim`, branch `noctalia-cachyos`).
This document explains it; the dotfiles are the source of truth.

## Versions

| Piece | Version |
|---|---|
| Neovim | 0.12.6 (`neovim` from the CachyOS repos — no source build needed) |
| .NET SDK | 10.0.404 (`dotnet-sdk-bin`) |
| LazyVim | starter, `install_version` 8 |
| Plugin commits | pinned in `~/.config/nvim/lazy-lock.json` |

## LazyVim extras

Enabled through `:LazyExtras`, recorded in `~/.config/nvim/lazyvim.json`:

- `lang.dotnet` — treesitter `c_sharp`, CSharpier formatting through conform, `netcoredbg`
  debug adapter, and (unwanted here) the OmniSharp LSP
- `dap.core` — nvim-dap and its UI, which the dotnet extra's `netcoredbg` adapter plugs into
- `lang.go`, `lang.markdown`, `util.gitui` — unrelated to C#

## The C# plugin spec

`~/.config/nvim/lua/plugins/csharp.lua` — the whole of the C#-specific config:

```lua
return {
  -- Disable omnisharp (and its extended handler) from the dotnet extra
  { "Hoffs/omnisharp-extended-lsp.nvim", enabled = false },
  {
    "neovim/nvim-lspconfig",
    opts = {
      servers = {
        omnisharp = { enabled = false },
      },
    },
  },

  -- The roslyn server isn't in the default Mason registry; Crashdummyy's tracks the VS Code build.
  {
    "mason-org/mason.nvim",
    opts = function(_, opts)
      opts.registries = { "github:mason-org/mason-registry", "github:Crashdummyy/mason-registry" }
      opts.ensure_installed = opts.ensure_installed or {}
      table.insert(opts.ensure_installed, "roslyn")
    end,
  },

  -- Roslyn LSP
  {
    "seblyng/roslyn.nvim",
    ft = "cs",
    dependencies = { "mason-org/mason.nvim" },
    opts = {},
    config = function(_, opts)
      -- Server settings go through vim.lsp.config; the plugin's own opts only cover target selection.
      vim.lsp.config("roslyn", {
        settings = {
          ["csharp|inlay_hints"] = {
            csharp_enable_inlay_hints_for_implicit_object_creation = true,
            csharp_enable_inlay_hints_for_implicit_variable_types = true,
            csharp_enable_inlay_hints_for_types = true,
            dotnet_enable_inlay_hints_for_parameters = true,
            dotnet_suppress_inlay_hints_for_parameters_that_match_argument_name = true,
            dotnet_suppress_inlay_hints_for_parameters_that_match_method_intent = true,
          },
          ["csharp|completion"] = {
            dotnet_provide_regex_completions = true,
            dotnet_show_completion_items_from_unimported_namespaces = true,
          },
        },
      })
      require("roslyn").setup(opts)
    end,
  },
}
```

### Why each block is there

1. **OmniSharp off, twice.** The `dotnet` extra configures the `omnisharp` server and overrides
   `gd` with `omnisharp-extended`. Both have to go: the server via `enabled = false` under
   lspconfig's `servers`, and the plugin itself, otherwise two C# servers attach to one buffer.
   The extra is kept rather than dropped because everything else in it is still wanted.
2. **Second Mason registry.** The `roslyn` package is not in `mason-org/mason-registry`. It
   comes from `Crashdummyy/mason-registry`. Setting `opts.registries` replaces the list, so the
   default registry has to be named alongside it.
3. **`roslyn.nvim`, loaded on `ft = "cs"`.** Server settings are passed with
   `vim.lsp.config("roslyn", …)`; `require("roslyn").setup(opts)` only takes the plugin's own
   options (solution/target selection and the like), which are left at their defaults.

## Indentation

`~/.config/nvim/lua/config/options.lua` sets 4-space indentation for C# buffers, since LazyVim
defaults to 2:

```lua
vim.api.nvim_create_autocmd("FileType", {
  pattern = "cs",
  callback = function()
    vim.opt_local.tabstop = 4
    vim.opt_local.shiftwidth = 4
    vim.opt_local.softtabstop = 4
  end,
})
```

## Mason packages

Installed under `~/.local/share/nvim/mason/packages/`; the C#-relevant ones:

| Package | Source | Purpose |
|---|---|---|
| `roslyn` | Crashdummyy registry, via `csharp.lua` | Language server |
| `csharpier` | `dotnet` extra | Formatter (conform, `cs` filetype) |
| `netcoredbg` | `dotnet` extra | Debug adapter |

`fantomas` and `fsautocomplete` (F#) also come along with the extra.

## Setting it up on a new machine

Run the script; it needs nothing but a checkout of this repo:

```bash
./cachyos/csharp-nvim-setup.sh
```

It installs the pacman packages, copies the config snapshot in [cachyos/nvim/](cachyos/nvim/)
to `~/.config/nvim` (an existing, different config is moved to `~/.config/nvim.bak.<timestamp>`),
restores every plugin to the commit in `lazy-lock.json`, and installs the Mason tools that are
missing. Re-running it changes nothing once the machine matches.

Plugins are pinned exactly; Mason tools are not — Mason installs the current release of each,
so `roslyn` or `csharpier` can be newer than on the source machine.

The snapshot is a copy, so it drifts when the live config changes. Refresh it with:

```bash
cd ~/.config/nvim && cp --parents init.lua lazy-lock.json lazyvim.json stylua.toml \
  .neoconf.json .gitignore lua/config/*.lua lua/plugins/*.lua ~/personal/Docs/cachyos/nvim/
```

On a box that already has the dotfiles checked out, `~/.config/nvim` comes from there and the
script only has the packages, plugins and Mason tools left to do.

Then open a `.cs` file inside a solution and check:

- `:checkhealth roslyn` and `:checkhealth vim.lsp` — `roslyn` attached, `omnisharp` absent
- `:Mason` — `roslyn`, `csharpier`, `netcoredbg` installed
- `:Roslyn target` — pick the solution when a repo has more than one `.sln`

Without the dotfiles: install the LazyVim starter, enable the extras listed above in
`:LazyExtras`, and add `csharp.lua` and the indentation autocmd from this document.

## Debugging

The `dotnet` extra registers `netcoredbg` with a single "Launch file" configuration that
prompts for the path to the built DLL (`bin/Debug/net10.0/<App>.dll`). Build first with
`dotnet build`; there is no pre-launch build step.

## Related

- [vs-to-lazyvim-keys.md](vs-to-lazyvim-keys.md) — VS/Rider → LazyVim key reference
- [neovim-csharp-setup-guide.md](neovim-csharp-setup-guide.md) — the original Debian/OmniSharp guide
- roslyn.nvim: https://github.com/seblyng/roslyn.nvim
- Crashdummyy Mason registry: https://github.com/Crashdummyy/mason-registry

---

**Recorded:** 2026-12-13
**Machine:** cachyos-stevep (CachyOS)
