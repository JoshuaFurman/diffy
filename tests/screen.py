"""Check actual UI cell colors, not just extmark definitions.

Run: uv run --no-project --with pynvim python tests/screen.py
pynvim is a test-only dependency; the plugin itself remains pure Lua.
"""

from pathlib import Path

import pynvim


nvim = pynvim.attach("child", argv=["nvim", "--clean", "-n", "--embed", "--headless"])
cells = {}
attributes = {}
samples = []


def notification(name, args):
    if name == "diffy_test_done":
        nvim.stop_loop()
        return
    if name != "redraw":
        return
    for event, *updates in args:
        for update in updates:
            if event == "hl_attr_define":
                attributes[update[0]] = update[1]
            elif event == "grid_line":
                grid, row, col, chunks = update[:4]
                highlight = 0
                for chunk in chunks:
                    text = chunk[0]
                    if len(chunk) > 1:
                        highlight = chunk[1]
                    repeat = chunk[2] if len(chunk) > 2 else 1
                    for _ in range(repeat):
                        cells[grid, row, col] = (text, highlight)
                        col += 1


def setup():
    nvim.ui_attach(140, 40, rgb=True, ext_linegrid=True)
    samples.extend(nvim.exec_lua(r'''
      local root = ...
      vim.opt.rtp:prepend(root)
      local git = require('diffy.git')
      local prefix = 'prefix ' .. string.rep('x', 100)
      local data = git.parse_and_align_diff(table.concat({
        '@@ -1,8 +1,9 @@',
        ' local ok = true',
        '-a=1; b=2', '+a=3; b=4',
        '-a b', '+a   b',
        '-end   ', '+end',
        '-short', '+' .. prefix .. '2 tail',
        '+local added = 1',
        '-', '+',
        ' local done = false',
      }, '\n'))

      -- Enable lua filetype on source buffer so Treesitter attaches to both diff panes,
      -- and give @keyword.lua an explicit bg to verify diff line bg (priority 150) wins
      -- while syntax fg is preserved.
      vim.bo[0].filetype = 'lua'
      vim.api.nvim_set_hl(0, '@keyword.lua', { fg = '#abcdef', bg = '#222222' })
      vim.api.nvim_set_hl(0, '@keyword', { fg = '#abcdef', bg = '#222222' })
      vim.api.nvim_set_hl(0, '@boolean.lua', { fg = '#fedcba' })
      vim.api.nvim_set_hl(0, '@boolean', { fg = '#fedcba' })

      require('diffy.ui').open_diff_window(data)
      local panes = {}
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        local title = vim.api.nvim_win_get_config(win).title
        if title then
          panes[title[1][1]] = win
        end
      end
      local left, right = panes[' Original '], panes[' Modified ']
      local ns = vim.api.nvim_create_namespace('diffy_test_syntax')
      vim.api.nvim_set_hl(0, 'DiffyTestSyntax', { fg = '#abcdef' })
      for _, win in ipairs({ left, right }) do
        vim.api.nvim_buf_add_highlight(vim.api.nvim_win_get_buf(win), ns,
          'DiffyTestSyntax', 1, 0, -1)
      end
      vim.cmd('redraw!')
      local result = {}
      local function sample(win, row, col, group, text, bold, fg, eol)
        local pos = vim.fn.screenpos(win, row, col)
        if eol then
          pos.col = vim.api.nvim_win_get_position(win)[2] + vim.api.nvim_win_get_width(win)
        end
        local hl = vim.api.nvim_get_hl(0, { name = group })
        local entry = {
          row = pos.row - 1,
          col = pos.col - 1,
          text = text,
          bg = hl.bg,
          bold = bold,
        }
        if fg ~= nil then
          entry.fg = fg
        end
        result[#result + 1] = entry
      end

      local function sample_screen(screen_row, screen_col, group, text, check_fg, bold)
        local hl = vim.api.nvim_get_hl(0, { name = group })
        local entry = {
          row = screen_row,
          col = screen_col,
          text = text,
          bg = hl.bg,
          bold = bold or false,
        }
        if check_fg then
          entry.fg = hl.fg
        end
        result[#result + 1] = entry
      end

      -- Row 2: a=1; b=2 vs a=3; b=4 (inline diffs without forced bold, preserving syntax fg)
      for _, side in ipairs({ { left, 'DiffyDelete', '1' }, { right, 'DiffyAdd', '3' } }) do
        local win, group = side[1], side[2]
        sample(win, 2, 1, group, 'a', false, 0xabcdef)
        sample(win, 2, 3, group .. 'Text', side[3], false, 0xabcdef)
        sample(win, 2, 4, group, ';', false, 0xabcdef)
        sample(win, 2, 1, group, ' ', false, nil, true)
        -- Row 7: paired blank line
        sample(win, 7, 1, group, ' ', false)
      end

      -- Row 3 & 4: changed whitespace
      sample(right, 3, 3, 'DiffyAddText', ' ', false)
      sample(left, 4, 5, 'DiffyDeleteText', ' ', false)

      -- Row 5: wrapped long line on right vs short line + virtual padding on left
      sample(right, 5, #prefix + 3, 'DiffyAdd', 't', false)
      sample(right, 5, #prefix + 1, 'DiffyAdd', ' ', false, nil, true)
      local left_row5 = vim.fn.screenpos(left, 5, 1)
      -- Rounded border occupies the outer column; gutter starts at win_col + 1.
      local left_gutter_col = vim.api.nvim_win_get_position(left)[2] + 1
      local right_gutter_col = vim.api.nvim_win_get_position(right)[2] + 1
      -- Virtual padding row immediately below left row 5 must show hatch AND DiffyFillerNr gutter!
      sample_screen(left_row5.row, left_gutter_col, 'DiffyFillerNr', ' ', false)
      sample_screen(left_row5.row, left_row5.col - 1, 'DiffyFiller', '╱', true)

      -- Gutter sign colors on cursor row 2 (bold via cursorlineopt=number) and non-cursor row 3
      local left_row2 = vim.fn.screenpos(left, 2, 1)
      local right_row2 = vim.fn.screenpos(right, 2, 1)
      sample_screen(left_row2.row - 1, left_gutter_col, 'DiffyDeleteSign', '-', true, true)
      sample_screen(right_row2.row - 1, right_gutter_col, 'DiffyAddSign', '+', true, true)
      local left_row3 = vim.fn.screenpos(left, 3, 1)
      local right_row3 = vim.fn.screenpos(right, 3, 1)
      sample_screen(left_row3.row - 1, left_gutter_col, 'DiffyDeleteSign', '-', true, false)
      sample_screen(right_row3.row - 1, right_gutter_col, 'DiffyAddSign', '+', true, false)

      -- Row 6: pure addition on right (`local added = 1`), empty hatched filler on left
      local left_row6 = vim.fn.screenpos(left, 6, 1)
      sample_screen(left_row6.row - 1, left_gutter_col, 'DiffyFillerNr', ' ', false)
      sample_screen(left_row6.row - 1, left_row6.col - 1, 'DiffyFiller', '╱', true)
      -- Right row 6: Treesitter @keyword.lua fg (#abcdef) preserved while DiffyAdd bg beats @keyword bg
      sample(right, 6, 1, 'DiffyAdd', 'l', false, 0xabcdef)

      -- Row 8: Treesitter still highlights `false` cleanly after an injected empty filler row on left
      local left_row8 = vim.fn.screenpos(left, 8, 14)
      result[#result + 1] = {
        row = left_row8.row - 1,
        col = left_row8.col - 1,
        text = 'f',
        fg = 0xfedcba,
        bold = false,
      }

      return result
    ''', str(Path(__file__).resolve().parents[1])))
    # Redraw notifications precede this sentinel on the same RPC channel.
    nvim.exec_lua("vim.rpcnotify(..., 'diffy_test_done')", nvim.channel_id)


try:
    nvim.run_loop(None, notification, setup_cb=setup)
    assert samples, "No rendered samples collected"
    for sample in samples:
        text, highlight = cells[1, sample["row"], sample["col"]]
        actual = attributes[highlight]
        assert text == sample["text"], (sample, text)
        if "bg" in sample:
            assert actual.get("background") == sample["bg"], (sample, actual)
        assert actual.get("bold", False) == sample["bold"], (sample, actual)
        if "fg" in sample:
            assert actual.get("foreground") == sample["fg"], (sample, actual)
    print("✓ Rendered character, whitespace, filler, gutter, wrapped-line, and Treesitter colors passed")
finally:
    try:
        nvim.command("qa!")
    except EOFError:
        pass
    nvim.close()
