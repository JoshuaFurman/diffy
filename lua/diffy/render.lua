local M = {}

local namespace = vim.api.nvim_create_namespace('diffy_content')
local padding_namespace = vim.api.nvim_create_namespace('diffy_padding')
local filler_namespace = vim.api.nvim_create_namespace('diffy_filler')
local ts_namespace = vim.api.nvim_create_namespace('diffy_treesitter')

local LINE_HL_PRIORITY = 150
local INLINE_HL_PRIORITY = 200
local TS_MAX_PRIORITY = LINE_HL_PRIORITY - 10
local FILLER_CHAR = '╱'

local row_heights = {}
local text_heights = {}
local text_widths = {}
local empty_rows = {}
local ts_buffers = {}
local applied_defaults = {}
local ts_provider_registered = false

local function blend_color(bg, fg, alpha)
  local bg_r = math.floor(bg / 0x10000) % 0x100
  local bg_g = math.floor(bg / 0x100) % 0x100
  local bg_b = bg % 0x100

  local fg_r = math.floor(fg / 0x10000) % 0x100
  local fg_g = math.floor(fg / 0x100) % 0x100
  local fg_b = fg % 0x100

  local r = math.floor(bg_r * (1 - alpha) + fg_r * alpha + 0.5)
  local g = math.floor(bg_g * (1 - alpha) + fg_g * alpha + 0.5)
  local b = math.floor(bg_b * (1 - alpha) + fg_b * alpha + 0.5)

  return r * 0x10000 + g * 0x100 + b
end

local function get_hl_color(names, field, fallback)
  for _, name in ipairs(names) do
    local hl = vim.api.nvim_get_hl(0, { name = name, link = false })
    if hl and hl[field] then
      return hl[field]
    end
  end
  return fallback
end

local function apply_default_hl(name, def)
  local current = vim.api.nvim_get_hl(0, { name = name })
  if next(current) == nil or vim.deep_equal(current, applied_defaults[name]) then
    vim.api.nvim_set_hl(0, name, def)
    applied_defaults[name] = vim.deepcopy(def)
  end
end

