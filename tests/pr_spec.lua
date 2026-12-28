describe('core.pr', function()
  local pr = require('agitate.core.pr')

  describe('plan_merge', function()
    ---A pull request GitHub considers ready to merge.
    local function clean(overrides)
      return vim.tbl_extend('force', {
        state = 'open',
        merged = false,
        mergeable = true,
        mergeable_state = 'clean',
      }, overrides or {})
    end

    it('allows a clean, open, mergeable pull request', function()
      local decision = pr._plan_merge(clean())

      assert.is_true(decision.allowed)
      assert.is_nil(decision.warning)
    end)

    it('refuses one that is already merged', function()
      local decision = pr._plan_merge(clean({ merged = true }))

      assert.is_false(decision.allowed)
      assert.is_truthy(decision.reason:find('already merged', 1, true))
    end)

    it('refuses one that is closed', function()
      local decision = pr._plan_merge(clean({ state = 'closed' }))

      assert.is_false(decision.allowed)
      assert.is_truthy(decision.reason:find('closed', 1, true))
    end)

    it('refuses a conflicting branch and says so', function()
      local decision = pr._plan_merge(clean({ mergeable_state = 'dirty', mergeable = false }))

      assert.is_false(decision.allowed)
      assert.is_truthy(decision.reason:find('conflicts', 1, true))
    end)

    it('refuses when a required review or check is missing', function()
      local decision = pr._plan_merge(clean({ mergeable_state = 'blocked' }))

      assert.is_false(decision.allowed)
      assert.is_truthy(decision.reason:find('required review', 1, true))
    end)

    -- The `draft` boolean is canonical; `mergeable_state` is not guaranteed to
    -- say `draft` for every draft.
    it('refuses a draft reported only by the draft flag', function()
      assert.is_false(pr._plan_merge(clean({ draft = true, mergeable_state = 'clean' })).allowed)
    end)

    it('refuses a draft', function()
      assert.is_false(pr._plan_merge(clean({ mergeable_state = 'draft' })).allowed)
    end)

    it('refuses a branch that is behind its base', function()
      assert.is_false(pr._plan_merge(clean({ mergeable_state = 'behind' })).allowed)
    end)

    it('refuses when GitHub reports it as not mergeable', function()
      local decision = pr._plan_merge(clean({ mergeable = false, mergeable_state = 'unknown' }))

      assert.is_false(decision.allowed)
      assert.is_truthy(decision.reason:find('not mergeable', 1, true))
    end)

    -- GitHub computes `mergeable` asynchronously and returns nil until it is
    -- done. Merging on an unknown is how a surprise conflict gets forced in.
    it('refuses while GitHub is still computing mergeability', function()
      local pull = clean()
      pull.mergeable = nil

      local decision = pr._plan_merge(pull)

      assert.is_false(decision.allowed)
      assert.is_truthy(decision.reason:find('not finished checking', 1, true))
    end)

    -- Failing checks on an otherwise mergeable branch is a judgement call, not
    -- a blocker, so it warns rather than refusing.
    it('allows an unstable pull request but warns about the checks', function()
      local decision = pr._plan_merge(clean({ mergeable_state = 'unstable' }))

      assert.is_true(decision.allowed)
      assert.is_truthy(decision.warning:find('checks', 1, true))
    end)

    it('allows one whose repository has hooks', function()
      assert.is_true(pr._plan_merge(clean({ mergeable_state = 'has_hooks' })).allowed)
    end)
  end)
  describe('qualified head handling', function()
    -- Documents the shape the self merge check has to see through: GitHub
    -- accepts `owner:branch` for a head, so comparing raw strings let
    -- `acme:main` onto `main` through in acme's own repository.
    it('strips an owner prefix naming the same owner', function()
      local owner = 'acme'
      local stripped = ('acme:main'):gsub('^' .. vim.pesc(owner) .. ':', '')

      assert.are.equal('main', stripped)
    end)

    it('leaves a different owner qualified', function()
      local owner = 'acme'
      local stripped = ('octocat:main'):gsub('^' .. vim.pesc(owner) .. ':', '')

      assert.are.equal('octocat:main', stripped)
    end)
  end)
end)

describe('core.pr submission', function()
  local http = require('agitate.service.http')
  local core = require('agitate.core.pr')
  local original_request, original_notify, original_options
  local response_ok

  before_each(function()
    original_request, original_notify = http.request, vim.notify
    original_options = require('agitate.config').options
    require('agitate').setup({ github_username = 'acme', github_access_token = 'token' })

    vim.notify = function() end
    http.request = function(_, callback)
      if response_ok then
        return callback(true, { status = 201, body = { number = 1, html_url = 'https://github.com/acme/agitate/1' }, raw = '{}' })
      end

      callback(false, { message = 'network down' })
    end
  end)

  after_each(function()
    http.request, vim.notify = original_request, original_notify
    require('agitate.config').options = original_options
    vim.cmd('silent! %bwipeout!')
  end)

  for name, open in pairs({
    create = function()
      core.Create({ '-H', 'feature', '-B', 'main', '-u', 'acme', '-r', 'agitate' })
    end,
    comment = function()
      core.Comment({ '-n', '1', '-u', 'acme', '-r', 'agitate' })
    end,
  }) do
    it('keeps the text of a ' .. name .. ' until GitHub accepts it', function()
      open()
      local buffer = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(buffer, 0, -1, false, { 'Title', '', 'Body' })

      response_ok = false
      vim.cmd('write')
      assert.are.same({ 'Title', '', 'Body' }, vim.api.nvim_buf_get_lines(buffer, 0, -1, false))

      response_ok = true
      vim.cmd('write')
      assert.is_false(vim.api.nvim_buf_is_valid(buffer))
    end)
  end
end)

describe('core.pr state', function()
  local http = require('agitate.service.http')
  local core = require('agitate.core.pr')
  local original_request, original_notify, original_options
  local captured, notified, response

  before_each(function()
    original_request, original_notify = http.request, vim.notify
    original_options = require('agitate.config').options
    require('agitate').setup({ github_username = 'acme', github_access_token = 'token' })

    captured, notified = nil, ''
    response = { status = 200, body = { number = 7, state = 'closed' }, raw = '{}' }

    vim.notify = function(message)
      notified = notified .. tostring(message)
    end

    http.request = function(request, callback)
      captured = request
      callback(true, response)
    end
  end)

  after_each(function()
    http.request, vim.notify = original_request, original_notify
    require('agitate.config').options = original_options
  end)

  it('closes a pull request through the pulls endpoint', function()
    core.Close({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.are.equal('PATCH', captured.method)
    assert.is_truthy(captured.url:find('repos/acme/agitate/pulls/7', 1, true))
    assert.are.same({ state = 'closed' }, captured.body)
  end)

  it("reports GitHub's reason when a merged pull request cannot be reopened", function()
    response = { status = 422, body = { message = 'Unprocessable Entity' }, raw = '{}' }

    core.Reopen({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_truthy(notified:find('Unprocessable Entity', 1, true))
  end)

  it('reports the state GitHub returned rather than asserting the action', function()
    core.Close({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_truthy(notified:find('#7', 1, true))
    assert.is_truthy(notified:find('closed', 1, true))
  end)
end)
