describe('service.token', function()
  local token = require('agitate.service.token')
  local config = require('agitate.config')

  ---Runs an asynchronous call and waits for its callback.
  ---
  ---Resolution settles on the main loop, so the value is not there when the
  ---call returns even though the stubbed `vim.system` finishes at once.
  local function settled(fn)
    local result = nil

    fn(function(...)
      result = { ... }
    end)

    vim.wait(2000, function()
      return result ~= nil
    end)

    -- Said out loud rather than returned as nothing. A resolution that never
    -- answers would otherwise surface as a comparison against nil somewhere
    -- further down, which says nothing about what actually went wrong.
    assert.is_truthy(result, 'the callback never fired within 2000ms')

    return unpack(result)
  end

  describe('_argv', function()
    it('takes a table command as the argument vector it is', function()
      assert.are.same({ 'pass', 'show', 'gh' }, token._argv({ 'pass', 'show', 'gh' }))
    end)

    it('runs a string command through a shell, so a pipeline works', function()
      assert.are.same({ 'sh', '-c', 'pass show gh | head -1' }, token._argv('pass show gh | head -1'))
    end)
  end)

  describe('resolve', function()
    local original_system, original_executable, original_options
    local spawned, spawned_opts, on_exit, hold

    before_each(function()
      original_system, original_executable = vim.system, vim.fn.executable
      spawned, spawned_opts, on_exit, hold = {}, {}, nil, false

      vim.fn.executable = function()
        return 1
      end

      vim.system = function(argv, opts, callback)
        spawned[#spawned + 1] = argv
        spawned_opts[#spawned_opts + 1] = opts
        on_exit = callback

        if not hold then
          callback({ code = 0, stdout = 'ghp_fromcommand\n', stderr = '' })
        end

        return { kill = function() end }
      end

      token.invalidate()
      original_options = config.options
      config.options = vim.tbl_deep_extend('force', {}, original_options)
      config.options.github_access_token, config.options.github_access_token_cmd, config.options.github_username = nil, nil, nil
    end)

    after_each(function()
      vim.system, vim.fn.executable = original_system, original_executable
      config.options = original_options
      token.invalidate()
    end)

    it('prefers an explicit token in the config', function()
      config.options.github_access_token = 'ghp_fromconfig'

      local value, source = settled(function(done)
        token.resolve(done)
      end)

      assert.are.equal('ghp_fromconfig', value)
      assert.are.equal('config', source)
      assert.are.equal(0, #spawned)
    end)

    it('runs the configured command and trims its output', function()
      config.options.github_access_token_cmd = { 'pass', 'show', 'gh' }

      local value, source = settled(function(done)
        token.resolve(done)
      end)

      assert.are.equal('ghp_fromcommand', value)
      assert.are.equal('command', source)
      assert.are.same({ 'pass', 'show', 'gh' }, spawned[1])
    end)

    it('falls through to gh when the command exits non zero', function()
      config.options.github_access_token_cmd = { 'pass', 'show', 'gh' }

      vim.system = function(argv, _, callback)
        spawned[#spawned + 1] = argv
        callback(argv[1] == 'pass' and { code = 1, stdout = '', stderr = 'no such entry' } or { code = 0, stdout = 'ghp_fromgh\n', stderr = '' })
        return { kill = function() end }
      end

      local value, source = settled(function(done)
        token.resolve(done)
      end)

      assert.are.equal('ghp_fromgh', value)
      assert.are.equal('gh', source)
      assert.are.same({ 'gh', 'auth', 'token' }, spawned[2])
    end)

    it('falls through to gh when the command prints nothing', function()
      config.options.github_access_token_cmd = { 'pass', 'show', 'gh' }

      vim.system = function(argv, _, callback)
        spawned[#spawned + 1] = argv
        callback(argv[1] == 'pass' and { code = 0, stdout = '\n', stderr = '' } or { code = 0, stdout = 'ghp_fromgh', stderr = '' })
        return { kill = function() end }
      end

      local value, source = settled(function(done)
        token.resolve(done)
      end)

      assert.are.equal('ghp_fromgh', value)
      assert.are.equal('gh', source)
    end)

    it('resolves to nothing when gh is not on PATH', function()
      vim.fn.executable = function()
        return 0
      end

      local settled_at_all = false
      local value, source = settled(function(done)
        token.resolve(function(resolved, from)
          settled_at_all = true
          done(resolved, from)
        end)
      end)

      assert.is_true(settled_at_all)
      assert.is_nil(value)
      assert.is_nil(source)
      assert.are.equal(0, #spawned)
    end)

    it('caches the resolved token for the session', function()
      settled(function(done)
        token.resolve(done)
      end)
      settled(function(done)
        token.resolve(done)
      end)

      assert.are.equal(1, #spawned)
    end)

    it('caches the absence of a token, so a password manager is not asked twice', function()
      vim.fn.executable = function()
        return 0
      end

      settled(function(done)
        token.resolve(done)
      end)
      config.options.github_access_token = 'ghp_late'

      local value = settled(function(done)
        token.resolve(done)
      end)

      assert.is_nil(value)
    end)

    it('runs the command once when two resolutions race, and answers both', function()
      hold = true

      local answers = {}
      token.resolve(function(resolved)
        answers[#answers + 1] = resolved
      end)
      token.resolve(function(resolved)
        answers[#answers + 1] = resolved
      end)

      assert.are.equal(1, #spawned)

      on_exit({ code = 0, stdout = 'ghp_raced\n', stderr = '' })

      vim.wait(2000, function()
        return #answers == 2
      end)

      assert.are.same({ 'ghp_raced', 'ghp_raced' }, answers)
    end)

    -- A report that is already rendering can only use an answer it receives
    -- while it renders. Deferring one that is already in hand would have every
    -- run of `:checkhealth` show the line as pending, however warm the cache.
    it('answers a resolution it already has in place', function()
      settled(function(done)
        token.resolve(done)
      end)

      local value
      token.resolve(function(resolved)
        value = resolved
      end)

      assert.are.equal('ghp_fromcommand', value)
    end)

    it('re-resolves after invalidate', function()
      settled(function(done)
        token.resolve(done)
      end)
      token.invalidate()
      settled(function(done)
        token.resolve(done)
      end)

      assert.are.equal(2, #spawned)
    end)

    -- `pass show <entry>` prints the secret on line one and metadata below it.
    -- Carrying the whole blob through builds an Authorization header out of the
    -- token and the metadata glued together, which 401s on every request.
    it('takes the first line of a command that prints more than the token', function()
      config.options.github_access_token_cmd = { 'pass', 'show', 'gh' }

      vim.system = function(argv, _, callback)
        spawned[#spawned + 1] = argv
        callback({ code = 0, stdout = 'ghp_fromcommand\nlogin: octocat\nurl: github.com\n', stderr = '' })
        return { kill = function() end }
      end

      local value, source = settled(function(done)
        token.resolve(done)
      end)

      assert.are.equal('ghp_fromcommand', value)
      assert.are.equal('command', source)
    end)

    -- A command that waits on a prompt nobody answers would otherwise hold
    -- every GitHub command in the session behind it until the editor restarts.
    it('bounds the command with a timeout', function()
      config.options.github_access_token_cmd = { 'pass', 'show', 'gh' }

      settled(function(done)
        token.resolve(done)
      end)

      assert.are.equal(10000, spawned_opts[1].timeout)
    end)

    -- A killed process arrives with `code = 0` and the signal carrying the
    -- reason, so whatever it had printed by then is a fragment of a token.
    it('ignores the output of a command the timeout killed', function()
      config.options.github_access_token_cmd = { 'pass', 'show', 'gh' }

      vim.system = function(argv, _, callback)
        spawned[#spawned + 1] = argv
        callback(argv[1] == 'pass' and { code = 0, signal = 15, stdout = 'ghp_par', stderr = '' } or { code = 0, stdout = 'ghp_fromgh\n', stderr = '' })
        return { kill = function() end }
      end

      local value, source = settled(function(done)
        token.resolve(done)
      end)

      assert.are.equal('ghp_fromgh', value)
      assert.are.equal('gh', source)
    end)

    -- A clone asks what the session already knows before it asks anything
    -- else, because a cached answer costs nothing and a command can prompt.
    it('reports a cached token without running anything', function()
      assert.is_nil(token.cached())

      settled(function(done)
        token.resolve(done)
      end)

      assert.are.equal('ghp_fromcommand', token.cached())
      assert.are.equal(1, #spawned)

      token.invalidate()

      assert.is_nil(token.cached())
    end)

    -- The configured command is the only source that can stop and ask the user
    -- for something, so a caller that must not prompt skips it and no other.
    it('skips the configured command when asked to stay quiet', function()
      config.options.github_access_token_cmd = { 'pass', 'show', 'gh' }

      vim.system = function(argv, _, callback)
        spawned[#spawned + 1] = argv
        callback({ code = 0, stdout = 'ghp_fromgh\n', stderr = '' })
        return { kill = function() end }
      end

      local value, source = settled(function(done)
        token.resolve(done, { quiet = true })
      end)

      assert.are.equal('ghp_fromgh', value)
      assert.are.equal('gh', source)
      assert.are.same({ { 'gh', 'auth', 'token' } }, spawned)
    end)

    -- Caching it would make `gh` the session's token for every later caller,
    -- including the ones that would have run the configured command and got a
    -- different account's credential.
    it('does not cache a token the quiet path read from gh', function()
      config.options.github_access_token_cmd = { 'pass', 'show', 'gh' }

      settled(function(done)
        token.resolve(done, { quiet = true })
      end)

      assert.is_nil(token.cached())

      local value, source = settled(function(done)
        token.resolve(done)
      end)

      assert.are.equal('ghp_fromcommand', value)
      assert.are.equal('command', source)
    end)

    it('caches an explicit token the quiet path read from the config', function()
      config.options.github_access_token = 'ghp_fromconfig'

      local value, source = settled(function(done)
        token.resolve(done, { quiet = true })
      end)

      assert.are.equal('ghp_fromconfig', value)
      assert.are.equal('config', source)
      assert.are.equal('ghp_fromconfig', token.cached())
    end)

    it('leaves the cache alone when the quiet path finds nothing', function()
      config.options.github_access_token_cmd = { 'pass', 'show', 'gh' }

      vim.system = function(argv, _, callback)
        spawned[#spawned + 1] = argv
        callback({ code = 1, stdout = '', stderr = 'not logged in' })
        return { kill = function() end }
      end

      local value = settled(function(done)
        token.resolve(done, { quiet = true })
      end)

      assert.is_nil(value)
      assert.is_nil(token.cached())
    end)

    -- `:AgitateTokenReload` run while the first resolution is still prompting
    -- must not re-cache the value that drop was meant to throw away.
    it('starts fresh work for a caller that arrives after an invalidate mid flight', function()
      hold = true
      config.options.github_access_token_cmd = { 'pass', 'show', 'gh' }

      local before = {}
      token.resolve(function(resolved)
        before[#before + 1] = resolved
      end)

      local stale_exit = on_exit
      token.invalidate()

      local after = {}
      token.resolve(function(resolved)
        after[#after + 1] = resolved
      end)

      assert.are.equal(2, #spawned)

      stale_exit({ code = 0, stdout = 'ghp_stale\n', stderr = '' })
      vim.wait(2000, function()
        return #before == 1
      end)

      on_exit({ code = 0, stdout = 'ghp_fresh\n', stderr = '' })
      vim.wait(2000, function()
        return #after == 1
      end)

      -- The caller from before the drop is still answered: it asked first.
      assert.are.same({ 'ghp_stale' }, before)
      assert.are.same({ 'ghp_fresh' }, after)
      assert.are.equal('ghp_fresh', (settled(function(done)
        token.resolve(done)
      end)))
    end)
  end)

  describe('username', function()
    local original_system, original_executable, original_options
    local spawned

    before_each(function()
      original_system, original_executable = vim.system, vim.fn.executable
      spawned = {}

      vim.fn.executable = function()
        return 1
      end

      vim.system = function(argv, _, callback)
        spawned[#spawned + 1] = argv
        callback({ code = 0, stdout = 'octocat\n', stderr = '' })
        return { kill = function() end }
      end

      token.invalidate()
      original_options = config.options
      config.options = vim.tbl_deep_extend('force', {}, original_options)
      config.options.github_username = nil
    end)

    after_each(function()
      vim.system, vim.fn.executable = original_system, original_executable
      config.options = original_options
      token.invalidate()
    end)

    it('prefers the configured username', function()
      config.options.github_username = 'configured'

      local value, source = settled(function(done)
        token.username(done)
      end)

      assert.are.equal('configured', value)
      assert.are.equal('config', source)
      assert.are.equal(0, #spawned)
    end)

    it('reads the login from gh when the config has none', function()
      local value, source = settled(function(done)
        token.username(done)
      end)

      assert.are.equal('octocat', value)
      assert.are.equal('gh', source)
      assert.are.same({ 'gh', 'api', 'user', '--jq', '.login' }, spawned[1])
    end)

    it('caches the login for the session', function()
      settled(function(done)
        token.username(done)
      end)
      settled(function(done)
        token.username(done)
      end)

      assert.are.equal(1, #spawned)
    end)
  end)
end)

describe('core.token', function()
  local core = require('agitate.core.token')
  local token = require('agitate.service.token')
  local original_resolve, original_invalidate, original_notify
  local invalidations, notified

  before_each(function()
    original_resolve, original_invalidate, original_notify = token.resolve, token.invalidate, vim.notify
    invalidations, notified = 0, ''

    token.invalidate = function()
      invalidations = invalidations + 1
    end

    token.resolve = function(callback)
      callback('ghp_secret', 'command')
    end

    vim.notify = function(message)
      notified = notified .. tostring(message)
    end
  end)

  after_each(function()
    token.resolve, token.invalidate, vim.notify = original_resolve, original_invalidate, original_notify
  end)

  it('drops the cache before resolving again', function()
    core.Reload()

    assert.are.equal(1, invalidations)
  end)

  it('reports which source answered', function()
    core.Reload()

    assert.is_truthy(notified:find('github_access_token_cmd', 1, true))
  end)

  -- The whole point of resolving from a command is that the credential is
  -- never written down, and printing it to the message area writes it to
  -- `:messages`, where it stays for the rest of the session.
  it('never prints the token itself', function()
    core.Reload()

    assert.is_nil(notified:find('ghp_secret', 1, true))
  end)

  it('says so when nothing answered', function()
    token.resolve = function(callback)
      callback(nil, nil)
    end

    core.Reload()

    assert.is_truthy(notified:find('No GitHub access token', 1, true))
  end)
end)