-- Derive diff highlights from the active colorscheme so backgrounds harmonize with
-- NormalFloat/Normal while preserving syntax foreground colors and explicit user overrides.
function M.setup_highlights()
  local light = vim.o.background == 'light'
  local base_bg = get_hl_color({ 'NormalFloat', 'Normal' }, 'bg', light and 0xffffff or 0x161b22)
  local base_fg = get_hl_color({ 'NormalFloat', 'Normal' }, 'fg', light and 0x1f2328 or 0xe6edf3)
  local non_text_fg =
    get_hl_color({ 'NonText', 'LineNr', 'Comment' }, 'fg', blend_color(base_bg, base_fg, 0.35))

  local default_add = light and 0x1a7f37 or 0x3fb950
  local default_del = light and 0xcf222e or 0xf85149
  local default_ours = light and 0x0969da or 0x58a6ff
  local default_theirs = light and 0x9a6700 or 0xd29922
  local add_accent =
    get_hl_color({ 'Added', 'GitSignsAdd', 'DiagnosticOk' }, 'fg', default_add)
  local del_accent =
    get_hl_color({ 'Removed', 'GitSignsDelete', 'DiagnosticError' }, 'fg', default_del)
  local ours_accent =
    get_hl_color({ 'DiagnosticInfo', 'Function', 'Identifier' }, 'fg', default_ours)
  local theirs_accent =
    get_hl_color({ 'DiagnosticWarn', 'Constant', 'Special' }, 'fg', default_theirs)

  if add_accent == base_bg then
    add_accent = default_add
  end
  if del_accent == base_bg then
    del_accent = default_del
  end
  if ours_accent == base_bg then
    ours_accent = default_ours
  end
  if theirs_accent == base_bg or theirs_accent == ours_accent then
    theirs_accent = default_theirs
  end

  local line_alpha = light and 0.14 or 0.16
  local text_alpha = light and 0.32 or 0.34
  local resolved_line_alpha = light and 0.08 or 0.10
  local resolved_text_alpha = light and 0.16 or 0.18

  local add_line_bg = blend_color(base_bg, add_accent, line_alpha)
  local del_line_bg = blend_color(base_bg, del_accent, line_alpha)
  local add_text_bg = blend_color(base_bg, add_accent, text_alpha)
  local del_text_bg = blend_color(base_bg, del_accent, text_alpha)

  local ours_line_bg = blend_color(base_bg, ours_accent, line_alpha)
  local theirs_line_bg = blend_color(base_bg, theirs_accent, line_alpha)
  local ours_text_bg = blend_color(base_bg, ours_accent, text_alpha)
  local theirs_text_bg = blend_color(base_bg, theirs_accent, text_alpha)
  local resolved_line_bg = blend_color(base_bg, add_accent, resolved_line_alpha)
  local resolved_text_bg = blend_color(base_bg, add_accent, resolved_text_alpha)
  local placeholder_bg = blend_color(base_bg, theirs_accent, light and 0.12 or 0.14)

  local filler_bg = blend_color(base_bg, base_fg, light and 0.03 or 0.04)
  local filler_fg = blend_color(filler_bg, non_text_fg, light and 0.45 or 0.55)

  local add_nr_fg = blend_color(add_line_bg, base_fg, 0.52)
  local del_nr_fg = blend_color(del_line_bg, base_fg, 0.52)
  local ours_nr_fg = blend_color(ours_line_bg, base_fg, 0.52)
  local theirs_nr_fg = blend_color(theirs_line_bg, base_fg, 0.52)
  local resolved_nr_fg = blend_color(resolved_line_bg, base_fg, 0.48)
  local resolved_sign_fg = blend_color(resolved_line_bg, add_accent, 0.85)

  local defs = {
    DiffyAdd = { bg = add_line_bg, ctermbg = light and 194 or 22 },
    DiffyDelete = { bg = del_line_bg, ctermbg = light and 224 or 52 },
    DiffyAddText = { bg = add_text_bg, ctermbg = light and 157 or 28 },
    DiffyDeleteText = { bg = del_text_bg, ctermbg = light and 217 or 88 },
    DiffyFiller = {
      fg = filler_fg,
      bg = filler_bg,
      ctermfg = light and 250 or 238,
      ctermbg = light and 255 or 234,
    },
    DiffyAddSign = {
      fg = add_accent,
      bg = add_line_bg,
      ctermfg = light and 28 or 77,
      ctermbg = light and 194 or 22,
    },
    DiffyDeleteSign = {
      fg = del_accent,
      bg = del_line_bg,
      ctermfg = light and 160 or 203,
      ctermbg = light and 224 or 52,
    },
    DiffyAddNr = {
      fg = add_nr_fg,
      bg = add_line_bg,
      ctermfg = light and 242 or 246,
      ctermbg = light and 194 or 22,
    },
    DiffyDeleteNr = {
      fg = del_nr_fg,
      bg = del_line_bg,
      ctermfg = light and 242 or 246,
      ctermbg = light and 224 or 52,
    },
    DiffyFillerNr = {
      fg = filler_fg,
      bg = filler_bg,
      ctermfg = light and 250 or 238,
      ctermbg = light and 255 or 234,
    },
    DiffySeparator = {
      fg = non_text_fg,
      bg = filler_bg,
      ctermfg = light and 248 or 240,
      ctermbg = light and 255 or 234,
    },
    DiffyConflictOurs = { bg = ours_line_bg, ctermbg = light and 153 or 17 },
    DiffyConflictTheirs = { bg = theirs_line_bg, ctermbg = light and 223 or 58 },
    DiffyConflictOursText = { bg = ours_text_bg, ctermbg = light and 117 or 24 },
    DiffyConflictTheirsText = { bg = theirs_text_bg, ctermbg = light and 222 or 94 },
    DiffyConflictOursSign = {
      fg = ours_accent,
      bg = ours_line_bg,
      ctermfg = light and 26 or 75,
      ctermbg = light and 153 or 17,
    },
    DiffyConflictTheirsSign = {
      fg = theirs_accent,
      bg = theirs_line_bg,
      ctermfg = light and 130 or 179,
      ctermbg = light and 223 or 58,
    },
    DiffyConflictOursNr = {
      fg = ours_nr_fg,
      bg = ours_line_bg,
      ctermfg = light and 242 or 246,
      ctermbg = light and 153 or 17,
    },
    DiffyConflictTheirsNr = {
      fg = theirs_nr_fg,
      bg = theirs_line_bg,
      ctermfg = light and 242 or 246,
      ctermbg = light and 223 or 58,
    },
    DiffyConflictResolved = { bg = resolved_line_bg, ctermbg = light and 194 or 22 },
    DiffyConflictResolvedText = { bg = resolved_text_bg, ctermbg = light and 157 or 28 },
    DiffyConflictResolvedSign = {
      fg = resolved_sign_fg,
      bg = resolved_line_bg,
      ctermfg = light and 28 or 77,
      ctermbg = light and 194 or 22,
    },
    DiffyConflictResolvedNr = {
      fg = resolved_nr_fg,
      bg = resolved_line_bg,
      ctermfg = light and 242 or 246,
      ctermbg = light and 194 or 22,
    },
    DiffyConflictPlaceholder = {
      fg = theirs_accent,
      bg = placeholder_bg,
      italic = true,
      ctermfg = light and 130 or 179,
      ctermbg = light and 223 or 58,
    },
    DiffyConflictResultBadge = {
      fg = add_accent,
      italic = true,
      ctermfg = light and 28 or 77,
    },
    DiffyConflictEditedBadge = {
      fg = ours_accent,
      italic = true,
      ctermfg = light and 26 or 75,
    },
  }

  for name, def in pairs(defs) do
    apply_default_hl(name, def)
  end
