describe('health', function()
  local health = require('agitate.health')
  local token = require('agitate.service.token')
  local github = require('agitate.service.github')
  local util = require('agitate.util')
  local original = {}
  local reported, notified, executables, version

  ---Everything the report said, as one string, for a substring assertion.
  local function said()
    local lines = {}

    for _, entry in ipairs(reported) do
      lines[#lines + 1] = entry.level .. ': ' .. entry.message
    end

    return table.concat(lines, '\n')
  end

  before_each(function()
    original = {
      health = vim.health,
      executable = vim.fn.executable,
      exists = vim.fn.exists,
      version = vim.version,
      notify = vim.notify,
      resolve = token.resolve,
      username = token.username,
      call = github.call,
      origin = util.origin_repository,
    }

    reported, notified = {}, ''
    executables = { curl = 1, git = 1 }
    version = { major = 0, minor = 11, patch = 0 }

    vim.health = {
      start = function(name)
        reported[#reported + 1] = { level = 'start', message = name }
      end,
      ok = function(message)
        reported[#reported + 1] = { level = 'ok', message = message }
      end,
      warn = function(message)
        reported[#reported + 1] = { level = 'warn', message = message }
      end,
      error = function(message)
        reported[#reported + 1] = { level = 'error', message = message }
      end,
      info = function(message)
        reported[#reported + 1] = { level = 'info', message = message }
      end,
    }

    vim.fn.executable = function(name)
      return executables[name] or 0
    end

    vim.fn.exists = function()
      return 1
    end

    vim.version = function()
      return version
    end

    vim.notify = function(message)
      notified = notified .. tostring(message)
    end

    token.resolve = function(callback)
      callback('ghp_secret', 'command')
    end

    token.username = function(callback)
      callback('octocat', 'gh')
    end

    github.call = function(_, _, _, callback)
      callback(true, { login = 'octocat' }, { captured = 'repo, gist' })
    end

    util.origin_repository = function(callback)
      callback('acme', 'agitate')
    end
  end)

  after_each(function()
    vim.health, vim.fn.executable, vim.fn.exists = original.health, original.executable, original.exists
    vim.version, vim.notify = original.version, original.notify
    token.resolve, token.username = original.resolve, original.username
    github.call, util.origin_repository = original.call, original.origin
  end)

  it('reports the Neovim version as ok at or above 0.10', function()
    health.check()

    assert.is_truthy(said():find('ok: Neovim 0.11.0', 1, true))
  end)

  it('reports an error below 0.10', function()
    version = { major = 0, minor = 9, patch = 5 }

    health.check()

    assert.is_truthy(said():find('error: Neovim 0.9.5', 1, true))
  end)

  it('reports curl and git when both are executable', function()
    health.check()

    assert.is_truthy(said():find('ok: `curl` found', 1, true))
    assert.is_truthy(said():find('ok: `git` found', 1, true))
  end)

  it('reports an error for a missing curl', function()
    executables.curl = 0

    health.check()

    assert.is_truthy(said():find('error: `curl` not found', 1, true))
  end)

  it('warns when vim-fugitive is not loaded', function()
    vim.fn.exists = function()
      return 0
    end

    health.check()

    assert.is_truthy(said():find('warn: vim-fugitive', 1, true))
  end)

  it('names the source the token came from', function()
    health.check()

    assert.is_truthy(said():find('github_access_token_cmd', 1, true))
  end)

  -- A report that printed the credential would leave it in the health buffer
  -- and in `:messages`, which is the opposite of resolving it from a command.
  it('never prints the token itself', function()
    health.check()

    assert.is_nil(said():find('ghp_secret', 1, true))
    assert.is_nil(notified:find('ghp_secret', 1, true))
  end)

  it('warns when no token resolved', function()
    token.resolve = function(callback)
      callback(nil, nil)
    end

    health.check()

    assert.is_truthy(said():find('warn: No GitHub access token', 1, true))
  end)

  it('reports the scopes GitHub returned', function()
    health.check()

    assert.is_truthy(said():find('repo, gist', 1, true))
  end)

  it('reports unknown scopes when curl could not capture the header', function()
    github.call = function(_, _, _, callback)
      callback(true, { login = 'octocat' }, { captured = nil })
    end

    health.check()

    assert.is_truthy(said():find('scopes unknown', 1, true))
  end)

  it('reports the login it resolved', function()
    health.check()

    assert.is_truthy(said():find('octocat', 1, true))
  end)

  it('reports the origin repository it understands', function()
    health.check()

    assert.is_truthy(said():find('acme/agitate', 1, true))
  end)

  -- "Pass `-u` and `-r`" is the same advice either way, but a user in a GitLab
  -- checkout is told the remote was read and not understood, rather than left
  -- wondering whether Agitate saw it at all.
  it('names a remote it found but could not read as a GitHub one', function()
    util.origin_repository = function(callback)
      callback(nil, nil, 'git@gitlab.com:acme/agitate.git')
    end

    health.check()

    assert.is_truthy(said():find('gitlab.com', 1, true))
    assert.is_truthy(said():find('not a GitHub remote', 1, true))
  end)

  -- The scopes are a network call made after the token answers, so on a warm
  -- cache the token line is in place and this one is still outstanding.
  it('reports the account lookup as pending while it runs', function()
    github.call = function() end

    health.check()

    assert.is_truthy(said():find('scopes', 1, true))
    assert.is_truthy(said():find('pending', 1, true))
  end)

  it('warns when the directory has no GitHub origin', function()
    util.origin_repository = function(callback)
      callback(nil, nil)
    end

    health.check()

    assert.is_truthy(said():find('warn: No GitHub `origin`', 1, true))
  end)

  -- A resolver that has to run a command answers on the main loop, after the
  -- report is already rendered. The line says so rather than going missing.
  it('reports a check that has not answered yet as pending', function()
    token.resolve = function() end

    health.check()

    assert.is_truthy(said():find('pending', 1, true))
  end)

  it('notifies the answer a pending check arrives with', function()
    local answer
    token.resolve = function(callback)
      answer = callback
    end

    health.check()
    answer('ghp_secret', 'gh')

    assert.is_truthy(notified:find('gh auth token', 1, true))
  end)

  -- The shape the real resolver produces: the first call answers on the main
  -- loop, once the command has run, and every call after it answers in place
  -- from the session cache. Stubbing both halves is what makes the second run
  -- of the report mean anything, since a stub that always answers in place
  -- would report in full even if the module never cached at all.
  it('reports in place on the run after the resolution settled', function()
    local settled = false

    token.resolve = function(callback)
      if settled then
        return callback('ghp_secret', 'command')
      end

      vim.schedule(function()
        settled = true
        callback('ghp_secret', 'command')
      end)
    end

    health.check()

    assert.is_truthy(said():find('GitHub access token: pending', 1, true))

    vim.wait(2000, function()
      return settled
    end)

    reported = {}
    health.check()

    assert.is_truthy(said():find('ok: GitHub access token resolved from', 1, true))
    assert.is_nil(said():find('GitHub access token: pending', 1, true))
  end)
end)
