# statemate.nvim

Edit and manage [statemate](https://github.com/subbeh/statemate) source files from Neovim.

- **Opens the right file.** Opening a deployed file such as `~/.ssh/config` offers its source instead, since the next
  `mate apply` overwrites the deployed one.
- **Detects the filetype.** `settings.json#profile:work` gets the highlighting and LSP of `settings.json`.
- **Edits `#enc` files in place.** They are decrypted when opened and encrypted when saved, with the keys mate is
  configured with. The plugin leaves no swap, undo or temporary file with the plaintext. Text you yank or delete can still
  be saved in Neovim's [shada](https://neovim.io/doc/user/starting.html#shada) file, as from any buffer. Saving stops when
  the file changed on disk in the meantime; `:w!` overwrites it.
- **Runs mate on the current file**, with the `:Mate` command below.

## Install

Needs Neovim 0.11 or later, and statemate 0.10.0 or later on your `PATH`. mate has to
[find your repository](https://subbeh.github.io/statemate/configuration/#local-config) from any directory. There is
nothing to set up.

With Neovim 0.12's built-in `vim.pack`:

```lua
vim.pack.add({ "https://github.com/subbeh/statemate.nvim" })
```

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{ "subbeh/statemate.nvim", lazy = false }
```

Without `mate`, only filetype detection works: other files open as usual, and `#enc` files open locked.

## Commands

Each command works on the current buffer, whether it holds the source or the deployed file. Save it first.

| Command | Effect |
|---------|--------|
| `:Mate encrypt` | Encrypt the source and add `#enc` |
| `:Mate decrypt` | Decrypt the source and remove `#enc` |
| `:Mate attr +import -tmpl` | Add or remove [attributes](https://subbeh.github.io/statemate/attributes/). `+perm:600` replaces another `#perm:`, and `-perm` removes it |
| `:Mate add` | Add an unmanaged file to the repository. Takes the options of `mate add`, such as `--encrypt` or `--source nvim` |
| `:Mate forget` | Stop tracking the file. While its source exists, the next `mate apply` tracks it again |
| `:Mate apply` | Deploy this file only |

When a command renames the source, an open buffer follows it to the new name, without its undo history. `add` and `apply`
run in a terminal split, where mate can ask its questions.

There are no default keymaps. For example:

```lua
vim.keymap.set("n", "<leader>me", "<cmd>Mate encrypt<cr>")
vim.keymap.set("n", "<leader>mi", "<cmd>Mate attr +import<cr>")
vim.keymap.set("n", "<leader>ma", "<cmd>Mate apply<cr>")
```

## Development

`make test` needs `mate` and `age`, and works in a temporary directory. `make lint` needs `stylua` and `luacheck`.

## License

[MIT](LICENSE)