end

local function on_ts_win(_, _win, buf, topline, botline)
  local state = ts_buffers[buf]
  if not state then
    return false
  end

  local min_clean, max_clean
  for disp = topline, botline do
    local clean = state.display_to_clean[disp]
    if clean then
      if not min_clean then
        min_clean = clean
      end
      max_clean = clean
    end
  end
  if not min_clean then
    return false
  end

  state.parser:for_each_tree(function(tree, ltree)
    local lang = ltree:lang()
    local query = vim.treesitter.query.get(lang, 'highlights')
    if not query then
      return
    end

    for id, node, metadata in
      query:iter_captures(tree:root(), state.source, min_clean, max_clean + 1)
    do
      local capture = query.captures[id]
      if capture and capture:sub(1, 1) ~= '_' and capture ~= 'spell' and capture ~= 'nospell' then
        local capture_meta = metadata and metadata[id]
        local range = capture_meta and capture_meta.range
        local sr, sc, er, ec
        if range then
          sr, sc, er, ec = range[1], range[2], range[3], range[4]
        else
          sr, sc, er, ec = node:range()
        end

        if er > sr and ec == 0 then
          er = er - 1
          ec = #(state.lines[er + 1] or '')
        end

        if er >= min_clean and sr <= max_clean then
          local hl_group = '@' .. capture .. '.' .. lang
          local prio_meta = capture_meta or metadata
          local raw_prio = tonumber(prio_meta and prio_meta.priority)
            or vim.hl.priorities.treesitter
          local priority = math.min(raw_prio, TS_MAX_PRIORITY)

          local first_row = math.max(sr, min_clean)
          local last_row = math.min(er, max_clean)
          for row = first_row, last_row do
            local disp_row = state.clean_to_display[row]
            if disp_row and disp_row >= topline and disp_row <= botline then
              local line_len = #(state.lines[row + 1] or '')
              local start_col = row == sr and math.min(sc, line_len) or 0
              local end_col = row == er and math.min(ec, line_len) or line_len
              if end_col > start_col then
                vim.api.nvim_buf_set_extmark(buf, ts_namespace, disp_row, start_col, {
                  end_col = end_col,
                  hl_group = hl_group,
                  priority = priority,
                  ephemeral = true,
                })
              end
            end
          end
        end
      end
    end
  end)

  return false
end

local function ensure_ts_provider()
  if ts_provider_registered then
    return
  end
  vim.api.nvim_set_decoration_provider(ts_namespace, { on_win = on_ts_win })
  ts_provider_registered = true
end

