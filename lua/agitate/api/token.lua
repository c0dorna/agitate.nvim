local M = {}

local ok, agitate_error = pcall(require, 'agitate.error')
if not ok then
  local message = require('agitate.const.error').import
  vim.notify(message, vim.log.levels.ERROR)
  error(message, 0)
end

function M.setup()
  vim.api.nvim_create_user_command('AgitateTokenReload', function()
    local core_ok, core_or_err = pcall(require, 'agitate.core.token')

    if not core_ok then
      return agitate_error.throw(core_or_err)
    end

    core_or_err.Reload()
  end, { nargs = 0, desc = 'Resolve the GitHub access token again' })
end

return M
