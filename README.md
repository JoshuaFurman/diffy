# diffy.nvim

A Neovim plugin for displaying git diffs in a side-by-side floating window, similar to Gitsigns diffthis but with a more visual interface.

## Features

- GitHub-style side-by-side diff display in floating windows with `linematch` line alignment
- Soft-wrapped lines with aligned rows, hatched fillers, and a separate line-number gutter
- Theme-derived diff backgrounds with token-level inline highlights that preserve Treesitter syntax colors
- Synchronized scrolling between original and modified content
- Syntax highlighting for the current file type
- Easy to close with `q`, `<Esc>`, or `<C-c>`
- Toggle staging for the current hunk with `a`
- Current hunk state in the footer (staged, unstaged, or partial), without covering code
- Support for different diff targets (HEAD, staged, specific commits)
- 3-pane merge conflict resolver (Current vs. Incoming on top, live toggleable & editable Result on bottom) with automatic conflict detection and Base (common ancestor) peek

## Installation

Using [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  'JoshuaFurman/diffy',
  dependencies = { 'nvim-lua/plenary.nvim' },
  config = function()
    require('diffy').setup()
  end
}
```

Using [packer.nvim](https://github.com/wbthomason/packer.nvim):

```lua
use {
  'JoshuaFurman/diffy',
  requires = { 'nvim-lua/plenary.nvim' },
  config = function()
    require('diffy').setup()
  end
}
```

## Usage

### Commands

- `:Diffy` - Show diff for current file against HEAD (automatically opens Merge Conflict Mode if the buffer contains conflict markers)
- `:Diffy staged` - Show diff for staged changes
- `:Diffy <commit>` - Show diff for current file at specific commit
- `:Diffy conflicts` - Explicitly open Merge Conflict Mode for the current buffer

### Key Mappings

When the diff window is open:
- `q` - Close the diff window
- `<Esc>` - Close the diff window
- `<C-c>` - Close the diff window
- `<Enter>` - Jump to the selected location in the source buffer and close the diff window
- `n` - Jump to the next hunk
- `p` - Jump to the previous hunk
- `a` - Toggle staging for the current hunk

When Merge Conflict Mode is open (top Current / Incoming compare panes):
- `1` - Accept Current (left / ours)
- `2` - Accept Incoming (right / theirs)
- `b` - Accept Both (ours then theirs)
- `B` - Accept Both reversed (theirs then ours)
- `x` - Accept Neither (remove conflict lines)
- `u` - Reset current conflict to unresolved
- `e` - Jump into the bottom Result pane to edit the current conflict (auto-seeds Ours + Theirs if unresolved)
- `<Tab>` - Switch focus between the top compare panes and the editable Result pane
- `r` - Toggle visibility of the bottom Result pane
- `v` - Peek at the Base (common ancestor) for the current conflict (`diff3` or git stage `:1:`)
- `n` / `p` - Jump to next / previous conflict
- `w` - Apply the resolved Result back to the source buffer (without writing to disk or staging)
- `q` / `<Esc>` / `<C-c>` - Close (prompts before discarding unsaved resolutions)

Inside the bottom Result pane, all normal Vim editing keys work untouched; press `<Tab>` in Normal mode to return to the top compare panes.

## Configuration

```lua
require('diffy').setup({
  width = 0.95,     -- Window width as fraction of screen
  height = 0.95,    -- Window height as fraction of screen
  border = 'rounded', -- Border style
  winblend = 0,    -- Opaque panes for readable diff colors
  wrap = true,     -- Soft-wrap long lines; false restores horizontal scrolling
})
```

### Highlight customization

Diffy automatically derives its default highlight colors from your active colorscheme
(`NormalFloat`/`Normal`, `Added`/`Removed`, `NonText`) without modifying Neovim's global `Diff*`
groups, and refreshes them automatically when your colorscheme or `background` changes.
Line and inline backgrounds preserve syntax foreground colors. Explicit overrides are always
preserved:

```lua
vim.api.nvim_set_hl(0, 'DiffyAdd', { bg = '#142b21' })
vim.api.nvim_set_hl(0, 'DiffyDelete', { bg = '#2b1b20' })
vim.api.nvim_set_hl(0, 'DiffyAddText', { bg = '#1f633b' })
vim.api.nvim_set_hl(0, 'DiffyDeleteText', { bg = '#7d2834' })
vim.api.nvim_set_hl(0, 'DiffyFiller', { fg = '#33353a', bg = '#161b22' })
vim.api.nvim_set_hl(0, 'DiffyAddSign', { fg = '#3fb950', bg = '#142b21' })
vim.api.nvim_set_hl(0, 'DiffyDeleteSign', { fg = '#f85149', bg = '#2b1b20' })
vim.api.nvim_set_hl(0, 'DiffyAddNr', { fg = '#8b949e', bg = '#142b21' })
vim.api.nvim_set_hl(0, 'DiffyDeleteNr', { fg = '#8b949e', bg = '#2b1b20' })
vim.api.nvim_set_hl(0, 'DiffyFillerNr', { fg = '#33353a', bg = '#161b22' })
```

## Testing

```sh
nvim --clean --headless -c "luafile test.lua"
```

To verify the actual rendered UI colors (including changed spaces and wrapped lines):

```sh
uv run --no-project --with pynvim python tests/screen.py
```

This additional screen test uses `pynvim` only for testing, not as a plugin dependency.

## Requirements

- Neovim 0.10+ (wrapped-row measurement and smooth scrolling)
- Git
- [plenary.nvim](https://github.com/nvim-lua/plenary.nvim)

## Similar Projects

- [gitsigns.nvim](https://github.com/lewis6991/gitsigns.nvim) - Git signs and hunk management
