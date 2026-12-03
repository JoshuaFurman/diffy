local conflict = require('diffy.conflict')
local render = require('diffy.render')
local M = {}

local conflict_ui_group = vim.api.nvim_create_augroup('DiffyConflictUI', { clear = true })
local footer_namespace = vim.api.nvim_create_namespace('diffy_conflict_footer')
local result_namespace = vim.api.nvim_create_namespace('diffy_conflict_result')
local gutter_width = 4

local RESULT_HL_PRIORITY = 150

-- Window and buffer handles
local left_win = nil
local right_win = nil
local result_win = nil
local footer_win = nil
local base_win = nil

local left_buf = nil
local right_buf = nil
local result_buf = nil
local footer_buf = nil
local base_buf = nil

-- Session state
local source_win = nil
local source_buf = nil
local source_file = nil
local active_data = nil
local conflict_states = nil
local region_bounds = nil
local result_is_empty_file = false
local active_conflict_idx = 1
local show_result = true
local has_changes = false
local updating_result = false
local last_compare_win = nil
local footer_total_width = nil
local pending_edit_refresh = false
local closing = false

local function setup_highlights()
  render.setup_highlights()
end

local function is_valid_win(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function is_valid_buf(buf)
  return buf ~= nil and vim.api.nvim_buf_is_valid(buf)
end

local function is_compare_win(win)
  return win ~= nil and (win == left_win or win == right_win)
end

local function format_pane_title(prefix, label, max_width)
  local title
  if label and label ~= '' then
    title = string.format(' %s (%s) ', prefix, label)
  else
    title = string.format(' %s ', prefix)
  end

  local limit = math.max(10, (max_width or 40) - 2)
  if vim.fn.strdisplaywidth(title) > limit then
    local chars = vim.fn.strchars(title)
    while
      chars > 1
      and vim.fn.strdisplaywidth(vim.fn.strcharpart(title, 0, chars) .. '…) ') > limit
    do
      chars = chars - 1
    end
    title = vim.fn.strcharpart(title, 0, chars) .. '…) '
  end

  return title
end

local function get_layout()
  local config = require('diffy').config
  local raw_width =
    math.max(12, math.min(vim.o.columns, math.floor(vim.o.columns * config.width)))
  local max_height = math.max(7, vim.o.lines - 1)
  local total_height =
    math.min(max_height, math.max(7, math.floor(vim.o.lines * config.height)))

  local content_width = math.max(4, math.floor(raw_width / 2) - 2)
  local outer_width = 2 * (content_width + 2)
  local col = math.max(0, math.floor((vim.o.columns - outer_width) / 2))
  local row = math.max(0, math.floor((vim.o.lines - total_height) / 2))
  local usable_height = total_height - 1 -- reserve 1 row for footer

  local top_height
  local result_height = 0
  local result_row = nil
  local footer_row

  if show_result then
    local inner_total = math.max(4, usable_height - 4)
    top_height = math.max(2, math.floor(inner_total * 0.55))
    result_height = math.max(2, inner_total - top_height)
    result_row = row + top_height + 2
    footer_row = result_row + result_height + 2
  else
    top_height = math.max(2, usable_height - 2)
    footer_row = row + top_height + 2
  end

  return {
    col = col,
    row = row,
    outer_width = outer_width,
    content_width = content_width,
    result_width = outer_width - 2,
    top_height = top_height,
    result_height = result_height,
    result_row = result_row,
    footer_row = footer_row,
  }
end

local function count_unresolved()
  local count = 0
  for _, state in ipairs(conflict_states or {}) do
    if state == 'unresolved' then
      count = count + 1
    end
  end
  return count
end

local function get_state_label(state)
  if state == 'ours' then
    return 'ours'
  elseif state == 'theirs' then
    return 'theirs'
  elseif state == 'both' then
    return 'both'
  elseif state == 'both_reverse' then
    return 'theirs+ours'
  elseif state == 'none' then
    return 'none'
  elseif state == 'edited' then
    return 'edited'
  end
  return 'unresolved'
end

local function find_conflict_at_display_line(line)
  if not active_data or not active_data.conflicts then
    return nil
  end

  for idx, item in ipairs(active_data.conflicts) do
    if line >= item.display_start and line <= item.display_end then
      return idx
    end
  end

  return nil
end

local function find_nearest_conflict_at_display_line(line)
  if not active_data or not active_data.conflicts or #active_data.conflicts == 0 then
    return 0
  end

  local exact = find_conflict_at_display_line(line)
  if exact then
    return exact
  end

  for idx = #active_data.conflicts, 1, -1 do
    if line >= active_data.conflicts[idx].display_start then
      return idx
    end
  end

  return 0
end

local function find_conflict_at_result_row(row_0)
  if not region_bounds then
    return nil
  end

  for idx, bounds in ipairs(region_bounds) do
    if bounds.start_row == bounds.end_row then
      if row_0 == bounds.start_row then
        return idx
      end
    elseif row_0 >= bounds.start_row and row_0 < bounds.end_row then
      return idx
    end
  end

  return nil
end

local function get_current_conflict_idx(strict)
  if not active_data or not active_data.conflicts or #active_data.conflicts == 0 then
    return 0
  end

  local current = vim.api.nvim_get_current_win()
  if is_compare_win(current) then
    local line = vim.api.nvim_win_get_cursor(current)[1]
    if strict then
      return find_conflict_at_display_line(line) or 0
    end
    return find_nearest_conflict_at_display_line(line)
  elseif current == result_win then
    local row_0 = vim.api.nvim_win_get_cursor(result_win)[1] - 1
    local found = find_conflict_at_result_row(row_0)
    if found then
      return found
    end
    return active_conflict_idx or 1
  end

  return active_conflict_idx or 1
end

local function generate_footer_content(total_width)
  local current = vim.api.nvim_get_current_win()
  local in_result = current == result_win

  local total = active_data and active_data.conflicts and #active_data.conflicts or 0
  local idx = math.max(1, math.min(active_conflict_idx or 1, math.max(1, total)))
  local state = conflict_states and conflict_states[idx] or 'unresolved'
  local unresolved = count_unresolved()

  local status
  if total == 0 then
    status = 'No conflicts'
  elseif unresolved == 0 then
    status = string.format('Conflict %d/%d [%s] (all resolved)', idx, total, get_state_label(state))
  else
    status = string.format(
      'Conflict %d/%d [%s] (%d left)',
      idx,
      total,
      get_state_label(state),
      unresolved
    )
  end

  local commands
  if in_result then
    commands = {
      { key = '<Tab>', desc = 'compare' },
      { key = 'Result', desc = 'editing' },
    }
  else
    commands = {
      { key = '1', desc = 'ours' },
      { key = '2', desc = 'theirs' },
      { key = 'b/B', desc = 'both' },
      { key = 'x', desc = 'none' },
      { key = 'u', desc = 'reset' },
      { key = 'e', desc = 'edit' },
      { key = 'r', desc = 'result' },
      { key = 'v', desc = 'base' },
      { key = 'n/p', desc = 'nav' },
      { key = 'w', desc = 'apply' },
      { key = 'q', desc = 'close' },
    }
  end

  local function join_commands(list)
    local parts = {}
    for _, cmd in ipairs(list) do
      parts[#parts + 1] = cmd.key .. ' ' .. cmd.desc
    end
    return table.concat(parts, '  ')
  end

  local separator = '  │  '
  local commands_text = join_commands(commands)

  if
    not in_result
    and vim.fn.strdisplaywidth(commands_text .. separator .. status) > total_width
  then
    commands = {
      { key = '1/2/b', desc = 'pick' },
      { key = 'e', desc = 'edit' },
      { key = 'r', desc = 'result' },
      { key = 'v', desc = 'base' },
      { key = 'n/p', desc = 'nav' },
      { key = 'w', desc = 'apply' },
      { key = 'q', desc = 'close' },
    }
    commands_text = join_commands(commands)
  end

  if vim.fn.strdisplaywidth(commands_text .. separator .. status) > total_width then
    commands, commands_text, separator = {}, '', ''
  end

  local footer_text = commands_text .. separator .. status
  local padding = math.max(0, math.floor((total_width - vim.fn.strdisplaywidth(footer_text)) / 2))
  local centered_text = string.rep(' ', padding) .. footer_text

  return {
    text = centered_text,
    commands = commands,
    padding = padding,
    commands_text_len = #commands_text,
    separator_len = #separator,
    status = status,
  }
end

local function update_footer_status()
  if not is_valid_buf(footer_buf) or not footer_total_width then
    return
  end

  local content = generate_footer_content(footer_total_width)
  vim.bo[footer_buf].modifiable = true
  vim.api.nvim_buf_set_lines(footer_buf, 0, -1, false, { content.text })
  vim.bo[footer_buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(footer_buf, footer_namespace, 0, -1)

  local col_offset = content.padding
  for _, cmd in ipairs(content.commands) do
    vim.api.nvim_buf_add_highlight(
      footer_buf,
      footer_namespace,
      'Special',
      0,
      col_offset,
      col_offset + #cmd.key
    )
    col_offset = col_offset + #cmd.key + 1

    vim.api.nvim_buf_add_highlight(
      footer_buf,
      footer_namespace,
      'Comment',
      0,
      col_offset,
      col_offset + #cmd.desc
    )
    col_offset = col_offset + #cmd.desc + 2
  end

  if content.separator_len > 0 then
    local sep_start = content.padding + content.commands_text_len + 2
    vim.api.nvim_buf_add_highlight(
      footer_buf,
      footer_namespace,
      'Comment',
      0,
      sep_start,
      sep_start + 3
    )
  end

  local status_start = content.padding + content.commands_text_len + content.separator_len
  vim.api.nvim_buf_add_highlight(
    footer_buf,
    footer_namespace,
    'Title',
    0,
    status_start,
    status_start + #content.status
  )
end

local function update_result_title()
  if not is_valid_win(result_win) then
    return
  end

  local focused = vim.api.nvim_get_current_win() == result_win
  local title = focused and ' Result [EDITING — <Tab> to compare] '
    or ' Result (e / <Tab> to edit) '
  vim.api.nvim_win_set_config(result_win, {
    title = title,
    title_pos = 'center',
  })
end

local function render_result_decorations()
  if not is_valid_buf(result_buf) or not active_data or not region_bounds then
    return
  end

  vim.api.nvim_buf_clear_namespace(result_buf, result_namespace, 0, -1)
  local line_count = vim.api.nvim_buf_line_count(result_buf)

  for id = 1, #active_data.conflicts do
    local bounds = region_bounds[id]
    local state = conflict_states[id]
    if bounds then
      if state == 'unresolved' then
        if bounds.end_row > bounds.start_row and bounds.start_row < line_count then
          local stop_row = math.min(bounds.end_row, line_count)
          vim.api.nvim_buf_set_extmark(result_buf, result_namespace, bounds.start_row, 0, {
            end_row = stop_row,
            end_col = 0,
            hl_group = 'DiffyConflictPlaceholder',
            hl_eol = true,
            priority = RESULT_HL_PRIORITY,
          })
        end
      else
        local label = get_state_label(state)
        local badge_hl = state == 'edited' and 'DiffyConflictEditedBadge'
          or 'DiffyConflictResultBadge'

        if bounds.end_row > bounds.start_row and bounds.start_row < line_count then
          local stop_row = math.min(bounds.end_row, line_count)
          vim.api.nvim_buf_set_extmark(result_buf, result_namespace, bounds.start_row, 0, {
            end_row = stop_row,
            end_col = 0,
            hl_group = 'DiffyConflictResolved',
            hl_eol = true,
            priority = RESULT_HL_PRIORITY,
          })
          vim.api.nvim_buf_set_extmark(result_buf, result_namespace, bounds.start_row, 0, {
            virt_text = { { string.format('  [✓ %s]', label), badge_hl } },
            virt_text_pos = 'eol',
            hl_mode = 'combine',
            priority = RESULT_HL_PRIORITY + 10,
          })
        else
          local anchor_row = math.min(bounds.start_row, math.max(0, line_count - 1))
          local above = bounds.start_row < line_count
          local banner = string.format('── Conflict %d [✓ %s (empty)] ──', id, label)
          vim.api.nvim_buf_set_extmark(result_buf, result_namespace, anchor_row, 0, {
            virt_lines = { { { banner, badge_hl } } },
            virt_lines_above = above,
          })
        end
      end
    end
  end
end

local function refresh_visuals()
  if not active_data or not is_valid_buf(left_buf) or not is_valid_buf(right_buf) then
    return
  end

  render.highlight_conflict(left_buf, right_buf, active_data, conflict_states)
  if is_valid_win(left_win) and is_valid_win(right_win) then
    render.align(left_win, right_win)
  end
  render_result_decorations()
  update_result_title()
  update_footer_status()
  vim.cmd('redrawstatus')
end

local function scroll_result_to_conflict(idx)
  if not is_valid_win(result_win) or not is_valid_buf(result_buf) then
    return
  end
  local bounds = region_bounds and region_bounds[idx]
  if not bounds then
    return
  end

  local line_count = vim.api.nvim_buf_line_count(result_buf)
  local target_line = math.max(1, math.min(bounds.start_row + 1, line_count))
  local win_height = vim.api.nvim_win_get_height(result_win)
  local topline = math.max(1, target_line - math.floor(win_height / 3))

  vim.api.nvim_win_call(result_win, function()
    pcall(vim.api.nvim_win_set_cursor, result_win, { target_line, 0 })
    pcall(vim.fn.winrestview, { topline = topline, lnum = target_line, col = 0 })
  end)
end

local function focus_conflict(idx, keep_focus)
  if not active_data or not active_data.conflicts or not active_data.conflicts[idx] then
    return
  end

  active_conflict_idx = idx
  local target_line = active_data.conflicts[idx].display_start

  for _, win in ipairs({ left_win, right_win }) do
    if is_valid_win(win) then
      pcall(vim.api.nvim_win_set_cursor, win, { target_line, 0 })
      vim.api.nvim_win_call(win, function()
        local win_height = vim.api.nvim_win_get_height(win)
        local topline = math.max(1, target_line - math.floor(win_height / 3))
        pcall(vim.fn.winrestview, { topline = topline, lnum = target_line, col = 0 })
      end)
    end
  end

  if is_valid_win(left_win) and is_valid_win(right_win) then
    render.sync_scroll(left_win, right_win)
  end

  if not keep_focus then
    local target_win = is_valid_win(last_compare_win) and last_compare_win or left_win
    if is_valid_win(target_win) then
      vim.api.nvim_set_current_win(target_win)
    end
  end

  scroll_result_to_conflict(idx)
  update_footer_status()
end

-- Replace conflict `idx`'s lines in result_buf with `new_lines` and shift subsequent bounds.
local function replace_conflict_in_result(idx, new_lines, new_state)
  if not is_valid_buf(result_buf) or not region_bounds or not region_bounds[idx] then
    return false
  end

  local bounds = region_bounds[idx]
  local start_row = bounds.start_row
  local end_row = bounds.end_row
  local old_count = end_row - start_row
  local new_count = #new_lines
  local total_before = result_is_empty_file and 0 or vim.api.nvim_buf_line_count(result_buf)
  local total_after = total_before - old_count + new_count

  updating_result = true
  local ok, err = pcall(function()
    if result_is_empty_file then
      if new_count > 0 then
        vim.api.nvim_buf_set_lines(result_buf, 0, 1, false, new_lines)
        result_is_empty_file = false
      end
    else
      vim.api.nvim_buf_set_lines(result_buf, start_row, end_row, false, new_lines)
      if total_after <= 0 then
        result_is_empty_file = true
      end
    end
  end)
  updating_result = false

  if not ok then
    vim.notify('Failed to update result buffer: ' .. tostring(err), vim.log.levels.ERROR)
    return false
  end

  local delta = new_count - old_count
  bounds.end_row = start_row + new_count

  for j = idx + 1, #region_bounds do
    local next_region = region_bounds[j]
    next_region.start_row = math.max(0, next_region.start_row + delta)
    next_region.end_row = math.max(next_region.start_row, next_region.end_row + delta)
  end

  conflict_states[idx] = new_state
  has_changes = true
  return true
end

local function on_result_lines(_, _, _, firstline, lastline, new_lastline)
  if updating_result or not active_data or not region_bounds then
    return
  end

  local delta = new_lastline - lastline
  has_changes = true

  if result_is_empty_file then
    result_is_empty_file = false
    local idx = active_conflict_idx or 1
    if region_bounds[idx] then
      region_bounds[idx].start_row = 0
      region_bounds[idx].end_row = new_lastline
      for j = idx + 1, #region_bounds do
        region_bounds[j].start_row = new_lastline
        region_bounds[j].end_row = new_lastline
      end
      conflict_states[idx] = 'edited'
    end
  else
    for id = 1, #region_bounds do
      local r = region_bounds[id]
      if r.start_row == r.end_row then
        if lastline < r.start_row then
          r.start_row = math.max(0, r.start_row + delta)
          r.end_row = r.start_row
        elseif firstline > r.start_row then
          -- Edit is strictly after this empty region.
        elseif firstline == lastline and firstline == r.start_row and delta > 0 then
          if id == active_conflict_idx then
            r.end_row = r.start_row + delta
            conflict_states[id] = 'edited'
          else
            r.start_row = r.start_row + delta
            r.end_row = r.start_row
          end
        else
          r.start_row = math.max(0, firstline)
          r.end_row = r.start_row
        end
      else
        if lastline <= r.start_row then
          r.start_row = math.max(0, r.start_row + delta)
          r.end_row = math.max(r.start_row, r.end_row + delta)
        elseif firstline >= r.end_row then
          -- Edit is strictly after this region.
        else
          if firstline < r.start_row then
            r.start_row = math.max(0, firstline)
          end
          r.end_row = math.max(r.start_row, r.end_row + delta)
          conflict_states[id] = 'edited'
        end
      end
    end
  end

  if not pending_edit_refresh then
    pending_edit_refresh = true
    vim.schedule(function()
      pending_edit_refresh = false
      if is_valid_buf(result_buf) and active_data then
        refresh_visuals()
      end
    end)
  end
end

local function close_base_popup()
  if is_valid_win(base_win) then
    vim.api.nvim_win_close(base_win, true)
  end
  if is_valid_buf(base_buf) then
    vim.api.nvim_buf_delete(base_buf, { force = true })
  end
  base_win = nil
  base_buf = nil
end

local function create_result_window(layout, config)
  if is_valid_win(result_win) then
    return
  end

  result_win = vim.api.nvim_open_win(result_buf, false, {
    relative = 'editor',
    width = layout.result_width,
    height = layout.result_height,
    col = layout.col,
    row = layout.result_row,
    style = 'minimal',
    border = config.border,
    title = ' Result (e / <Tab> to edit) ',
    title_pos = 'center',
  })

  local wo = vim.wo[result_win]
  wo.wrap = config.wrap
  wo.number = true
  wo.relativenumber = false
  wo.cursorline = true
  wo.signcolumn = 'no'
  wo.foldenable = false
  wo.winblend = config.winblend
end

local function resize_windows()
  if not is_valid_win(left_win) or not is_valid_win(right_win) or not is_valid_win(footer_win) then
    return
  end

  local layout = get_layout()
  local left_title = format_pane_title('Current', active_data.ours_label, layout.content_width)
  local right_title = format_pane_title('Incoming', active_data.theirs_label, layout.content_width)

  vim.api.nvim_win_set_config(left_win, {
    relative = 'editor',
    row = layout.row,
    col = layout.col,
    width = layout.content_width,
    height = layout.top_height,
    title = left_title,
    title_pos = 'center',
  })

  vim.api.nvim_win_set_config(right_win, {
    relative = 'editor',
    row = layout.row,
    col = layout.col + layout.content_width + 2,
    width = layout.content_width,
    height = layout.top_height,
    title = right_title,
    title_pos = 'center',
  })

  if show_result and is_valid_win(result_win) then
    vim.api.nvim_win_set_config(result_win, {
      relative = 'editor',
      row = layout.result_row,
      col = layout.col,
      width = layout.result_width,
      height = layout.result_height,
    })
  end

  vim.api.nvim_win_set_config(footer_win, {
    relative = 'editor',
    row = layout.footer_row,
    col = layout.col,
    width = layout.outer_width,
    height = 1,
  })

  footer_total_width = layout.outer_width
  render.align(left_win, right_win)
  update_result_title()
  update_footer_status()
end

-- Resolve the current conflict with one of:
-- 'ours', 'theirs', 'both', 'both_reverse', 'none', or 'unresolved'.
function M.resolve_current_conflict(resolution)
  if not active_data or not active_data.conflicts or #active_data.conflicts == 0 then
    return false
  end

  local idx = get_current_conflict_idx(true)
  if idx == 0 then
    idx = active_conflict_idx or 0
  end
  local item = active_data.conflicts[idx]
  if not item then
    vim.notify('No conflict selected', vim.log.levels.WARN)
    return false
  end

  active_conflict_idx = idx
  local lines = conflict.get_resolution_lines(item, resolution)
  if not replace_conflict_in_result(idx, lines, resolution) then
    return false
  end

  refresh_visuals()
  scroll_result_to_conflict(idx)
  return true
end

-- Jump to the next conflict (wrapping around).
function M.jump_to_next_conflict()
  if not active_data or not active_data.conflicts or #active_data.conflicts == 0 then
    return
  end

  local current_idx = get_current_conflict_idx(false)
  local next_idx = (current_idx % #active_data.conflicts) + 1
  focus_conflict(next_idx, false)
end

-- Jump to the previous conflict (wrapping around).
function M.jump_to_prev_conflict()
  if not active_data or not active_data.conflicts or #active_data.conflicts == 0 then
    return
  end

  local current_idx = get_current_conflict_idx(false)
  local prev_idx
  if current_idx <= 1 then
    prev_idx = #active_data.conflicts
  else
    prev_idx = current_idx - 1
  end
  focus_conflict(prev_idx, false)
end

-- Toggle the bottom Result pane visibility.
function M.toggle_result_pane()
  if not active_data then
    return
  end

  local config = require('diffy').config
  show_result = not show_result

  if show_result then
    local layout = get_layout()
    create_result_window(layout, config)
    resize_windows()
    render_result_decorations()
    scroll_result_to_conflict(active_conflict_idx or 1)
  else
    if vim.api.nvim_get_current_win() == result_win then
      local target = is_valid_win(last_compare_win) and last_compare_win or left_win
      if is_valid_win(target) then
        vim.api.nvim_set_current_win(target)
      end
    end
    if is_valid_win(result_win) then
      vim.api.nvim_win_close(result_win, true)
    end
    result_win = nil
    resize_windows()
  end
end

-- Focus the bottom Result pane to edit the current conflict.
-- When seed_unresolved is true and the conflict is still unresolved, replaces the placeholder
-- with Ours + Theirs so the user can edit real code immediately.
function M.focus_result_pane(seed_unresolved)
  if not active_data then
    return
  end

  local idx = get_current_conflict_idx(true)
  if idx > 0 then
    active_conflict_idx = idx
  else
    idx = active_conflict_idx or 1
  end

  local current = vim.api.nvim_get_current_win()
  if is_compare_win(current) then
    last_compare_win = current
  end

  if not show_result or not is_valid_win(result_win) then
    show_result = true
    local layout = get_layout()
    create_result_window(layout, require('diffy').config)
    resize_windows()
  end

  if seed_unresolved and conflict_states[idx] == 'unresolved' then
    local item = active_data.conflicts[idx]
    if item then
      local seed_lines = conflict.get_resolution_lines(item, 'seed_edit')
      replace_conflict_in_result(idx, seed_lines, 'edited')
      refresh_visuals()
    end
  end

  if is_valid_win(result_win) then
    vim.api.nvim_set_current_win(result_win)
    scroll_result_to_conflict(idx)
    update_result_title()
    update_footer_status()
  end
end

-- Return focus from the Result pane back to the top compare panes.
function M.focus_compare_pane()
  if not active_data then
    return
  end

  if vim.api.nvim_get_current_win() == result_win and is_valid_win(result_win) then
    local row_0 = vim.api.nvim_win_get_cursor(result_win)[1] - 1
    local found = find_conflict_at_result_row(row_0)
    if found then
      active_conflict_idx = found
    end
  end

  local target = is_valid_win(last_compare_win) and last_compare_win or left_win
  if is_valid_win(target) then
    vim.api.nvim_set_current_win(target)
    if active_conflict_idx and active_data.conflicts[active_conflict_idx] then
      focus_conflict(active_conflict_idx, true)
    end
    update_result_title()
    update_footer_status()
  end
end

-- Peek at the Base (common ancestor) lines for the current conflict in a small floating popup.
function M.toggle_base_popup()
  if is_valid_win(base_win) then
    close_base_popup()
    return
  end

  if not active_data or not active_data.conflicts then
    return
  end

  local idx = get_current_conflict_idx(true)
  if idx == 0 then
    idx = active_conflict_idx or 1
  end

  local base_lines, label = conflict.get_conflict_base(active_data, idx, source_file)
  if base_lines == nil then
    vim.notify(
      'Base (common ancestor) not available for this conflict',
      vim.log.levels.INFO
    )
    return
  end

  local display_lines = base_lines
  local is_empty_base = #base_lines == 0
  if is_empty_base then
    display_lines = { '(empty — lines did not exist in base)' }
  end

  local config = require('diffy').config
  local layout = get_layout()
  local width = math.max(30, math.floor(layout.outer_width * 0.7))
  local height = math.max(3, math.min(math.max(4, layout.top_height), #display_lines + 1))
  local row = layout.row + math.max(1, math.floor((layout.top_height - height) / 2))
  local col = layout.col + math.floor((layout.outer_width - width) / 2)

  base_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[base_buf].buftype = 'nofile'
  vim.bo[base_buf].bufhidden = 'wipe'
  vim.api.nvim_buf_set_lines(base_buf, 0, -1, false, display_lines)

  if is_empty_base then
    vim.api.nvim_buf_add_highlight(base_buf, -1, 'Comment', 0, 0, -1)
  else
    local ft = is_valid_buf(source_buf) and vim.bo[source_buf].filetype or ''
    if ft ~= '' then
      render.attach_syntax(base_buf, display_lines, nil, ft, source_buf)
    end
  end
  vim.bo[base_buf].modifiable = false

  local title = format_pane_title(label or 'Base', 'q/Esc/v to close', width)
  base_win = vim.api.nvim_open_win(base_buf, true, {
    relative = 'editor',
    width = width,
    height = height,
    row = row,
    col = col,
    style = 'minimal',
    border = config.border,
    title = title,
    title_pos = 'center',
    zindex = 60,
  })

  vim.wo[base_win].wrap = config.wrap
  vim.wo[base_win].number = not is_empty_base
  vim.wo[base_win].winblend = config.winblend

  for _, key in ipairs({ 'q', '<Esc>', '<C-c>', 'v' }) do
    vim.keymap.set('n', key, close_base_popup, { buffer = base_buf, silent = true })
  end
end

-- Apply the Result buffer back to the source buffer (without writing to disk or staging).
function M.apply_to_buffer(force_with_markers)
  if not active_data or not is_valid_buf(result_buf) then
    return false
  end
  if not is_valid_buf(source_buf) then
    vim.notify('Source buffer is no longer valid', vim.log.levels.ERROR)
    return false
  end
  if not vim.bo[source_buf].modifiable then
    vim.notify('Source buffer is not modifiable', vim.log.levels.ERROR)
    return false
  end

  local unresolved = count_unresolved()
  if unresolved > 0 and not force_with_markers then
    local choice = vim.fn.confirm(
      string.format(
        '%d conflict(s) still unresolved.\nApply with original markers for unresolved conflicts?',
        unresolved
      ),
      '&Keep resolving\n&Apply with markers\n&Cancel',
      1
    )
    if choice ~= 2 then
      return false
    end
  end

  local result_lines = vim.api.nvim_buf_get_lines(result_buf, 0, -1, false)
  local final_lines = conflict.assemble_final_lines(
    active_data,
    result_lines,
    region_bounds,
    conflict_states,
    result_is_empty_file
  )

  local target_win = source_win
  local target_buf = source_buf
  vim.api.nvim_buf_set_lines(target_buf, 0, -1, false, final_lines)

  M.close_conflict_window(true)

  if is_valid_win(target_win) then
    vim.api.nvim_set_current_win(target_win)
  end

  if unresolved > 0 then
    vim.notify(
      'Applied resolved conflicts to buffer (unresolved conflicts kept as markers)',
      vim.log.levels.INFO
    )
  else
    vim.notify('Applied conflict resolutions to buffer (save with :w)', vim.log.levels.INFO)
  end

  return true
end

-- Close the conflict resolver window (prompts before discarding unsaved resolutions unless forced).
function M.close_conflict_window(force)
  if closing then
    return true
  end

  if not force and has_changes and active_data then
    local choice = vim.fn.confirm(
      'Discard conflict resolutions and close?',
      '&Keep editing\n&Discard',
      1
    )
    if choice ~= 2 then
      return false
    end
  end

  closing = true
  vim.api.nvim_clear_autocmds({ group = conflict_ui_group })
  close_base_popup()
  render.clear()

  local wins = { left_win, right_win, result_win, footer_win }
  local bufs = { left_buf, right_buf, result_buf, footer_buf }

  for _, win in ipairs(wins) do
    if is_valid_win(win) then
      vim.api.nvim_win_close(win, true)
    end
  end

  for _, buf in ipairs(bufs) do
    if is_valid_buf(buf) then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
  end

  left_win = nil
  right_win = nil
  result_win = nil
  footer_win = nil
  left_buf = nil
  right_buf = nil
  result_buf = nil
  footer_buf = nil
  source_win = nil
  source_buf = nil
  source_file = nil
  active_data = nil
  conflict_states = nil
  region_bounds = nil
  result_is_empty_file = false
  active_conflict_idx = 1
  has_changes = false
  updating_result = false
  last_compare_win = nil
  footer_total_width = nil
  pending_edit_refresh = false
  closing = false

  return true
end

-- Statuscolumn for the top Ours/Theirs compare panes.
function M.statuscolumn()
  local win = vim.g.statusline_winid
  local is_left = win == left_win
  local info = active_data
    and (is_left and active_data.left_line_info or active_data.right_line_info)
  local line = info and info[vim.v.lnum]
  local virtnum = vim.v.virtnum

  if virtnum < 0 or (line and line.type == 'empty') then
    return string.format('%%#DiffyFillerNr#  %' .. gutter_width .. 's │ ', '')
  end

  if line and line.type == 'separator' then
    return string.format('%%#DiffySeparator#  %' .. gutter_width .. 's │ ', '')
  end

  local number = (virtnum == 0 and line and line.num) and tostring(line.num) or ''
  if line and line.type == 'conflict' then
    local state = conflict_states and line.conflict_id and conflict_states[line.conflict_id]
    if state and state ~= 'unresolved' then
      if virtnum == 0 then
        return string.format(
          '%%#DiffyConflictResolvedSign#✓%%#DiffyConflictResolvedNr# %' .. gutter_width .. 's │ ',
          number
        )
      end
      return string.format('%%#DiffyConflictResolvedNr#  %' .. gutter_width .. 's │ ', '')
    end

    if is_left then
      if virtnum == 0 then
        return string.format(
          '%%#DiffyConflictOursSign#1%%#DiffyConflictOursNr# %' .. gutter_width .. 's │ ',
          number
        )
      end
      return string.format('%%#DiffyConflictOursNr#  %' .. gutter_width .. 's │ ', '')
    else
      if virtnum == 0 then
        return string.format(
          '%%#DiffyConflictTheirsSign#2%%#DiffyConflictTheirsNr# %' .. gutter_width .. 's │ ',
          number
        )
      end
      return string.format('%%#DiffyConflictTheirsNr#  %' .. gutter_width .. 's │ ', '')
    end
  end

  return string.format('  %' .. gutter_width .. 's │ ', number)
end

local function setup_autocmds()
  local syncing = false
  local function sync_compare()
    if syncing or not is_valid_win(left_win) or not is_valid_win(right_win) then
      return
    end
    local current = vim.api.nvim_get_current_win()
    if not is_compare_win(current) then
      return
    end

    syncing = true
    last_compare_win = current
    render.sync_scroll(current, current == left_win and right_win or left_win)

    local cursor_line = vim.api.nvim_win_get_cursor(current)[1]
    local hovered = find_conflict_at_display_line(cursor_line)
    if hovered and hovered ~= active_conflict_idx then
      active_conflict_idx = hovered
      scroll_result_to_conflict(hovered)
    end
    update_footer_status()
    syncing = false
  end

  for _, buf in ipairs({ left_buf, right_buf }) do
    vim.api.nvim_create_autocmd('CursorMoved', {
      group = conflict_ui_group,
      buffer = buf,
      callback = sync_compare,
    })
  end

  vim.api.nvim_create_autocmd('CursorMoved', {
    group = conflict_ui_group,
    buffer = result_buf,
    callback = function()
      if not is_valid_win(result_win) or vim.api.nvim_get_current_win() ~= result_win then
        return
      end
      local row_0 = vim.api.nvim_win_get_cursor(result_win)[1] - 1
      local found = find_conflict_at_result_row(row_0)
      if found and found ~= active_conflict_idx then
        active_conflict_idx = found
        update_footer_status()
      end
    end,
  })

  vim.api.nvim_create_autocmd('WinScrolled', {
    group = conflict_ui_group,
    pattern = { tostring(left_win), tostring(right_win) },
    callback = sync_compare,
  })

  vim.api.nvim_create_autocmd('WinEnter', {
    group = conflict_ui_group,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      if is_compare_win(win) then
        last_compare_win = win
      end
      update_result_title()
      update_footer_status()
    end,
  })

  vim.api.nvim_create_autocmd('WinResized', {
    group = conflict_ui_group,
    callback = function()
      if is_valid_win(left_win) and is_valid_win(right_win) then
        render.align(left_win, right_win)
        sync_compare()
      end
    end,
  })

  vim.api.nvim_create_autocmd('WinClosed', {
    group = conflict_ui_group,
    callback = function(ev)
      if closing then
        return
      end
      local closed_win = tonumber(ev.match)
      if closed_win and (closed_win == left_win or closed_win == right_win) then
        vim.schedule(function()
          if active_data then
            M.close_conflict_window(true)
          end
        end)
      end
    end,
  })

  vim.api.nvim_create_autocmd('VimResized', {
    group = conflict_ui_group,
    callback = resize_windows,
  })

  vim.api.nvim_create_autocmd('ColorScheme', {
    group = conflict_ui_group,
    callback = function()
      setup_highlights()
      refresh_visuals()
    end,
  })

  vim.api.nvim_create_autocmd('OptionSet', {
    group = conflict_ui_group,
    pattern = 'background',
    callback = function()
      setup_highlights()
      refresh_visuals()
    end,
  })
end

local function setup_keymaps()
  for _, buf in ipairs({ left_buf, right_buf }) do
    local opts = { buffer = buf, silent = true }
    vim.keymap.set('n', '1', function()
      M.resolve_current_conflict('ours')
    end, opts)
    vim.keymap.set('n', '2', function()
      M.resolve_current_conflict('theirs')
    end, opts)
    vim.keymap.set('n', 'b', function()
      M.resolve_current_conflict('both')
    end, opts)
    vim.keymap.set('n', 'B', function()
      M.resolve_current_conflict('both_reverse')
    end, opts)
    vim.keymap.set('n', 'x', function()
      M.resolve_current_conflict('none')
    end, opts)
    vim.keymap.set('n', 'u', function()
      M.resolve_current_conflict('unresolved')
    end, opts)
    vim.keymap.set('n', 'e', function()
      M.focus_result_pane(true)
    end, opts)
    vim.keymap.set('n', '<Tab>', function()
      M.focus_result_pane(false)
    end, opts)
    vim.keymap.set('n', 'r', M.toggle_result_pane, opts)
    vim.keymap.set('n', 'v', M.toggle_base_popup, opts)
    vim.keymap.set('n', 'n', M.jump_to_next_conflict, opts)
    vim.keymap.set('n', 'p', M.jump_to_prev_conflict, opts)
    vim.keymap.set('n', 'w', function()
      M.apply_to_buffer(false)
    end, opts)
    vim.keymap.set('n', 'q', function()
      M.close_conflict_window(false)
    end, opts)
    vim.keymap.set('n', '<Esc>', function()
      M.close_conflict_window(false)
    end, opts)
    vim.keymap.set('n', '<C-c>', function()
      M.close_conflict_window(false)
    end, opts)
  end

  -- In the Result pane, keep all normal Vim editing keys untouched and only bind <Tab>.
  vim.keymap.set('n', '<Tab>', M.focus_compare_pane, { buffer = result_buf, silent = true })
end

-- Open the 3-pane merge conflict resolver for a buffer (defaults to current buffer).
function M.open_conflict_window(bufnr)
  if not bufnr or bufnr == 0 then
    bufnr = vim.api.nvim_get_current_buf()
  end
  if not is_valid_buf(bufnr) then
    vim.notify('No valid buffer open', vim.log.levels.WARN)
    return false
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local parsed = conflict.parse_conflicts(lines)
  if #parsed.conflicts == 0 then
    vim.notify('No merge conflicts found in current buffer', vim.log.levels.INFO)
    return false
  end

  -- Close any existing diff or conflict windows cleanly.
  require('diffy.ui').close_diff_window()
  M.close_conflict_window(true)

  source_win = vim.api.nvim_get_current_win()
  source_buf = bufnr
  source_file = vim.api.nvim_buf_get_name(bufnr)
  show_result = true
  has_changes = false
  result_is_empty_file = false
  active_conflict_idx = 1

  active_data = conflict.build_aligned_view(parsed)
  conflict_states = {}
  for id = 1, #active_data.conflicts do
    conflict_states[id] = 'unresolved'
  end

  setup_highlights()

  local config = require('diffy').config
  local layout = get_layout()
  local ft = vim.bo[source_buf].filetype

  -- Create top-left (Ours) buffer
  left_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[left_buf].buftype = 'nofile'
  vim.bo[left_buf].bufhidden = 'wipe'
  vim.api.nvim_buf_set_lines(left_buf, 0, -1, false, active_data.left_content)
  render.attach_syntax(
    left_buf,
    active_data.left_content,
    active_data.left_line_info,
    ft,
    source_buf
  )

  -- Create top-right (Theirs) buffer
  right_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[right_buf].buftype = 'nofile'
  vim.bo[right_buf].bufhidden = 'wipe'
  vim.api.nvim_buf_set_lines(right_buf, 0, -1, false, active_data.right_content)
  render.attach_syntax(
    right_buf,
    active_data.right_content,
    active_data.right_line_info,
    ft,
    source_buf
  )

  -- Create editable bottom Result buffer (use 'hide' so toggling the pane preserves edits/undo)
  local initial_result_lines
  initial_result_lines, region_bounds = conflict.build_initial_result(parsed)
  result_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[result_buf].buftype = 'nofile'
  vim.bo[result_buf].bufhidden = 'hide'
  vim.bo[result_buf].swapfile = false
  vim.bo[result_buf].tabstop = vim.bo[source_buf].tabstop
  vim.bo[result_buf].vartabstop = vim.bo[source_buf].vartabstop
  vim.bo[result_buf].shiftwidth = vim.bo[source_buf].shiftwidth
  vim.bo[result_buf].softtabstop = vim.bo[source_buf].softtabstop
  vim.bo[result_buf].expandtab = vim.bo[source_buf].expandtab
  updating_result = true
  vim.api.nvim_buf_set_lines(result_buf, 0, -1, false, initial_result_lines)
  updating_result = false

  if ft and ft ~= '' then
    local lang = vim.treesitter.language.get_lang(ft) or ft
    local ok_ts = pcall(vim.treesitter.start, result_buf, lang)
    if not ok_ts then
      vim.bo[result_buf].syntax = ft
    end
  end

  vim.api.nvim_buf_attach(result_buf, false, {
    on_lines = on_result_lines,
  })

  -- Open top-left (Ours) and top-right (Theirs) windows
  left_win = vim.api.nvim_open_win(left_buf, true, {
    relative = 'editor',
    width = layout.content_width,
    height = layout.top_height,
    col = layout.col,
    row = layout.row,
    style = 'minimal',
    border = config.border,
    title = format_pane_title('Current', active_data.ours_label, layout.content_width),
    title_pos = 'center',
  })
  last_compare_win = left_win

  right_win = vim.api.nvim_open_win(right_buf, false, {
    relative = 'editor',
    width = layout.content_width,
    height = layout.top_height,
    col = layout.col + layout.content_width + 2,
    row = layout.row,
    style = 'minimal',
    border = config.border,
    title = format_pane_title('Incoming', active_data.theirs_label, layout.content_width),
    title_pos = 'center',
  })

  gutter_width = 4
  for _, info in ipairs({ active_data.left_line_info or {}, active_data.right_line_info or {} }) do
    for _, line in ipairs(info) do
      gutter_width = math.max(gutter_width, #(tostring(line.num or '')))
    end
  end

  for _, win in ipairs({ left_win, right_win }) do
    local wo = vim.wo[win]
    wo.wrap = config.wrap
    wo.linebreak = false
    wo.breakindent = false
    wo.showbreak = ''
    wo.smoothscroll = true
    wo.number = true
    wo.relativenumber = false
    wo.numberwidth = 1
    wo.cursorline = true
    wo.cursorlineopt = 'number'
    wo.signcolumn = 'no'
    wo.foldcolumn = '0'
    wo.foldenable = false
    wo.list = false
    wo.conceallevel = 0
    wo.winblend = config.winblend
    wo.statuscolumn = '%!v:lua.require("diffy.conflict_ui").statuscolumn()'

    local buf = vim.api.nvim_win_get_buf(win)
    vim.bo[buf].tabstop = vim.bo[source_buf].tabstop
    vim.bo[buf].vartabstop = vim.bo[source_buf].vartabstop
    vim.bo[buf].modifiable = false
  end

  -- Open bottom Result window
  create_result_window(layout, config)

  -- Open footer window
  footer_total_width = layout.outer_width
  footer_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[footer_buf].buftype = 'nofile'
  vim.bo[footer_buf].bufhidden = 'wipe'
  footer_win = vim.api.nvim_open_win(footer_buf, false, {
    relative = 'editor',
    width = layout.outer_width,
    height = 1,
    col = layout.col,
    row = layout.footer_row,
    style = 'minimal',
    border = 'none',
    focusable = false,
  })

  vim.cmd('redraw')
  refresh_visuals()
  setup_autocmds()
  setup_keymaps()
  focus_conflict(1, false)

  return true
end

-- Expose internal handles for testing and inspection.
function M._get_state()
  return {
    left_win = left_win,
    right_win = right_win,
    result_win = result_win,
    footer_win = footer_win,
    base_win = base_win,
    left_buf = left_buf,
    right_buf = right_buf,
    result_buf = result_buf,
    footer_buf = footer_buf,
    base_buf = base_buf,
    conflict_states = conflict_states,
    region_bounds = region_bounds,
    active_conflict_idx = active_conflict_idx,
    show_result = show_result,
    has_changes = has_changes,
    result_is_empty_file = result_is_empty_file,
  }
end

return M