-- Parse only the real source lines (excluding injected empty filler/separator lines)
-- with Treesitter and project highlights onto the aligned buffer viewport on demand.
-- Falls back to standard Vim syntax if no Treesitter parser/query is available.
function M.attach_syntax(buf, content, line_info, ft, source_buf)
  ts_buffers[buf] = nil

  local lang
  if source_buf and vim.api.nvim_buf_is_valid(source_buf) then
    local active = vim.treesitter.highlighter.active[source_buf]
    if active and active.tree then
      lang = active.tree:lang()
    end
  end
  if (not lang or lang == '') and ft and ft ~= '' then
    lang = vim.treesitter.language.get_lang(ft) or ft
  end

  if lang and lang ~= '' then
    local ok_query, query = pcall(vim.treesitter.query.get, lang, 'highlights')
    if ok_query and query then
      local clean_lines = {}
      local display_to_clean = {}
      local clean_to_display = {}

      for idx, text in ipairs(content or {}) do
        local info = line_info and line_info[idx]
        if not info or (info.type ~= 'empty' and info.type ~= 'separator') then
          local clean_row = #clean_lines
          local disp_row = idx - 1
          clean_lines[clean_row + 1] = text
          display_to_clean[disp_row] = clean_row
          clean_to_display[clean_row] = disp_row
        end
      end

      local clean_source = table.concat(clean_lines, '\n')
      local ok, parser = pcall(vim.treesitter.get_string_parser, clean_source, lang)
      if ok and parser then
        local parsed_ok = pcall(parser.parse, parser, true)
        if parsed_ok then
          ts_buffers[buf] = {
            source = clean_source,
            lines = clean_lines,
            parser = parser,
            display_to_clean = display_to_clean,
            clean_to_display = clean_to_display,
          }
          ensure_ts_provider()
          return true
        end
      end
    end
  end

  if ft and ft ~= '' then
    vim.bo[buf].syntax = ft
  end
  return false
end

local function highlight_side(buf, info, word_diffs, side, group)
  vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  local side_empty = {}
  empty_rows[buf] = side_empty

  for row, line in ipairs(info or {}) do
    local line_group
    if line.type == 'add' or line.type == 'remove' then
      line_group = group
    elseif line.type == 'empty' then
      line_group = 'DiffyFiller'
      side_empty[row] = true
    elseif line.type == 'separator' then
      line_group = 'DiffySeparator'
    end
    if line_group then
      -- line_hl_group is composited over inline backgrounds regardless of priority.
      -- A range through the newline still fills wrapped rows/EOL, while letting
      -- higher-priority inline ranges supply their own backgrounds.
      vim.api.nvim_buf_set_extmark(buf, namespace, row - 1, 0, {
        end_row = row,
        end_col = 0,
        hl_group = line_group,
        hl_eol = true,
        priority = LINE_HL_PRIORITY,
      })
    end
    local ranges = word_diffs[row] and word_diffs[row][side] or {}
    for _, range in ipairs(ranges) do
      vim.api.nvim_buf_set_extmark(buf, namespace, row - 1, range.start, {
        end_col = range.stop,
        hl_group = group .. 'Text',
        priority = INLINE_HL_PRIORITY,
      })
    end
  end
end

-- Apply full-width line tint and stronger, side-specific inline highlights.
function M.highlight(left, right, data)
  M.setup_highlights()
  highlight_side(left, data.left_line_info, data.word_diffs or {}, 'left', 'DiffyDelete')
  highlight_side(right, data.right_line_info, data.word_diffs or {}, 'right', 'DiffyAdd')
end

local function highlight_conflict_side(buf, info, word_diffs, side, unresolved_group, states)
  vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  local side_empty = {}
  empty_rows[buf] = side_empty

  for row, line in ipairs(info or {}) do
    local line_group
    local inline_group
    if line.type == 'conflict' then
      local state = states and line.conflict_id and states[line.conflict_id]
      if state and state ~= 'unresolved' then
        line_group = 'DiffyConflictResolved'
        inline_group = 'DiffyConflictResolvedText'
      else
        line_group = unresolved_group
        inline_group = unresolved_group .. 'Text'
      end
    elseif line.type == 'empty' then
      line_group = 'DiffyFiller'
      side_empty[row] = true
    elseif line.type == 'separator' then
      line_group = 'DiffySeparator'
    end

    if line_group then
      vim.api.nvim_buf_set_extmark(buf, namespace, row - 1, 0, {
        end_row = row,
        end_col = 0,
        hl_group = line_group,
        hl_eol = true,
        priority = LINE_HL_PRIORITY,
      })
    end

    if inline_group then
      local ranges = word_diffs[row] and word_diffs[row][side] or {}
      for _, range in ipairs(ranges) do
        vim.api.nvim_buf_set_extmark(buf, namespace, row - 1, range.start, {
          end_col = range.stop,
          hl_group = inline_group,
          priority = INLINE_HL_PRIORITY,
        })
      end
    end
  end
