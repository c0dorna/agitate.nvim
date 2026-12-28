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

  describe('plan_review', function()
    it('allows an approval with no body', function()
      local ok = pr._plan_review('APPROVE', '')

      assert.is_true(ok)
    end)

    it('refuses a request for changes with no body', function()
      local ok, reason = pr._plan_review('REQUEST_CHANGES', '')

      assert.is_false(ok)
      assert.is_truthy(reason:find('body', 1, true))
    end)

    it('treats a whitespace only body as empty', function()
      local ok = pr._plan_review('COMMENT', '  \n\t\n ')

      assert.is_false(ok)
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
  local original_request, original_notify, original_options, original_select
  local captured, requests, notified, response, pull_response

  before_each(function()
    original_request, original_notify = http.request, vim.notify
    original_select = vim.ui.select
    original_options = require('agitate.config').options
    require('agitate').setup({ github_username = 'acme', github_access_token = 'token' })

    captured, requests, notified = nil, {}, ''
    response = { status = 200, body = { number = 7, state = 'closed' }, raw = '{}' }
    pull_response = { status = 200, body = { number = 7, state = 'open', head = { sha = 'abc1234def5678' } }, raw = '{}' }

    vim.notify = function(message)
      notified = notified .. tostring(message)
    end

    http.request = function(request, callback)
      captured = request
      requests[#requests + 1] = request

      -- `github.get` sends no method at all, so a nil one is the read of the
      -- pull request that the review path makes before it submits.
      if request.method == nil then
        return callback(true, pull_response)
      end

      callback(true, response)
    end
  end)

  after_each(function()
    http.request, vim.notify = original_request, original_notify
    vim.ui.select = original_select
    require('agitate.config').options = original_options
    -- The review editor leaves a named buffer behind, and the dismissal test
    -- asserts that no editor was opened by reading the current buffer's name.
    vim.cmd('silent! %bwipeout!')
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

  -- The state answered diverges from the state requested on purpose. With both
  -- reading `closed`, an implementation that echoed the request would pass.
  it('reports the state GitHub returned rather than asserting the action', function()
    response = { status = 200, body = { number = 7, state = 'open' }, raw = '{}' }

    core.Close({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_truthy(notified:find('#7', 1, true))
    assert.is_truthy(notified:find('open', 1, true))
  end)

  it('submits the chosen verdict with the typed body', function()
    vim.ui.select = function(_, _, on_choice)
      on_choice('Request changes')
    end

    core.Review({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    local buffer = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(buffer, 0, -1, false, { 'Needs work' })
    vim.cmd('write')

    assert.is_truthy(captured.url:find('pulls/7/reviews', 1, true))
    assert.are.same({ event = 'REQUEST_CHANGES', body = 'Needs work', commit_id = 'abc1234def5678' }, captured.body)
  end)

  -- Most `vim.ui.select` frontends put the cursor on the first item, so the
  -- first verdict is one keystroke away. Submitting an empty approval now
  -- works, which means the first item must not be the one that approves.
  it('does not offer approve under the cursor', function()
    local offered

    vim.ui.select = function(items, _, on_choice)
      offered = items
      on_choice(nil)
    end

    core.Review({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.are.equal('Comment', offered[1])
  end)

  it('refuses a whitespace only review body, naming the verdict', function()
    vim.ui.select = function(_, _, on_choice)
      on_choice('Request changes')
    end

    core.Review({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    vim.api.nvim_buf_set_lines(vim.api.nvim_get_current_buf(), 0, -1, false, { '  ', '\t' })
    vim.cmd('write')

    assert.are.equal(0, #requests)
    assert.is_truthy(notified:find('requesting changes', 1, true))
  end)

  it('submits an empty approval written from the picker', function()
    vim.ui.select = function(_, _, on_choice)
      on_choice('Approve')
    end

    core.Review({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    vim.cmd('write')

    assert.are.same({ event = 'APPROVE', body = '', commit_id = 'abc1234def5678' }, captured.body)
  end)

  it('does nothing when the verdict picker is dismissed', function()
    vim.ui.select = function(_, _, on_choice)
      on_choice(nil)
    end

    core.Review({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_nil(captured)
    assert.are.equal('', vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf()))
  end)

  it('approves with no editor at all', function()
    core.Approve({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.are.same({ event = 'APPROVE', commit_id = 'abc1234def5678' }, captured.body)
  end)

  it('names the commit the approval landed on', function()
    core.Approve({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_truthy(notified:find('abc1234', 1, true))
  end)

  it('does not approve what it could not read', function()
    pull_response = { status = 404, body = { message = 'Not Found' }, raw = '{}' }

    core.Approve({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.are.equal(1, #requests)
    assert.is_truthy(notified:find('Not Found', 1, true))
  end)

  it("reports GitHub's refusal of a self approval", function()
    response = { status = 422, body = { message = 'Can not approve your own pull request' }, raw = '{}' }

    core.Approve({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_truthy(notified:find('your own pull request', 1, true))
  end)
end)

describe('core.pr owner resolution', function()
  local http = require('agitate.service.http')
  local util = require('agitate.util')
  local token = require('agitate.service.token')
  local core = require('agitate.core.pr')
  local original_request, original_notify, original_options, original_origin, original_username
  local captured, notified

  before_each(function()
    original_request, original_notify = http.request, vim.notify
    original_origin, original_username = util.origin_repository, token.username
    original_options = require('agitate.config').options
    require('agitate').setup({})

    captured, notified = nil, ''

    vim.notify = function(message)
      notified = notified .. tostring(message)
    end

    http.request = function(request, callback)
      captured = request

      callback(true, { status = 200, body = { number = 7, state = 'open' }, raw = '{}' })
    end

    -- A checkout whose `origin` is not GitHub, which is what leaves the owner
    -- unnamed with the repository still known from `-r`.
    util.origin_repository = function(callback)
      callback(nil, nil)
    end

    token.username = function(callback)
      callback('octocat', 'gh')
    end
  end)

  after_each(function()
    http.request, vim.notify = original_request, original_notify
    util.origin_repository, token.username = original_origin, original_username
    require('agitate.config').options = original_options
  end)

  it('falls back to the login gh reports when no username is configured', function()
    core.Close({ '-n', '7', '-r', 'agitate' })

    assert.is_truthy(captured)
    assert.is_truthy(captured.url:find('repos/octocat/agitate/pulls/7', 1, true))
  end)

  it('reports that it could not tell which repository when nothing answers', function()
    token.username = function(callback)
      callback(nil, nil)
    end

    core.Close({ '-n', '7', '-r', 'agitate' })

    assert.is_nil(captured)
    assert.is_truthy(notified:find('could not determine which repository to use', 1, true))
  end)
end)
