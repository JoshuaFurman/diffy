local M = {}

-- Configuration
M.config = {
  width = 0.95,
  height = 0.95,
  border = 'rounded',
  winblend = 0,
  wrap = true,
}

-- Setup function
function M.setup(opts)
  M.config = vim.tbl_deep_extend('force', M.config, opts or {})

  -- Create commands
  vim.api.nvim_create_user_command('Diffy', function(args)
    M.open_diff(args.args)
  end, {
    nargs = '?',
    complete = function(arg_lead)
      local options = { 'staged', 'conflicts', 'resolve' }
      return vim.tbl_filter(function(item)
        return vim.startswith(item, arg_lead)
      end, options)
    end,
    desc = 'Open diff viewer or merge conflict resolver for current buffer',
  })
end

-- Open merge conflict resolver for a buffer (defaults to current buffer)
function M.open_conflicts(bufnr)
  local conflict_ui = require('diffy.conflict_ui')
  local target_buf = (bufnr and bufnr ~= 0) and bufnr or vim.api.nvim_get_current_buf()
  return conflict_ui.open_conflict_window(target_buf)
end

-- Open diff viewer (auto-detects merge conflicts when no target is given)
function M.open_diff(target)
  local trimmed_target = target and vim.trim(target) or ''

  if trimmed_target == 'conflicts' or trimmed_target == 'resolve' then
    M.open_conflicts(0)
    return
  end

  if trimmed_target == '' then
    local conflict = require('diffy.conflict')
    local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    if conflict.has_conflicts(lines) then
      M.open_conflicts(0)
      return
    end
  end

  local git = require('diffy.git')
  local ui = require('diffy.ui')

  -- Get current file
  local current_file = vim.api.nvim_buf_get_name(0)
  if current_file == '' then
    vim.notify('No file open', vim.log.levels.WARN)
    return
  end

  -- Get diff data
  local diff_data = git.get_diff(current_file, trimmed_target ~= '' and trimmed_target or nil)
  if not diff_data then
    vim.notify('No diff available', vim.log.levels.INFO)
    return
  end

  -- Open UI
  ui.open_diff_window(diff_data)
end

-- Close diff viewer or conflict resolver
function M.close_diff()
  local ui = require('diffy.ui')
  local conflict_ui = require('diffy.conflict_ui')
  ui.close_diff_window()
  conflict_ui.close_conflict_window(true)
end

return M
