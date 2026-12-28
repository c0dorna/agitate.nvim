local M = {}

local ok, agitate_error = pcall(require, 'agitate.error')
if not ok then
  local message = require('agitate.const.error').import
  vim.notify(message, vim.log.levels.ERROR)
  error(message, 0)
end

---Registers one operations command, deferring the `core.op` require until it runs.
---@param name string The command name
---@param method string The `core.op` function to call
---@param desc string The command description
local function command(name, method, desc)
  vim.api.nvim_create_user_command(name, function(opts)
    local core_ok, core_or_err = pcall(require, 'agitate.core.op')

    if not core_ok then
      return agitate_error.throw(core_or_err)
    end

    core_or_err[method](opts.fargs)
  end, { nargs = '*', desc = desc })
end

function M.setup()
  command('AgitateOpList', 'List', 'List what Agitate has in flight')
end

return M
