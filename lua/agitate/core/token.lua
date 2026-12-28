local M = {}

---How each source is named in the report.
local SOURCES = {
  config = 'the configured `github_access_token`',
  command = '`github_access_token_cmd`',
  gh = '`gh auth token`',
}

---Drops the cached credential and resolves it again.
---
---Useful after rotating a token or unlocking a password manager, neither of
---which Agitate can notice on its own. The source is reported and the token
---never is: printing it would put the credential in `:messages` for the rest
---of the session, which is the opposite of what resolving from a command is
---for.
function M.Reload()
  local token = require('agitate.service.token')

  token.invalidate()

  token.resolve(function(_, source)
    if not source then
      return vim.notify('No GitHub access token resolved.', vim.log.levels.WARN)
    end

    vim.notify('GitHub access token resolved from ' .. (SOURCES[source] or source) .. '.', vim.log.levels.INFO)
  end)
end

return M
