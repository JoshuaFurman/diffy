local conflict = require('diffy.conflict')
local conflict_ui = require('diffy.conflict_ui')
local diffy = require('diffy')

local function equal(actual, expected, msg)
  assert(
    vim.deep_equal(actual, expected),
    (msg and (msg .. ': ') or '')
      .. 'Expected '
      .. vim.inspect(expected)
      .. ', got '
      .. vim.inspect(actual)
  )
end

local function test_parsing_and_alignment()
  -- Standard 2-way + diff3 conflicts
  local lines = {
    'local M = {}',
    '<<<<<<< HEAD',
    'local x = get_user_name()',
    '=======',
    'local x = get_account_name()',
    'local extra = true',
    '>>>>>>> feat/auth',
    'return M',
    '<<<<<<< HEAD',
    'a = 1',
    '||||||| base-rev',
    'a = 0',
    '=======',
    'a = 2',
    '>>>>>>> feat/auth',
  }

  assert(conflict.has_conflicts(lines), 'Expected conflict detection to succeed')
  assert(not conflict.has_conflicts({ 'plain', 'lines' }), 'Plain lines have no conflicts')
  assert(
    not conflict.has_conflicts({ '<<<<<<< HEAD', 'unclosed without sep' }),
    'Unclosed conflict marker must not be treated as a valid conflict'
  )

  local parsed = conflict.parse_conflicts(lines)
  equal(#parsed.conflicts, 2, 'Expected 2 conflicts')
  equal(parsed.ours_label, 'HEAD')
  equal(parsed.theirs_label, 'feat/auth')
  equal(parsed.conflicts[1].ours, { 'local x = get_user_name()' })
  equal(parsed.conflicts[1].base, nil)
  equal(parsed.conflicts[1].theirs, { 'local x = get_account_name()', 'local extra = true' })
  equal(parsed.conflicts[2].base, { 'a = 0' })
  equal(parsed.conflicts[2].base_label, 'base-rev')

  -- Aligned view preserves context, linematch pairing, filler rows, and word diffs.
  local view = conflict.build_aligned_view(parsed)
  equal(view.left_content[1], 'local M = {}')
  equal(view.right_content[1], 'local M = {}')
  equal(view.left_line_info[1].type, 'context')

  -- Conflict 1 occupies rows 2-3: row 2 paired, row 3 filler on left.
  equal(view.conflicts[1].display_start, 2)
  equal(view.conflicts[1].display_end, 3)
  equal(view.left_line_info[2].type, 'conflict')
  equal(view.right_line_info[2].type, 'conflict')
  assert(view.word_diffs[2], 'Expected inline word diff on paired conflict row')
  equal(view.left_line_info[3].type, 'empty')
  equal(view.right_line_info[3].type, 'conflict')
  equal(view.right_content[3], 'local extra = true')

  -- Malformed block followed by valid conflict preserves malformed lines as context.
  local malformed = {
    '<<<<<<< HEAD',
    'stray line',
    '<<<<<<< REAL_OURS',
    'ours line',
    '=======',
    'theirs line',
    '>>>>>>> REAL_THEIRS',
  }
  local parsed_malformed = conflict.parse_conflicts(malformed)
  equal(#parsed_malformed.conflicts, 1, 'Only the complete conflict should be parsed')
  equal(parsed_malformed.segments[1].type, 'context')
  equal(parsed_malformed.segments[1].lines, { '<<<<<<< HEAD', 'stray line' })
  equal(parsed_malformed.conflicts[1].ours, { 'ours line' })
  equal(parsed_malformed.conflicts[1].theirs, { 'theirs line' })

  -- Custom conflict marker length (9 chars) ignores 7-char markers inside conflict body.
  local custom_len = {
    '<<<<<<<<< HEAD',
    '=======',
    'ours body',
    '=========',
    'theirs body',
    '>>>>>>>>> branch',
  }
  local parsed_custom = conflict.parse_conflicts(custom_len)
  equal(#parsed_custom.conflicts, 1)
  equal(parsed_custom.conflicts[1].ours, { '=======', 'ours body' })
  equal(parsed_custom.conflicts[1].theirs, { 'theirs body' })

  -- Empty sides (ours empty, theirs empty, both empty).
  local empty_sides = {
    '<<<<<<< HEAD',
    '=======',
    'added_by_theirs',
    '>>>>>>> feat',
    '<<<<<<< HEAD',
    'kept_by_ours',
    '=======',
    '>>>>>>> feat',
    '<<<<<<< HEAD',
    '=======',
    '>>>>>>> feat',
  }
  local parsed_empty = conflict.parse_conflicts(empty_sides)
  equal(#parsed_empty.conflicts, 3)
  equal(parsed_empty.conflicts[1].ours, {})
  equal(parsed_empty.conflicts[1].theirs, { 'added_by_theirs' })
  equal(parsed_empty.conflicts[2].ours, { 'kept_by_ours' })
  equal(parsed_empty.conflicts[2].theirs, {})
  equal(parsed_empty.conflicts[3].ours, {})
  equal(parsed_empty.conflicts[3].theirs, {})
  local empty_view = conflict.build_aligned_view(parsed_empty)
  equal(#empty_view.left_content, 3)
  equal(#empty_view.right_content, 3)
end

local function test_git_stage_base_lookup()
  local tmp = vim.fn.tempname()
  vim.fn.mkdir(tmp, 'p')

  local function git_run(args)
    local cmd = vim.list_extend({ 'git', '-C', tmp }, args)
    local out = vim.fn.system(cmd)
    assert(vim.v.shell_error == 0, 'git failed: ' .. table.concat(cmd, ' ') .. '\n' .. out)
  end

  git_run({ 'init', '-b', 'main' })
  git_run({ 'config', 'user.email', 'test@example.com' })
  git_run({ 'config', 'user.name', 'Test User' })
  git_run({ 'config', 'commit.gpgsign', 'false' })
  git_run({ 'config', 'merge.conflictStyle', 'merge' })

  local file_path = tmp .. '/sample.lua'
  vim.fn.writefile({
    'local a = 1',
    'local value = "base"',
    'local z = 9',
  }, file_path)
  git_run({ 'add', 'sample.lua' })
  git_run({ 'commit', '-m', 'base' })

  git_run({ 'checkout', '-b', 'feature' })
  vim.fn.writefile({
    'local a = 1',
    'local value = "theirs"',
    'local z = 9',
  }, file_path)
  git_run({ 'commit', '-am', 'feature change' })

  git_run({ 'checkout', 'main' })
  vim.fn.writefile({
    'local a = 1',
    'local value = "ours"',
    'local z = 9',
  }, file_path)
  git_run({ 'commit', '-am', 'main change' })

  -- Trigger a real merge conflict (exit code 1 expected).
  vim.fn.system({ 'git', '-C', tmp, 'merge', 'feature' })
  assert(vim.v.shell_error ~= 0, 'Expected merge conflict')

  local conflicted_lines = vim.fn.readfile(file_path)
  local parsed = conflict.parse_conflicts(conflicted_lines)
  equal(#parsed.conflicts, 1, 'Expected 1 conflict from real git merge')
  equal(parsed.conflicts[1].base, nil, '2-way merge markers should not embed base')

  local base_lines, label = conflict.get_conflict_base(parsed, 1, file_path)
  equal(base_lines, { 'local value = "base"' }, 'Expected stage :1: ancestor slice')
  equal(label, 'Base (:1:)')

  vim.fn.delete(tmp, 'rf')
end

local function test_conflict_ui_workflow()
  vim.o.columns, vim.o.lines = 140, 44

  local source_win = vim.api.nvim_get_current_win()
  local source_buf = vim.api.nvim_get_current_buf()
  local original_lines = {
    'local M = {}',
    '<<<<<<< HEAD',
    'local mode = "fast"',
    '||||||| base',
    'local mode = "default"',
    '=======',
    'local mode = "safe"',
    'local retries = 3',
    '>>>>>>> feat/safe',
    'local sep = true',
    '<<<<<<< HEAD',
    'return mode',
    '=======',
    'return mode, retries',
    '>>>>>>> feat/safe',
  }
  vim.api.nvim_buf_set_lines(source_buf, 0, -1, false, original_lines)

  -- Auto-detection via diffy.open_diff() opens conflict mode directly.
  diffy.open_diff('')
  local st = conflict_ui._get_state()
  assert(st.left_win and vim.api.nvim_win_is_valid(st.left_win), 'Left pane should open')
  assert(st.right_win and vim.api.nvim_win_is_valid(st.right_win), 'Right pane should open')
  assert(st.result_win and vim.api.nvim_win_is_valid(st.result_win), 'Result pane should open')
  assert(st.footer_win and vim.api.nvim_win_is_valid(st.footer_win), 'Footer should open')
  assert(not vim.bo[st.left_buf].modifiable, 'Left compare pane must be read-only')
  assert(not vim.bo[st.right_buf].modifiable, 'Right compare pane must be read-only')
  assert(vim.bo[st.result_buf].modifiable, 'Bottom Result pane must be editable')

  -- Verify initial Result pane shows clean placeholders (no conflict markers).
  local res_lines = vim.api.nvim_buf_get_lines(st.result_buf, 0, -1, false)
  assert(res_lines[2]:find('Conflict 1', 1, true), 'Expected placeholder for conflict 1')
  assert(res_lines[4]:find('Conflict 2', 1, true), 'Expected placeholder for conflict 2')
  for _, line in ipairs(res_lines) do
    assert(not line:find('<<<<<<<', 1, true), 'Result pane must not contain conflict markers')
  end

  -- Verify unresolved gutter signs use '1' on left and '2' on right.
  local left_gutter = vim.api.nvim_eval_statusline(vim.wo[st.left_win].statuscolumn, {
    winid = st.left_win,
    use_statuscol_lnum = 2,
    highlights = true,
  })
  local right_gutter = vim.api.nvim_eval_statusline(vim.wo[st.right_win].statuscolumn, {
    winid = st.right_win,
    use_statuscol_lnum = 2,
    highlights = true,
  })
  assert(left_gutter.str:sub(1, 1) == '1', 'Expected unresolved left gutter sign "1"')
  assert(right_gutter.str:sub(1, 1) == '2', 'Expected unresolved right gutter sign "2"')

  -- Verify Result buffer does not hijack single-letter Vim editing keys.
  local result_maps = vim.api.nvim_buf_get_keymap(st.result_buf, 'n')
  equal(#result_maps, 1, 'Result buffer should only bind <Tab>')
  equal(result_maps[1].lhs, '<Tab>')

  -- Pick theirs (2) on Conflict 1 -> stays on Conflict 1, updates Result live, shifts Conflict 2.
  conflict_ui.resolve_current_conflict('theirs')
  st = conflict_ui._get_state()
  equal(st.active_conflict_idx, 1, 'Picking must stay on the current conflict')
  equal(st.conflict_states[1], 'theirs')
  equal(st.region_bounds[1], { start_row = 1, end_row = 3 })
  equal(st.region_bounds[2], { start_row = 4, end_row = 5 })
  equal(vim.api.nvim_buf_get_lines(st.result_buf, 0, 4, false), {
    'local M = {}',
    'local mode = "safe"',
    'local retries = 3',
    'local sep = true',
  })

  -- Resolved gutter sign switches to checkmark.
  local resolved_gutter = vim.api.nvim_eval_statusline(vim.wo[st.left_win].statuscolumn, {
    winid = st.left_win,
    use_statuscol_lnum = 2,
    highlights = true,
  })
  assert(resolved_gutter.str:find('✓', 1, true), 'Expected resolved gutter checkmark')

  -- Test 'both', 'both_reverse', 'none', 'ours', and 'unresolved' reset on Conflict 1.
  conflict_ui.resolve_current_conflict('both')
  equal(vim.api.nvim_buf_get_lines(st.result_buf, 1, 4, false), {
    'local mode = "fast"',
    'local mode = "safe"',
    'local retries = 3',
  })
  conflict_ui.resolve_current_conflict('both_reverse')
  equal(vim.api.nvim_buf_get_lines(st.result_buf, 1, 4, false), {
    'local mode = "safe"',
    'local retries = 3',
    'local mode = "fast"',
  })
  conflict_ui.resolve_current_conflict('none')
  st = conflict_ui._get_state()
  equal(st.region_bounds[1], { start_row = 1, end_row = 1 })
  equal(st.region_bounds[2], { start_row = 2, end_row = 3 })

  conflict_ui.resolve_current_conflict('unresolved')
  st = conflict_ui._get_state()
  equal(st.conflict_states[1], 'unresolved')
  equal(st.region_bounds[1], { start_row = 1, end_row = 2 })

  conflict_ui.resolve_current_conflict('theirs')

  -- Peek at Base popup via v and close it.
  conflict_ui.toggle_base_popup()
  st = conflict_ui._get_state()
  assert(st.base_win and vim.api.nvim_win_is_valid(st.base_win), 'Base popup should open')
  equal(vim.api.nvim_buf_get_lines(st.base_buf, 0, -1, false), { 'local mode = "default"' })
  conflict_ui.toggle_base_popup()
  st = conflict_ui._get_state()
  equal(st.base_win, nil, 'Base popup should close on toggle')

  -- Toggle Result pane off and back on.
  conflict_ui.toggle_result_pane()
  st = conflict_ui._get_state()
  equal(st.show_result, false)
  equal(st.result_win, nil)
  vim.o.columns = 110
  vim.api.nvim_exec_autocmds('VimResized', {})
  conflict_ui.toggle_result_pane()
  st = conflict_ui._get_state()
  equal(st.show_result, true)
  assert(st.result_win and vim.api.nvim_win_is_valid(st.result_win))

  -- Navigate to Conflict 2 with n, then press e to seed & edit manually in Result.
  conflict_ui.jump_to_next_conflict()
  st = conflict_ui._get_state()
  equal(st.active_conflict_idx, 2)

  conflict_ui.focus_result_pane(true)
  st = conflict_ui._get_state()
  equal(vim.api.nvim_get_current_win(), st.result_win, 'Focus should move to Result pane')
  equal(st.conflict_states[2], 'edited', 'Seeding unresolved conflict should mark it edited')
  equal(vim.api.nvim_buf_get_lines(st.result_buf, 4, 6, false), {
    'return mode',
    'return mode, retries',
  })

  -- Manually edit Conflict 2 lines directly in result_buf (simulating user editing).
  vim.api.nvim_buf_set_lines(st.result_buf, 4, 6, false, {
    'local ok = retries > 0',
    'return mode, ok',
  })
  vim.wait(20, function()
    return false
  end)
  st = conflict_ui._get_state()
  equal(st.region_bounds[2], { start_row = 4, end_row = 6 })
  equal(st.conflict_states[2], 'edited')

  -- Return to compare pane via focus_compare_pane (<Tab>).
  conflict_ui.focus_compare_pane()
  assert(vim.api.nvim_get_current_win() == st.left_win, 'Should return to compare pane')

  -- Apply to source buffer (does not write to disk) and verify clean cleanup.
  assert(conflict_ui.apply_to_buffer(false), 'Apply should succeed when all conflicts resolved')
  equal(vim.api.nvim_get_current_win(), source_win)
  equal(vim.api.nvim_buf_get_lines(source_buf, 0, -1, false), {
    'local M = {}',
    'local mode = "safe"',
    'local retries = 3',
    'local sep = true',
    'local ok = retries > 0',
    'return mode, ok',
  })
  equal(#vim.api.nvim_get_autocmds({ group = 'DiffyConflictUI' }), 0)

  -- Partial apply with unresolved conflict restores original markers (never leaks placeholder).
  vim.api.nvim_buf_set_lines(source_buf, 0, -1, false, original_lines)
  diffy.open_conflicts(source_buf)
  conflict_ui.resolve_current_conflict('ours')
  assert(conflict_ui.apply_to_buffer(true), 'Partial apply with markers should succeed')
  local partial_lines = vim.api.nvim_buf_get_lines(source_buf, 0, -1, false)
  equal(partial_lines, {
    'local M = {}',
    'local mode = "fast"',
    'local sep = true',
    '<<<<<<< HEAD',
    'return mode',
    '=======',
    'return mode, retries',
    '>>>>>>> feat/safe',
  })
  for _, line in ipairs(partial_lines) do
    assert(not line:find('press 1', 1, true), 'Placeholder text must never leak into source buffer')
  end

  -- Single-conflict file resolved to 'none' produces an empty buffer without stray blank line.
  vim.api.nvim_buf_set_lines(source_buf, 0, -1, false, {
    '<<<<<<< HEAD',
    'only ours',
    '=======',
    'only theirs',
    '>>>>>>> feat',
  })
  diffy.open_conflicts(source_buf)
  conflict_ui.resolve_current_conflict('none')
  assert(conflict_ui.apply_to_buffer(false))
  equal(vim.api.nvim_buf_get_lines(source_buf, 0, -1, false), { '' })

  -- Switching from none -> ours inside a single-conflict empty file restores lines cleanly.
  vim.api.nvim_buf_set_lines(source_buf, 0, -1, false, {
    '<<<<<<< HEAD',
    'only ours',
    '=======',
    'only theirs',
    '>>>>>>> feat',
  })
  diffy.open_conflicts(source_buf)
  conflict_ui.resolve_current_conflict('none')
  conflict_ui.resolve_current_conflict('ours')
  assert(conflict_ui.apply_to_buffer(false))
  equal(vim.api.nvim_buf_get_lines(source_buf, 0, -1, false), { 'only ours' })
end

return function()
  test_parsing_and_alignment()
  test_git_stage_base_lookup()
  test_conflict_ui_workflow()
  print('✓ Merge conflict parsing, git base lookup, and 3-pane UI tests passed')
end
