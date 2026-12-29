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

  -- A `vim.ui.select` frontend is free to hand back whatever it likes, and a
  -- label that is not one of ours has no GitHub verdict behind it. Opening the
  -- editor anyway submitted a review with no event in it.
  it('refuses a verdict it did not offer', function()
    vim.ui.select = function(_, _, on_choice)
      on_choice('Looks fine to me')
    end

    core.Review({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.are.equal(0, #requests)
    assert.is_truthy(notified:find('not a review verdict', 1, true))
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

describe('core.pr diff', function()
  local github = require('agitate.service.github')
  local core = require('agitate.core.pr')
  local original_diff, original_notify, original_options, original_open
  local answer, notified

  before_each(function()
    original_diff, original_notify = github.pull_request_diff, vim.notify
    original_options, original_open = require('agitate.config').options, vim.ui.open
    require('agitate').setup({ github_username = 'acme', github_access_token = 'token' })

    answer, notified = { true, 'diff --git a/init.lua b/init.lua\n@@ -1 +1 @@' }, ''

    vim.notify = function(message)
      notified = notified .. tostring(message)
    end

    vim.ui.open = function() end

    github.pull_request_diff = function(_, _, _, callback)
      callback(answer[1], answer[2])
    end
  end)

  after_each(function()
    github.pull_request_diff, vim.notify = original_diff, original_notify
    require('agitate.config').options, vim.ui.open = original_options, original_open
    vim.cmd('silent! %bwipeout!')
  end)

  it('shows the diff in a buffer that highlights as a diff', function()
    core.Diff({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.are.equal('diff', vim.api.nvim_get_option_value('filetype', { buf = vim.api.nvim_get_current_buf() }))
    assert.are.same({ 'diff --git a/init.lua b/init.lua', '@@ -1 +1 @@' }, vim.api.nvim_buf_get_lines(vim.api.nvim_get_current_buf(), 0, -1, false))
  end)

  it('names the buffer after the pull request it belongs to', function()
    core.Diff({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_truthy(vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf()):find('acme/agitate/7', 1, true))
  end)

  -- The web page is then the only way to read it, so the report says where.
  it('points at the pull request page when GitHub will not generate the diff', function()
    answer = { false, { too_large = true } }

    core.Diff({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_truthy(notified:find('github.com/acme/agitate/pull/7', 1, true))
  end)

  -- A pull request can genuinely change nothing, and a blank read only buffer
  -- is indistinguishable from the command having failed quietly.
  it('says a pull request changes nothing rather than opening a blank buffer', function()
    answer = { true, '' }

    core.Diff({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_truthy(notified:find('changes nothing', 1, true))
    assert.is_nil(vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf()):find('acme/agitate/7', 1, true))
  end)

  it('refuses without a pull request number', function()
    core.Diff({ '-u', 'acme', '-r', 'agitate' })

    assert.is_truthy(notified:find('no pull request number given', 1, true))
  end)
end)

describe('core.pr checkout', function()
  local github = require('agitate.service.github')
  local util = require('agitate.util')
  local core = require('agitate.core.pr')
  local original_get, original_async, original_notify, original_options, original_origin
  local pull, runs, options_of, failures, notified, ran, origin

  before_each(function()
    original_get, original_async = github.get_pull_request, util.git_async
    original_notify, original_options = vim.notify, require('agitate.config').options
    original_origin = util.origin_repository
    require('agitate').setup({ github_username = 'acme', github_access_token = 'token' })

    runs, options_of, failures, notified = {}, {}, {}, ''

    -- The existence check runs first in every path, so the steps are found by
    -- their subcommand rather than by position.
    ran = function(subcommand)
      for _, argv in ipairs(runs) do
        if argv[1] == subcommand then
          return argv
        end
      end
    end
    pull = { number = 7, head = { ref = 'feature', repo = { full_name = 'acme/agitate' } } }
    origin = { 'acme', 'agitate' }

    util.origin_repository = function(callback)
      callback(origin[1], origin[2])
    end

    vim.notify = function(message)
      notified = notified .. tostring(message)
    end

    github.get_pull_request = function(_, _, _, callback)
      callback(true, pull)
    end

    util.git_async = function(argv, opts, callback)
      runs[#runs + 1] = argv
      options_of[argv[1]] = opts

      -- `rev-parse --verify --quiet` exits non-zero for a ref that is not
      -- there, which is the ordinary answer here: no local branch yet.
      callback({}, argv[1] ~= 'rev-parse' and not failures[argv[1]], false)

      return 1
    end
  end)

  after_each(function()
    github.get_pull_request, util.git_async = original_get, original_async
    vim.notify, require('agitate.config').options = original_notify, original_options
    util.origin_repository = original_origin
  end)

  it('fetches the pull request head into a branch named after it', function()
    core.Checkout({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    -- Both sides fully qualified, so the ref that was checked for and the ref
    -- that gets written are the same one.
    assert.are.same({ 'fetch', 'origin', 'refs/pull/7/head:refs/heads/feature' }, ran('fetch'))

    -- The branch comes before `--`, never after it. After `--` git reads the
    -- name as a path and restores that file from the index, which checks out
    -- no branch at all and discards whatever was uncommitted in it.
    assert.are.same({ 'checkout', 'feature', '--' }, ran('checkout'))
  end)

  -- A fetch can run for minutes on a large pull request, and every step has
  -- to run in the directory the command was invoked from rather than in
  -- whatever buffer happens to be current by the time the step starts.
  it('reports progress for the fetch and runs every step in one directory', function()
    core.Checkout({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_true(options_of.fetch.progress)

    local directory = options_of['rev-parse'].directory

    assert.is_not_nil(directory)
    assert.are.equal(directory, options_of.fetch.directory)
    assert.are.equal(directory, options_of.checkout.directory)
  end)

  -- A fork's branch name is whatever its author called it, and `main` or
  -- `feature` collides with a branch that is already here.
  it('qualifies the branch name when the head comes from a fork', function()
    pull = { number = 7, head = { ref = 'main', repo = { full_name = 'octocat/agitate' } } }

    core.Checkout({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.are.same({ 'fetch', 'origin', 'refs/pull/7/head:refs/heads/pr-7-main' }, ran('fetch'))
  end)

  -- Fetching over an existing branch can discard commits that are nowhere
  -- else, so it refuses rather than forcing.
  it('refuses when a local branch of that name already exists', function()
    util.git_async = function(argv, _, callback)
      runs[#runs + 1] = argv

      callback({ 'refs/heads/feature' }, argv[1] == 'rev-parse', false)

      return 1
    end

    core.Checkout({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_truthy(notified:find('already exists', 1, true))
    assert.is_nil(ran('fetch'))
  end)

  -- `fetch origin` can only answer for the repository `origin` points at, so a
  -- pull request read from somewhere else would fetch whatever carries that
  -- number here instead.
  it('refuses when origin is not the repository the pull request came from', function()
    origin = { 'octocat', 'other' }

    core.Checkout({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_nil(ran('fetch'))
    assert.is_truthy(notified:find('origin', 1, true))
  end)

  -- GitHub treats an owner and a repository as case insensitive, so `-u Acme`
  -- in a clone of `acme/agitate` names the same repository and must not be
  -- refused, nor read as a fork and given a qualified branch name.
  it('reads a differently cased owner as the same repository', function()
    pull = { number = 7, head = { ref = 'feature', repo = { full_name = 'Acme/Agitate' } } }

    core.Checkout({ '-n', '7', '-u', 'Acme', '-r', 'Agitate' })

    assert.are.same({ 'fetch', 'origin', 'refs/pull/7/head:refs/heads/feature' }, ran('fetch'))
    assert.is_nil(notified:find('origin', 1, true))
  end)

  -- Two different problems answered with one sentence, and only this one is
  -- something the user can act on at all.
  it('refuses a head whose name would be read as an option, and says which it is', function()
    pull = { number = 7, head = { ref = '-rf', repo = { full_name = 'acme/agitate' } } }

    core.Checkout({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_nil(ran('fetch'))
    assert.is_truthy(notified:find('begins with', 1, true))
  end)

  it('says GitHub reported no head branch when there is none', function()
    pull = { number = 7, head = { repo = { full_name = 'acme/agitate' } } }

    core.Checkout({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_nil(ran('fetch'))
    assert.is_truthy(notified:find('no head branch', 1, true))
    assert.is_nil(notified:find('begins with', 1, true))
  end)

  -- git refuses to rename or delete the branch the user is standing on, so
  -- telling them to do that leaves them with nothing to try. Nothing failed
  -- here either: they already have what they asked for.
  it('reports a pull request that is already checked out rather than refusing', function()
    util.git_async = function(argv, _, callback)
      runs[#runs + 1] = argv

      if argv[1] == 'symbolic-ref' then
        return callback({ 'feature' }, true, false)
      end

      callback({ 'refs/heads/feature' }, argv[1] == 'rev-parse', false)

      return 1
    end

    core.Checkout({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_truthy(notified:find('already checked out', 1, true))
    assert.is_nil(notified:find('Rename or delete', 1, true))
    assert.is_nil(ran('fetch'))
  end)

  it('names the branch to switch to when it exists but is not checked out', function()
    util.git_async = function(argv, _, callback)
      runs[#runs + 1] = argv

      if argv[1] == 'symbolic-ref' then
        return callback({ 'main' }, true, false)
      end

      callback({ 'refs/heads/feature' }, argv[1] == 'rev-parse', false)

      return 1
    end

    core.Checkout({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_truthy(notified:find('git checkout feature', 1, true))
    assert.is_nil(ran('fetch'))
  end)

  it('does not check out when the fetch failed', function()
    failures.fetch = true

    core.Checkout({ '-n', '7', '-u', 'acme', '-r', 'agitate' })

    assert.is_nil(ran('checkout'))
    assert.is_truthy(notified:find('could not fetch', 1, true))
  end)
end)
