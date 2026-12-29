local M = {}

---The oldest Neovim Agitate runs on, because `vim.system` arrived in it.
local MINIMUM = { major = 0, minor = 10 }

---The notification level each health level corresponds to.
local LEVELS = {
  ok = vim.log.levels.INFO,
  info = vim.log.levels.INFO,
  warn = vim.log.levels.WARN,
  error = vim.log.levels.ERROR,
}

---Reports the editor version.
---@param report fun(level: string, message: string)
function M._version(report)
  local version = vim.version()
  local text = version.major .. '.' .. version.minor .. '.' .. version.patch

  if version.major > MINIMUM.major or (version.major == MINIMUM.major and version.minor >= MINIMUM.minor) then
    return report('ok', 'Neovim ' .. text)
  end

  report('error', 'Neovim ' .. text .. '. Agitate needs ' .. MINIMUM.major .. '.' .. MINIMUM.minor .. ' or newer for `vim.system`.')
end

---Reports the two executables every command depends on.
---@param report fun(level: string, message: string)
function M._executables(report)
  local reasons = {
    curl = 'Every GitHub request runs through it.',
    git = 'Every repository, branch and file command runs through it.',
  }

  for _, name in ipairs({ 'curl', 'git' }) do
    if vim.fn.executable(name) == 1 then
      report('ok', '`' .. name .. '` found')
    else
      report('error', '`' .. name .. '` not found. ' .. reasons[name])
    end
  end
end

---Reports whether vim-fugitive is available.
---
---A warning rather than an error: everything except the status window that
---`:AgitateRepoInit` can open works without it.
---@param report fun(level: string, message: string)
function M._fugitive(report)
  if vim.fn.exists(':G') > 0 then
    return report('ok', 'vim-fugitive is loaded')
  end

  report('warn', 'vim-fugitive is not loaded. Agitate assumes it: `repo.init.show_status` opens its status window.')
end

---Collects the report for `:checkhealth agitate`.
---
---`:checkhealth` gathers its lines synchronously, and several of these checks
---are not: the token command may prompt a password manager, the login and the
---scopes are network calls, and reading `origin` runs git. Those render as
---pending and arrive by notification instead.
---
---Both resolutions are cached for the session, so a second run reports them in
---full and in place. The pending state is a first run condition rather than a
---permanent split, and the report says so.
function M.check()
  -- True only while `check` is still collecting. An answer that arrives after
  -- that has nowhere to render: the report buffer is already written.
  local collecting = true

  ---@param level string One of `vim.health`'s levels
  ---@param message string
  local function report(level, message)
    if collecting then
      return vim.health[level](message)
    end

    vim.notify('Agitate health: ' .. message, LEVELS[level])
  end

  vim.health.start('agitate')

  M._version(report)
  M._executables(report)
  M._fugitive(report)

  local answered = {}

  require('agitate.service.token').resolve(function(_, source)
    answered.token = true

    if not source then
      return report('warn', 'No GitHub access token resolved. Set `github_access_token` or `github_access_token_cmd`, or log in with `gh`.')
    end

    report('ok', 'GitHub access token resolved from ' .. (require('agitate.service.token').SOURCES[source] or source))

    -- Only asked once a token exists. `X-OAuth-Scopes` comes back on this
    -- endpoint and nowhere else, and an unauthenticated call would report the
    -- absence of scopes rather than the absence of a credential.
    require('agitate.service.github').call({ path = 'user', capture_header = 'x-oauth-scopes' }, 'read your account', 200, function(ok, body, response)
      answered.scopes = true

      if not ok then
        return report('warn', 'Could not read your account with that token. ' .. (type(body) == 'table' and body.message or ''))
      end

      -- `captured` is nil both for a curl too old to read headers and for a
      -- fine grained token, which sends the header empty. Either way the
      -- honest answer is that the scopes are not known from here.
      if not response or not response.captured then
        report('info', 'Token scopes unknown. curl 7.84 or newer reports them, and a fine grained token has none to report.')
      else
        report('ok', 'Token scopes: ' .. response.captured)
      end

      report('info', 'Authenticated as `' .. ((type(body) == 'table' and body.login) or 'unknown') .. '`')
    end)
  end)

  if not answered.token then
    report('info', 'GitHub access token: pending. It is resolving now, and the answer arrives as a notification. A second run reports it here.')
  end

  require('agitate.service.token').username(function(login, source)
    answered.username = true

    if not login then
      return report('warn', 'No GitHub username. Set `github_username`, pass `-u`, or log in with `gh`.')
    end

    report('ok', 'GitHub username `' .. login .. '`, from ' .. (source == 'config' and '`github_username`' or '`gh api user`'))
  end)

  if not answered.username then
    report('info', 'GitHub username: pending. The answer arrives as a notification.')
  end

  if answered.token and not answered.scopes then
    report('info', 'Token scopes and login: pending. The account lookup is running, and its answers arrive as notifications.')
  end

  require('agitate.util').origin_repository(function(owner, repository, unreadable_remote)
    answered.origin = true

    if not owner or not repository then
      -- Two different situations, one piece of advice. Naming the remote tells
      -- a user in a GitLab checkout that it was read and not understood, rather
      -- than leaving them wondering whether Agitate saw it at all.
      if unreadable_remote then
        return report(
          'warn',
          '`origin` here is '
            .. unreadable_remote
            .. ', which is not a GitHub remote. Commands that default to the current repository need `-u` and `-r` instead.'
        )
      end

      return report('warn', 'No GitHub `origin` here. Commands that default to the current repository need `-u` and `-r` instead.')
    end

    report('ok', '`origin` points at ' .. owner .. '/' .. repository)
  end)

  if not answered.origin then
    report('info', '`origin`: pending. The answer arrives as a notification.')
  end

  collecting = false
end

return M