end

-- Apply conflict-specific highlights (Ours/Theirs when unresolved, muted green when resolved).
function M.highlight_conflict(left, right, data, conflict_states)
  M.setup_highlights()
  highlight_conflict_side(
    left,
    data.left_line_info,
    data.word_diffs or {},
    'left',
    'DiffyConflictOurs',
    conflict_states
  )
  highlight_conflict_side(
    right,
    data.right_line_info,
    data.word_diffs or {},
    'right',
    'DiffyConflictTheirs',
    conflict_states
  )
end

-- Pad the shorter side with virtual rows and render diagonal hatches on empty filler rows.
-- Neovim measures wrapping, including tabs and wide characters, for us.
function M.align(left, right)
  row_heights, text_heights, text_widths = {}, {}, {}
  for _, win in ipairs({ left, right }) do
    local buf = vim.api.nvim_win_get_buf(win)
    vim.api.nvim_buf_clear_namespace(buf, padding_namespace, 0, -1)
    vim.api.nvim_buf_clear_namespace(buf, filler_namespace, 0, -1)
    text_widths[win] =
      math.max(1, vim.api.nvim_win_get_width(win) - vim.fn.getwininfo(win)[1].textoff)
    text_heights[win] = {}
    for row = 1, vim.api.nvim_buf_line_count(buf) do
      local height = vim.api.nvim_win_text_height(win, {
        start_row = row - 1,
        end_row = row - 1,
        start_vcol = 0,
      }).all
      text_heights[win][row] = height
      row_heights[row] = math.max(row_heights[row] or 0, height)
    end
  end
  for _, win in ipairs({ left, right }) do
    local buf = vim.api.nvim_win_get_buf(win)
    local hatch = string.rep(FILLER_CHAR, text_widths[win])
    local blank = { { hatch, 'DiffyFiller' } }
    local side_empty = empty_rows[buf] or {}

    for row, height in ipairs(text_heights[win]) do
      if side_empty[row] then
        vim.api.nvim_buf_set_extmark(buf, filler_namespace, row - 1, 0, {
          virt_text = { { hatch, 'DiffyFiller' } },
          virt_text_pos = 'overlay',
          hl_mode = 'combine',
          priority = LINE_HL_PRIORITY,
        })
      end
      local padding = {}
      for _ = height + 1, row_heights[row] do
        padding[#padding + 1] = blank
      end
      if #padding > 0 then
        vim.api.nvim_buf_set_extmark(buf, padding_namespace, row - 1, 0, {
          virt_lines = padding,
        })
      end
    end
  end
end

-- Translate the top screen row between wrapped text and the other side's filler.
function M.sync_scroll(source, target)
  if not text_heights[source] or not text_heights[target] then
    return
  end
  local view = vim.api.nvim_win_call(source, vim.fn.winsaveview)
  local row = view.topline
  local offset = math.floor(view.skipcol / text_widths[source])
  if view.topfill > 0 and row > 1 then
    row = row - 1
    offset = row_heights[row] - view.topfill
  end
  local target_view = { topline = row, topfill = 0, skipcol = 0, leftcol = view.leftcol }
  if offset >= text_heights[target][row] and row < #row_heights then
    target_view.topline = row + 1
    target_view.topfill = row_heights[row] - offset
  else
    target_view.skipcol = offset * text_widths[target]
  end
  local cursor = vim.api.nvim_win_get_cursor(source)
  vim.api.nvim_win_call(target, function()
    vim.api.nvim_win_set_cursor(target, cursor)
    vim.fn.winrestview(target_view)
  end)
end

function M.clear()
  row_heights, text_heights, text_widths = {}, {}, {}
  empty_rows = {}
  ts_buffers = {}
end

return M
