local git = require('diffy.git')
local M = {}

local function match_open_marker(line)
  local marker = line:match('^(<<<<<<<+)$')
  if marker then
    return #marker, ''
  end

  local spaced_marker, label = line:match('^(<<<<<<<+) (.*)$')
  if spaced_marker then
    return #spaced_marker, vim.trim(label)
  end

  return nil, nil
end

local function match_base_marker(line, marker_len)
  local prefix = string.rep('|', marker_len)
  if line == prefix then
    return true, ''
  end
  if line:sub(1, marker_len + 1) == prefix .. ' ' then
    return true, vim.trim(line:sub(marker_len + 2))
  end
  return false, nil
end

local function match_sep_marker(line, marker_len)
  return line == string.rep('=', marker_len)
end

local function match_close_marker(line, marker_len)
  local prefix = string.rep('>', marker_len)
  if line == prefix then
    return true, ''
  end
  if line:sub(1, marker_len + 1) == prefix .. ' ' then
    return true, vim.trim(line:sub(marker_len + 2))
  end
  return false, nil
end

local function append_context_lines(segments, ours_lines, theirs_lines, new_lines)
  if #new_lines == 0 then
    return
  end

  local last = segments[#segments]
  if not last or last.type ~= 'context' then
    last = { type = 'context', lines = {} }
    segments[#segments + 1] = last
  end

  for _, line in ipairs(new_lines) do
    last.lines[#last.lines + 1] = line
    ours_lines[#ours_lines + 1] = line
    theirs_lines[#theirs_lines + 1] = line
  end
end

local function copy_list(list)
  local out = {}
  for i = 1, #(list or {}) do
    out[i] = list[i]
  end
  return out
end

-- Parse buffer lines into ordered context and conflict segments.
-- Supports standard 2-way markers, diff3/zdiff3 markers, and custom marker lengths.
-- Incomplete/malformed marker blocks are safely preserved as context lines.
function M.parse_conflicts(lines)
  local segments = {}
  local conflicts = {}
  local ours_lines = {}
  local theirs_lines = {}

  local state = 'context'
  local current = nil

  local function flush_incomplete()
    if current then
      append_context_lines(segments, ours_lines, theirs_lines, current.raw_lines)
      current = nil
    end
    state = 'context'
  end

  local function start_conflict(marker_len, ours_label, line)
    current = {
      marker_len = marker_len,
      ours_label = ours_label,
      base_label = nil,
      theirs_label = '',
      ours = {},
      base = nil,
      theirs = {},
      raw_lines = { line },
    }
    state = 'ours'
  end

  for _, line in ipairs(lines or {}) do
    if state == 'context' then
      local marker_len, ours_label = match_open_marker(line)
      if marker_len then
        start_conflict(marker_len, ours_label, line)
      else
        append_context_lines(segments, ours_lines, theirs_lines, { line })
      end
    elseif state == 'ours' then
      local nested_len, nested_label = match_open_marker(line)
      if nested_len then
        flush_incomplete()
        start_conflict(nested_len, nested_label, line)
      else
        local is_base, base_label = match_base_marker(line, current.marker_len)
        if is_base then
          current.raw_lines[#current.raw_lines + 1] = line
          current.base = {}
          current.base_label = base_label
          state = 'base'
        elseif match_sep_marker(line, current.marker_len) then
          current.raw_lines[#current.raw_lines + 1] = line
          state = 'theirs'
        else
          current.raw_lines[#current.raw_lines + 1] = line
          current.ours[#current.ours + 1] = line
        end
      end
    elseif state == 'base' then
      local nested_len, nested_label = match_open_marker(line)
      if nested_len then
        flush_incomplete()
        start_conflict(nested_len, nested_label, line)
      elseif match_sep_marker(line, current.marker_len) then
        current.raw_lines[#current.raw_lines + 1] = line
        state = 'theirs'
      else
        current.raw_lines[#current.raw_lines + 1] = line
        current.base[#current.base + 1] = line
      end
    elseif state == 'theirs' then
      local nested_len, nested_label = match_open_marker(line)
      if nested_len then
        flush_incomplete()
        start_conflict(nested_len, nested_label, line)
      else
        local is_close, theirs_label = match_close_marker(line, current.marker_len)
        if is_close then
          current.raw_lines[#current.raw_lines + 1] = line
          current.theirs_label = theirs_label

          local id = #conflicts + 1
          local ours_start = #ours_lines + 1
          for _, l in ipairs(current.ours) do
            ours_lines[#ours_lines + 1] = l
          end
          local ours_end = #ours_lines

          local theirs_start = #theirs_lines + 1
          for _, l in ipairs(current.theirs) do
            theirs_lines[#theirs_lines + 1] = l
          end
          local theirs_end = #theirs_lines

          local conflict = {
            id = id,
            marker_len = current.marker_len,
            ours_label = current.ours_label,
            base_label = current.base_label,
            theirs_label = current.theirs_label,
            ours = current.ours,
            base = current.base,
            theirs = current.theirs,
            raw_lines = current.raw_lines,
            ours_start = ours_start,
            ours_end = ours_end,
            theirs_start = theirs_start,
            theirs_end = theirs_end,
          }

          conflicts[id] = conflict
          segments[#segments + 1] = { type = 'conflict', conflict = conflict }
          current = nil
          state = 'context'
        else
          current.raw_lines[#current.raw_lines + 1] = line
          current.theirs[#current.theirs + 1] = line
        end
      end
    end
  end

  flush_incomplete()

  local first = conflicts[1]
  return {
    segments = segments,
    conflicts = conflicts,
    ours_lines = ours_lines,
    theirs_lines = theirs_lines,
    ours_label = first and first.ours_label or '',
    theirs_label = first and first.theirs_label or '',
  }
end

-- Fast check for whether a list of lines contains at least one valid merge conflict.
function M.has_conflicts(lines)
  if not lines or #lines == 0 then
    return false
  end

  local saw_open = false
  for _, line in ipairs(lines) do
    if match_open_marker(line) then
      saw_open = true
      break
    end
  end

  if not saw_open then
    return false
  end

  local parsed = M.parse_conflicts(lines)
  return #parsed.conflicts > 0
end

-- Format the placeholder text shown in the Result pane for an unresolved conflict.
function M.format_placeholder(conflict_id)
  return string.format(
    '── Conflict %d (unresolved): press 1 (ours), 2 (theirs), b (both), or e (edit) ──',
    conflict_id
  )
end

-- Return the replacement lines for a conflict given a resolution action.
function M.get_resolution_lines(conflict, resolution)
  if resolution == 'unresolved' then
    return { M.format_placeholder(conflict.id) }
  elseif resolution == 'ours' then
    return copy_list(conflict.ours)
  elseif resolution == 'theirs' then
    return copy_list(conflict.theirs)
  elseif resolution == 'both' then
    local out = copy_list(conflict.ours)
    for _, line in ipairs(conflict.theirs) do
      out[#out + 1] = line
    end
    return out
  elseif resolution == 'both_reverse' then
    local out = copy_list(conflict.theirs)
    for _, line in ipairs(conflict.ours) do
      out[#out + 1] = line
    end
    return out
  elseif resolution == 'none' then
    return {}
  elseif resolution == 'seed_edit' then
    if #conflict.ours > 0 and #conflict.theirs > 0 then
      local out = copy_list(conflict.ours)
      for _, line in ipairs(conflict.theirs) do
        out[#out + 1] = line
      end
      return out
    elseif #conflict.ours > 0 then
      return copy_list(conflict.ours)
    elseif #conflict.theirs > 0 then
      return copy_list(conflict.theirs)
    end
    return { '' }
  end

  return copy_list(conflict.ours)
end

-- Build side-by-side aligned display data (Ours on left, Theirs on right) with inline word diffs.
function M.build_aligned_view(parsed)
  local left_content = {}
  local right_content = {}
  local left_line_info = {}
  local right_line_info = {}
  local word_diffs = {}
  local left_num = 0
  local right_num = 0
  local display_line = 0

  for _, seg in ipairs(parsed.segments or {}) do
    if seg.type == 'context' then
      for _, line in ipairs(seg.lines) do
        left_num = left_num + 1
        right_num = right_num + 1
        display_line = display_line + 1
        left_content[display_line] = line
        right_content[display_line] = line
        left_line_info[display_line] = { num = left_num, type = 'context' }
        right_line_info[display_line] = { num = right_num, type = 'context' }
      end
    elseif seg.type == 'conflict' then
      local conflict = seg.conflict
      conflict.display_start = display_line + 1

      if #conflict.ours == 0 and #conflict.theirs == 0 then
        display_line = display_line + 1
        left_content[display_line] = ''
        right_content[display_line] = ''
        left_line_info[display_line] = { num = nil, type = 'conflict', conflict_id = conflict.id }
        right_line_info[display_line] = { num = nil, type = 'conflict', conflict_id = conflict.id }
      else
        local aligned = git.align_line_pairs(conflict.ours, conflict.theirs)
        for _, pair in ipairs(aligned) do
          display_line = display_line + 1
          local left_text = pair.left and conflict.ours[pair.left] or nil
          local right_text = pair.right and conflict.theirs[pair.right] or nil

          if left_text ~= nil and right_text ~= nil then
            left_num = left_num + 1
            right_num = right_num + 1
            left_content[display_line] = left_text
            right_content[display_line] = right_text
            left_line_info[display_line] = {
              num = left_num,
              type = 'conflict',
              conflict_id = conflict.id,
            }
            right_line_info[display_line] = {
              num = right_num,
              type = 'conflict',
              conflict_id = conflict.id,
            }
            word_diffs[display_line] = git.compute_word_diff(left_text, right_text)
          elseif left_text ~= nil then
            left_num = left_num + 1
            left_content[display_line] = left_text
            right_content[display_line] = ''
            left_line_info[display_line] = {
              num = left_num,
              type = 'conflict',
              conflict_id = conflict.id,
            }
            right_line_info[display_line] = {
              num = nil,
              type = 'empty',
              conflict_id = conflict.id,
            }
          else
            right_num = right_num + 1
            left_content[display_line] = ''
            right_content[display_line] = right_text
            left_line_info[display_line] = {
              num = nil,
              type = 'empty',
              conflict_id = conflict.id,
            }
            right_line_info[display_line] = {
              num = right_num,
              type = 'conflict',
              conflict_id = conflict.id,
            }
          end
        end
      end

      conflict.display_end = display_line
    end
  end

  return {
    left_content = left_content,
    right_content = right_content,
    left_line_info = left_line_info,
    right_line_info = right_line_info,
    word_diffs = word_diffs,
    conflicts = parsed.conflicts,
    segments = parsed.segments,
    ours_lines = parsed.ours_lines,
    theirs_lines = parsed.theirs_lines,
    ours_label = parsed.ours_label,
    theirs_label = parsed.theirs_label,
  }
end

-- Build initial lines and 0-based half-open [start_row, end_row) bounds for the Result buffer.
function M.build_initial_result(parsed)
  local lines = {}
  local region_bounds = {}

  for _, seg in ipairs(parsed.segments or {}) do
    if seg.type == 'context' then
      for _, line in ipairs(seg.lines) do
        lines[#lines + 1] = line
      end
    elseif seg.type == 'conflict' then
      local start_row = #lines
      lines[#lines + 1] = M.format_placeholder(seg.conflict.id)
      region_bounds[seg.conflict.id] = {
        start_row = start_row,
        end_row = start_row + 1,
      }
    end
  end

  return lines, region_bounds
end

-- Assemble final buffer lines from the Result buffer, substituting original conflict markers
-- back in for any conflicts that remain unresolved so placeholders can never leak.
function M.assemble_final_lines(parsed, result_lines, region_bounds, states, is_empty_file)
  local all_resolved = true
  for id = 1, #(parsed.conflicts or {}) do
    if states[id] == 'unresolved' then
      all_resolved = false
      break
    end
  end

  if is_empty_file and all_resolved then
    return {}
  end

  local out = {}
  local cursor = 0
  local total = #result_lines

  for id, conflict in ipairs(parsed.conflicts or {}) do
    if states[id] == 'unresolved' then
      local bounds = region_bounds[id]
      if bounds then
        local start_row = math.max(cursor, math.min(bounds.start_row, total))
        local end_row = math.max(start_row, math.min(bounds.end_row, total))
        for row = cursor + 1, start_row do
          out[#out + 1] = result_lines[row]
        end
        for _, raw_line in ipairs(conflict.raw_lines) do
          out[#out + 1] = raw_line
        end
        cursor = end_row
      end
    end
  end

  for row = cursor + 1, total do
    out[#out + 1] = result_lines[row]
  end

  return out
end

-- Map a 1-based line range [side_start, side_end] in a side file back to its range in base_lines
-- by anchoring on surrounding unchanged lines via vim.diff.
function M.map_range_to_base(base_lines, side_lines, side_start, side_end)
  local base_count = #(base_lines or {})
  local side_count = #(side_lines or {})

  if base_count == 0 then
    return 1, 0
  end
  if side_count == 0 then
    return 1, base_count
  end

  local base_text = table.concat(base_lines, '\n') .. '\n'
  local side_text = table.concat(side_lines, '\n') .. '\n'
  local hunks = vim.diff(base_text, side_text, {
    result_type = 'indices',
    algorithm = 'histogram',
  })

  -- Build map of unchanged side line -> base line.
  local side_to_base = {}
  local b_pos = 1
  local s_pos = 1

  for _, hunk in ipairs(hunks) do
    local s_base, c_base, s_side, c_side = hunk[1], hunk[2], hunk[3], hunk[4]
    local gap_base_end = c_base > 0 and (s_base - 1) or s_base
    local gap_side_end = c_side > 0 and (s_side - 1) or s_side

    while b_pos <= gap_base_end and s_pos <= gap_side_end do
      side_to_base[s_pos] = b_pos
      b_pos = b_pos + 1
      s_pos = s_pos + 1
    end

    if c_base > 0 then
      b_pos = s_base + c_base
    end
    if c_side > 0 then
      s_pos = s_side + c_side
    end
  end

  while b_pos <= base_count and s_pos <= side_count do
    side_to_base[s_pos] = b_pos
    b_pos = b_pos + 1
    s_pos = s_pos + 1
  end

  local base_start = 1
  for s = side_start - 1, 1, -1 do
    if side_to_base[s] then
      base_start = side_to_base[s] + 1
      break
    end
  end

  local base_end = base_count
  for s = side_end + 1, side_count do
    if side_to_base[s] then
      base_end = side_to_base[s] - 1
      break
    end
  end

  return base_start, base_end
end

-- Extract the common ancestor (Base) lines for a specific conflict.
-- Uses diff3/zdiff3 markers when present, or falls back to git index stage :1:.
function M.get_conflict_base(parsed, conflict_idx, file_path)
  local conflict = parsed and parsed.conflicts and parsed.conflicts[conflict_idx]
  if not conflict then
    return nil, nil
  end

  if conflict.base ~= nil then
    local label = conflict.base_label and conflict.base_label ~= '' and conflict.base_label
      or 'Base'
    return copy_list(conflict.base), label
  end

  if parsed.git_base_lines == nil then
    parsed.git_base_lines = false
    if file_path and file_path ~= '' then
      local abs_path = vim.fn.fnamemodify(file_path, ':p')
      local git_root = git.get_git_root(abs_path)
      if git_root and abs_path:sub(1, #git_root) == git_root then
        local rel_path = abs_path:sub(#git_root + 2)
        local stage_lines = git.get_stage_content(git_root, rel_path, 1)
        if stage_lines then
          parsed.git_base_lines = stage_lines
        end
      end
    end
  end

  if not parsed.git_base_lines then
    return nil, nil
  end

  local base_lines = parsed.git_base_lines
  local o_start, o_end =
    M.map_range_to_base(base_lines, parsed.ours_lines, conflict.ours_start, conflict.ours_end)
  local t_start, t_end =
    M.map_range_to_base(base_lines, parsed.theirs_lines, conflict.theirs_start, conflict.theirs_end)

  local start_line = math.max(o_start, t_start)
  local end_line = math.min(o_end, t_end)
  if start_line > end_line + 1 then
    start_line, end_line = o_start, o_end
  end

  local slice = {}
  for i = math.max(1, start_line), math.min(#base_lines, end_line) do
    slice[#slice + 1] = base_lines[i]
  end

  return slice, 'Base (:1:)'
end

return M
