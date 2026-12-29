describe('core.repo clone', function()
  local core = require('agitate.core.repo')
  local util = require('agitate.util')
  local token = require('agitate.service.token')
  local github = require('agitate.service.github')
  local operations = require('agitate.operations')
  local original = {}
  local runs, options_of, notified, cancelled, deleted, existing
  local lookups, quiet_asks, full_asks, cached_token, visibility, invalidations, contents

  before_each(function()
    original = {
      async = util.git_async,
      resolve = token.resolve,
      username = token.username,
      cached = token.cached,
      invalidate = token.invalidate,
      is_public = github.is_public,
      notify = vim.notify,
      delete = vim.fn.delete,
      isdirectory = vim.fn.isdirectory,
      readdir = vim.fn.readdir,
      getcwd = vim.fn.getcwd,
      options = require('agitate.config').options,
    }

    require('agitate').setup({ github_username = 'acme' })

    runs, options_of, notified, cancelled, deleted, existing = {}, {}, '', false, {}, {}
    lookups, quiet_asks, full_asks, cached_token, visibility, invalidations, contents = {}, 0, 0, nil, { known = true, public = false }, 0, {}

    -- The working directory exists, which is what stops the walk looking for
    -- the directories a clone has to create.
    existing['/tmp/work'] = true

    token.cached = function()
      return cached_token
    end

    github.is_public = function(owner, repository, callback)
      lookups[#lookups + 1] = owner .. '/' .. repository

      callback(visibility.known, visibility.public)
    end

    vim.notify = function(message)
      notified = notified .. tostring(message)
    end

    vim.fn.getcwd = function()
      return '/tmp/work'
    end

    vim.fn.isdirectory = function(path)
      return existing[path] and 1 or 0
    end

    vim.fn.readdir = function(path)
      return contents[path] or {}
    end

    -- Answers the way `vim.fn.delete` really does: 0 for a path it removed,
    -- -1 for one that is not there. A stub that always answered 0 read "git
    -- already cleaned up after itself" as a removal that worked.
    vim.fn.delete = function(path, flags)
      deleted[#deleted + 1] = { path = path, flags = flags }

      if not existing[path] then
        return -1
      end

      existing[path] = nil

      return 0
    end

    token.resolve = function(callback, opts)
      if opts ~= nil and opts.quiet then
        quiet_asks = quiet_asks + 1
      else
        full_asks = full_asks + 1
      end

      callback('ghp_secret', 'command')
    end

    token.invalidate = function()
      invalidations = invalidations + 1
    end

    util.git_async = function(argv, opts, callback)
      runs[#runs + 1] = argv
      options_of[argv[1]] = opts

      callback({}, not cancelled, cancelled)

      return 1
    end
  end)

  after_each(function()
    util.git_async, token.resolve, vim.notify = original.async, original.resolve, original.notify
    token.username, token.cached, github.is_public = original.username, original.cached, original.is_public
    token.invalidate = original.invalidate
    vim.fn.delete, vim.fn.isdirectory, vim.fn.getcwd = original.delete, original.isdirectory, original.getcwd
    vim.fn.readdir = original.readdir
    require('agitate.config').options = original.options
  end)

  describe('_clone_target', function()
    it('reads an owner and a repository from a qualified name', function()
      local owner, repository = core._clone_target('octocat/agitate', 'acme')

      assert.are.equal('octocat', owner)
      assert.are.equal('agitate', repository)
    end)

    it('falls back to the given account for a bare name', function()
      local owner, repository = core._clone_target('agitate', 'acme')

      assert.are.equal('acme', owner)
      assert.are.equal('agitate', repository)
    end)

    it('reports nothing for a name it cannot read', function()
      assert.is_nil(core._clone_target('acme/agitate/extra', 'acme'))
      assert.is_nil(core._clone_target('', 'acme'))
    end)
  end)

  it('clones into the repository name under the working directory', function()
    core.Clone({ 'octocat/agitate' })

    assert.are.same({ 'clone', 'https://github.com/octocat/agitate.git', '/tmp/work/agitate' }, runs[1])
  end)

  it('clones into a destination given as the second argument', function()
    core.Clone({ 'octocat/agitate', 'elsewhere' })

    assert.are.equal('/tmp/work/elsewhere', runs[1][3])
  end)

  it('uses the protocol configured for a new remote', function()
    require('agitate').setup({ github_username = 'acme', repo = { init = { remote_protocol = 'ssh' } } })

    core.Clone({ 'octocat/agitate' })

    assert.are.equal('git@github.com:octocat/agitate.git', runs[1][2])
  end)

  it('reports progress and registers the clone', function()
    core.Clone({ 'octocat/agitate' })

    assert.is_true(options_of.clone.progress)
    assert.are.equal('/tmp/work/agitate', options_of.clone.target)
  end)

  -- Under `vim.system` there is no terminal for git to ask on, so a private
  -- clone would otherwise wait forever for input that can never arrive.
  it('never lets git prompt for credentials', function()
    core.Clone({ 'octocat/agitate' })

    assert.are.equal('0', options_of.clone.env.GIT_TERMINAL_PROMPT)
  end)

  -- The environment is readable only by this user, unlike the process table.
  it('passes the token through the environment, never through the arguments', function()
    core.Clone({ 'octocat/agitate' })

    assert.are.equal('ghp_secret', options_of.clone.env.AGITATE_TOKEN)
    assert.is_nil(table.concat(runs[1], ' '):find('ghp_secret', 1, true))
  end)

  -- An unscoped helper answers for whatever host git ends up talking to, a
  -- redirect included, so the token is offered only to GitHub over https.
  it('offers the credential to github over https and nowhere else', function()
    core.Clone({ 'octocat/agitate' })

    assert.are.equal('credential.https://github.com.helper', options_of.clone.env.GIT_CONFIG_KEY_1)
    assert.is_truthy(options_of.clone.env.GIT_CONFIG_VALUE_1:find('AGITATE_TOKEN', 1, true))
  end)

  -- A helper the user already configured would otherwise answer first, and
  -- this clone is meant to use the credential Agitate resolved.
  it('clears inherited helpers for the clone', function()
    core.Clone({ 'octocat/agitate' })

    assert.are.equal('credential.helper', options_of.clone.env.GIT_CONFIG_KEY_0)
    assert.are.equal('', options_of.clone.env.GIT_CONFIG_VALUE_0)
    assert.are.equal('2', options_of.clone.env.GIT_CONFIG_COUNT)
  end)

  -- ssh authenticates with keys, so there is nothing for a credential helper
  -- to answer and no reason for the token to be in the environment at all.
  it('sends no credential at all over ssh', function()
    require('agitate').setup({ github_username = 'acme', repo = { init = { remote_protocol = 'ssh' } } })

    core.Clone({ 'octocat/agitate' })

    assert.is_nil(options_of.clone.env.AGITATE_TOKEN)
    assert.is_nil(options_of.clone.env.GIT_CONFIG_COUNT)
    assert.are.equal('0', options_of.clone.env.GIT_TERMINAL_PROMPT)
  end)

  -- What plain `git clone` does: an empty directory is somewhere to clone
  -- into, and refusing it made the user move a directory they had just made.
  it('clones into an empty directory that is already there', function()
    existing['/tmp/work/agitate'] = true

    core.Clone({ 'octocat/agitate' })

    assert.are.equal(1, #runs)
  end)

  it('refuses a destination that already holds something', function()
    existing['/tmp/work/agitate'] = true
    contents['/tmp/work/agitate'] = { 'README.md' }

    core.Clone({ 'octocat/agitate' })

    assert.are.equal(0, #runs)
    assert.is_truthy(notified:find('not empty', 1, true))
  end)

  it('refuses without a repository to clone', function()
    core.Clone({})

    assert.are.equal(0, #runs)
    assert.is_truthy(notified:find('no repository', 1, true))
  end)

  -- A path is what the flag invites, and joining one onto the working
  -- directory cloned into `/tmp/work/~/src/agitate` or `/tmp/work//home/...`.
  it('takes a destination that is already a path for the path it is', function()
    core.Clone({ 'octocat/agitate', '/elsewhere/agitate' })

    assert.are.equal('/elsewhere/agitate', runs[1][3])
  end)

  it('expands a destination written from the home directory', function()
    core.Clone({ 'octocat/agitate', '~/src/agitate' })

    assert.are.equal(vim.fn.expand('~') .. '/src/agitate', runs[1][3])
  end)

  -- `Create` and `Init` both resolve the login when the option is unset, and
  -- the bare name is the form that needs it most.
  it('resolves the account for a bare name from gh', function()
    require('agitate').setup({})
    token.username = function(callback)
      callback('octocat', 'gh')
    end

    core.Clone({ 'agitate' })

    token.username = original.username

    assert.are.equal('https://github.com/octocat/agitate.git', runs[1][2])
  end)

  -- A session that has already resolved a token pays nothing to use it, and
  -- a private repository would need it anyway.
  it('uses a token the session already has, without any lookup', function()
    cached_token = 'ghp_cached'

    core.Clone({ 'octocat/agitate' })

    assert.are.same({}, lookups)
    assert.are.equal(0, quiet_asks)
    assert.are.equal('ghp_cached', options_of.clone.env.AGITATE_TOKEN)
  end)

  -- The whole point: cloning something anyone can read must never stop to ask
  -- a password manager for a credential git will not use.
  it('clones a public repository with no credential and no resolution', function()
    visibility = { known = true, public = true }

    core.Clone({ 'octocat/agitate' })

    assert.are.same({ 'octocat/agitate' }, lookups)
    assert.are.equal(0, quiet_asks)
    assert.are.equal(0, full_asks)
    assert.is_nil(options_of.clone.env.AGITATE_TOKEN)
    assert.is_nil(options_of.clone.env.GIT_CONFIG_COUNT)
  end)

  it('resolves quietly for a repository that is not public', function()
    core.Clone({ 'octocat/agitate' })

    assert.are.same({ 'octocat/agitate' }, lookups)
    assert.are.equal(1, quiet_asks)
    assert.are.equal('ghp_secret', options_of.clone.env.AGITATE_TOKEN)
  end)

  -- A rate limited lookup says nothing about the repository, so the clone
  -- takes the credential it can get without asking and goes ahead.
  it('resolves quietly when the lookup could not answer', function()
    visibility = { known = false, public = false }

    core.Clone({ 'octocat/agitate' })

    assert.are.equal(1, quiet_asks)
    assert.are.equal('ghp_secret', options_of.clone.env.AGITATE_TOKEN)
  end)

  -- The owner's rule: get it without asking if that is possible, and ask when
  -- it is not. A repository that needs a credential and a session that has
  -- none to offer quietly is exactly the case where asking is justified.
  it('asks the configured command when nothing quiet answered', function()
    token.resolve = function(callback, opts)
      if opts ~= nil and opts.quiet then
        quiet_asks = quiet_asks + 1

        return callback(nil, nil)
      end

      full_asks = full_asks + 1

      callback('ghp_fromcommand', 'command')
    end

    core.Clone({ 'octocat/agitate' })

    assert.are.equal(1, quiet_asks)
    assert.are.equal(1, full_asks)
    assert.are.equal('ghp_fromcommand', options_of.clone.env.AGITATE_TOKEN)
  end)

  -- A credential that did not open the repository is not the session's answer
  -- any more, the way the transport treats a 401.
  it('drops the session token when the clone could not authenticate', function()
    cached_token = 'ghp_stale'

    util.git_async = function(argv, opts, callback)
      runs[#runs + 1] = argv
      options_of[argv[1]] = opts

      callback({ "fatal: Authentication failed for 'https://github.com/octocat/agitate.git/'" }, false, false)

      return 1
    end

    core.Clone({ 'octocat/agitate' })

    assert.are.equal(1, invalidations)
  end)

  -- The repository may genuinely not be there, and the credential may be
  -- perfectly good. Dropping it would re-prompt for nothing.
  it('keeps the session token when git only said the repository was not found', function()
    cached_token = 'ghp_fine'

    util.git_async = function(argv, opts, callback)
      runs[#runs + 1] = argv
      options_of[argv[1]] = opts

      callback({ 'remote: Repository not found.' }, false, false)

      return 1
    end

    core.Clone({ 'octocat/agitate' })

    assert.are.equal(0, invalidations)
  end)

  -- ssh authenticates with keys. There is nothing to look up and nothing to
  -- resolve, so neither should happen.
  it('asks nothing at all over ssh', function()
    require('agitate').setup({ github_username = 'acme', repo = { init = { remote_protocol = 'ssh' } } })

    core.Clone({ 'octocat/agitate' })

    assert.are.same({}, lookups)
    assert.are.equal(0, quiet_asks)
    assert.are.equal(1, #runs)
  end)

  it('keeps the command that started it, so the operation can be retried', function()
    core.Clone({ 'octocat/agitate', 'elsewhere' })

    local clone = nil

    for _, record in ipairs(operations.list(nil)) do
      if record.label == 'clone octocat/agitate' then
        clone = record
      end
    end

    assert.is_not_nil(clone)
    assert.is_true(clone.retryable)
    assert.are.equal('AgitateRepoClone', clone.inputs.command)

    -- The name is only useful if it is a command. A typo here would otherwise
    -- pass every test and fail the one time a user pressed `r`.
    assert.is_true(vim.fn.exists(':' .. clone.inputs.command) > 0)
    assert.are.same({ '-r', 'octocat/agitate', '-d', '/tmp/work/elsewhere' }, clone.inputs.args)
  end)

  -- git reports this in its own words and the user can act on it, which a
  -- generic "could not clone" does not tell them.
  it('names authentication when that is what the clone failed on', function()
    util.git_async = function(argv, opts, callback)
      runs[#runs + 1] = argv
      options_of[argv[1]] = opts

      callback({ 'remote: Repository not found.', "fatal: Authentication failed for 'https://github.com/octocat/agitate.git/'" }, false, false)

      return 1
    end

    core.Clone({ 'octocat/agitate' })

    assert.is_truthy(notified:find('credential', 1, true))
    assert.is_truthy(notified:find('r` in `:AgitateOpList', 1, true))
  end)

  -- The common case. A public clone needs no credential, and offering one
  -- that does not exist would set a helper with an empty token in it.
  it('sets no credential configuration when no token resolved', function()
    token.resolve = function(callback)
      callback(nil, nil)
    end

    core.Clone({ 'octocat/agitate' })

    assert.is_nil(options_of.clone.env.AGITATE_TOKEN)
    assert.is_nil(options_of.clone.env.GIT_CONFIG_COUNT)
    assert.are.equal('0', options_of.clone.env.GIT_TERMINAL_PROMPT)
  end)

  -- Resolution can sit for seconds on a locked password manager. The
  -- transport registers before it resolves for the same reason: an operation
  -- nobody can see is an operation nobody can stop.
  it('registers the clone before the token resolves', function()
    local answer
    token.resolve = function(callback)
      answer = callback
    end

    core.Clone({ 'octocat/agitate' })

    local pending = nil

    for _, record in ipairs(operations.list(nil)) do
      if record.label:find('octocat/agitate', 1, true) and record.kind == 'git' then
        pending = record
      end
    end

    assert.is_not_nil(pending)
    assert.are.equal(0, #runs)

    answer('ghp_secret', 'command')

    assert.are.equal(1, #runs)
  end)

  it('starts no clone when the operation was cancelled while the token resolved', function()
    local answer
    token.resolve = function(callback)
      answer = callback
    end

    core.Clone({ 'octocat/agitate' })

    for _, record in ipairs(operations.list(nil)) do
      if record.label:find('octocat/agitate', 1, true) and record.kind == 'git' then
        operations.cancel(record.id)
      end
    end

    answer('ghp_secret', 'command')

    assert.are.equal(0, #runs)
    assert.are.same({}, deleted)
  end)

  describe('cancelling', function()
    ---Cancels the clone, leaving the destination on disk or not.
    ---@param survives boolean Whether git left its partial clone behind
    local function cancel_clone(survives)
      cancelled = true

      util.git_async = function(argv, opts, callback)
        runs[#runs + 1] = argv
        options_of[argv[1]] = opts

        if survives then
          existing[opts.target] = true
        end

        callback({}, false, true)

        return 1
      end

      core.Clone({ 'octocat/agitate' })
    end

    -- The `SIGKILL` case. git removes its own partial clone when it is asked
    -- to stop politely, so a directory still there is one nothing cleaned up.
    it('removes a half written clone that outlived the cancel', function()
      cancel_clone(true)

      assert.are.same({ { path = '/tmp/work/agitate', flags = 'rf' } }, deleted)

      local found = false

      for _, record in ipairs(operations.list(nil)) do
        if record.label:find('/tmp/work/agitate', 1, true) and record.kind == 'clean' then
          found = true
        end
      end

      assert.is_true(found)
    end)

    -- git creates every directory on the way to the destination, so a cancel
    -- that leaves anything behind leaves the whole chain of them, not the one
    -- the clone was named after.
    it('removes the directories the clone had to create, not only the last', function()
      cancelled = true

      -- git made the whole chain and, asked to stop, removed the clone it had
      -- created at the end of it. The directories leading there are what is
      -- left, and nothing but this command put them there.
      util.git_async = function(argv, opts, callback)
        runs[#runs + 1] = argv
        options_of[argv[1]] = opts

        existing['/tmp/work/nested'] = true
        existing['/tmp/work/nested/deeper'] = true

        callback({}, false, true)

        return 1
      end

      core.Clone({ 'octocat/agitate', 'nested/deeper/agitate' })

      assert.are.same({ { path = '/tmp/work/nested', flags = 'rf' } }, deleted)
    end)

    -- The directory was the user's, and it was empty when the clone started,
    -- so everything in it now came from the clone. Removing the directory
    -- would take something the user made; leaving the contents would leave
    -- half a repository in it.
    it('empties a destination it found, rather than removing it', function()
      cancelled = true
      existing['/tmp/work/agitate'] = true

      util.git_async = function(argv, opts, callback)
        runs[#runs + 1] = argv
        options_of[argv[1]] = opts

        contents['/tmp/work/agitate'] = { '.git', 'README.md' }
        existing['/tmp/work/agitate/.git'] = true
        existing['/tmp/work/agitate/README.md'] = true

        callback({}, false, true)

        return 1
      end

      core.Clone({ 'octocat/agitate' })

      assert.are.same({
        { path = '/tmp/work/agitate/.git', flags = 'rf' },
        { path = '/tmp/work/agitate/README.md', flags = 'rf' },
      }, deleted)
      assert.is_truthy(notified:find('was here before', 1, true))
    end)

    it('says nothing was left behind in a destination git emptied itself', function()
      cancelled = true
      existing['/tmp/work/agitate'] = true

      core.Clone({ 'octocat/agitate' })

      assert.are.same({}, deleted)
      assert.is_truthy(notified:find('Cancelled', 1, true))
      assert.is_nil(notified:find('There was an error', 1, true))
    end)

    -- The ordinary case: `SIGTERM` first, and git removes the directory it
    -- created before it exits. Deleting nothing is the whole job, so reporting
    -- a failure for it told the user to clean up something already gone.
    it('reports a cancel git cleaned up after, without an error', function()
      -- Records outlive a test, so only the ones this cancel added count.
      local before = {}

      for _, record in ipairs(operations.list(nil)) do
        before[record.id] = true
      end

      cancel_clone(false)

      assert.are.same({}, deleted)
      assert.is_truthy(notified:find('Cancelled', 1, true))
      assert.is_nil(notified:find('could not be removed', 1, true))
      assert.is_nil(notified:find('There was an error', 1, true))

      for _, record in ipairs(operations.list(nil)) do
        if not before[record.id] then
          assert.are_not.equal('clean', record.kind)
        end
      end
    end)
  end)
end)

describe('core.repo init', function()
  local core = require('agitate.core.repo')
  local util = require('agitate.util')
  local token = require('agitate.service.token')
  local original = {}
  local sequences, written, notified, cwd, login

  before_each(function()
    original = {
      sequence = util.git_sequence,
      username = token.username,
      notify = vim.notify,
      writefile = vim.fn.writefile,
      getcwd = vim.fn.getcwd,
      options = require('agitate.config').options,
    }

    require('agitate').setup({})

    sequences, written, notified, cwd, login = {}, {}, '', '/tmp/first', nil

    vim.notify = function(message)
      notified = notified .. tostring(message)
    end

    vim.fn.getcwd = function()
      return cwd
    end

    vim.fn.writefile = function(lines, path)
      written[#written + 1] = { lines = lines, path = path }

      return 0
    end

    token.username = function(callback)
      login = callback
    end

    util.git_sequence = function(steps, opts)
      sequences[#sequences + 1] = { steps = steps, opts = opts }
    end
  end)

  after_each(function()
    util.git_sequence, token.username, vim.notify = original.sequence, original.username, original.notify
    vim.fn.writefile, vim.fn.getcwd = original.writefile, original.getcwd
    require('agitate.config').options = original.options
  end)

  -- The login can take seconds, and the user is free to move in the meantime.
  -- Everything the command does has to happen where it was invoked: the
  -- repository is named after that directory, so initialising a different one
  -- would push the wrong name to the wrong place.
  it('initialises the directory the command was given in, not the one it ends in', function()
    core.Init({})

    assert.are.equal(0, #sequences)

    cwd = '/tmp/second'
    login('octocat', 'gh')

    assert.are.equal('/tmp/first', sequences[1].opts.directory)
    assert.are.equal('/tmp/first/README.md', written[1].path)
    assert.are.same({ '# first' }, written[1].lines)
  end)

  it('names the remote after the account it resolved', function()
    core.Init({})
    login('octocat', 'gh')

    local remote

    for _, step in ipairs(sequences[1].steps) do
      if step[1] == 'remote' then
        remote = step[4]
      end
    end

    assert.are.equal('https://github.com/octocat/first.git', remote)
  end)
end)
