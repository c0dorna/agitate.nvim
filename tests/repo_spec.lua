describe('core.repo clone', function()
  local core = require('agitate.core.repo')
  local util = require('agitate.util')
  local token = require('agitate.service.token')
  local operations = require('agitate.operations')
  local original = {}
  local runs, options_of, notified, cancelled, deleted, existing

  before_each(function()
    original = {
      async = util.git_async,
      resolve = token.resolve,
      notify = vim.notify,
      delete = vim.fn.delete,
      isdirectory = vim.fn.isdirectory,
      getcwd = vim.fn.getcwd,
      options = require('agitate.config').options,
    }

    require('agitate').setup({ github_username = 'acme' })

    runs, options_of, notified, cancelled, deleted, existing = {}, {}, '', false, {}, {}

    vim.notify = function(message)
      notified = notified .. tostring(message)
    end

    vim.fn.getcwd = function()
      return '/tmp/work'
    end

    vim.fn.isdirectory = function(path)
      return existing[path] and 1 or 0
    end

    vim.fn.delete = function(path, flags)
      deleted[#deleted + 1] = { path = path, flags = flags }

      return 0
    end

    token.resolve = function(callback)
      callback('ghp_secret', 'command')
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
    vim.fn.delete, vim.fn.isdirectory, vim.fn.getcwd = original.delete, original.isdirectory, original.getcwd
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

  it('refuses a destination that is already there', function()
    existing['/tmp/work/agitate'] = true

    core.Clone({ 'octocat/agitate' })

    assert.are.equal(0, #runs)
    assert.is_truthy(notified:find('already exists', 1, true))
  end)

  it('refuses without a repository to clone', function()
    core.Clone({})

    assert.are.equal(0, #runs)
    assert.is_truthy(notified:find('no repository', 1, true))
  end)

  describe('cancelling', function()
    it('removes the half written clone and records the removal', function()
      cancelled = true

      core.Clone({ 'octocat/agitate' })

      assert.are.same({ { path = '/tmp/work/agitate', flags = 'rf' } }, deleted)

      local records = operations.list(nil)
      local found = false

      for _, record in ipairs(records) do
        if record.label:find('/tmp/work/agitate', 1, true) and record.kind == 'clean' then
          found = true
        end
      end

      assert.is_true(found)
    end)

    -- An empty directory the user made themselves is a directory git cloned
    -- into, not one it created, so removing it would delete their work.
    it('leaves a destination that was already there alone', function()
      cancelled = true
      existing['/tmp/work/agitate'] = nil

      core.Clone({ 'octocat/agitate', 'mine' })
      deleted = {}

      existing['/tmp/work/mine'] = true
      core.Clone({ 'octocat/agitate', 'mine' })

      assert.are.same({}, deleted)
    end)
  end)
end)
