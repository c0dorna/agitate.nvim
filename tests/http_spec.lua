describe('service.http', function()
  local http = require('agitate.service.http')

  describe('_build_config', function()
    it('always asks curl to be silent, show errors and follow redirects', function()
      local config = http._build_config(nil)

      assert.is_truthy(config:find('silent', 1, true))
      assert.is_truthy(config:find('show-error', 1, true))
      assert.is_truthy(config:find('location', 1, true))
    end)

    it('pins the API version and asks for the GitHub media type', function()
      local config = http._build_config(nil)

      assert.is_truthy(config:find('X-GitHub-Api-Version: 2022-11-28', 1, true))
      assert.is_truthy(config:find('Accept: application/vnd.github+json', 1, true))
    end)

    it('sends the token as a Bearer credential', function()
      assert.is_truthy(http._build_config('ghp_secret'):find('header = "Authorization: Bearer ghp_secret"', 1, true))
    end)

    it('omits the authorization header entirely when there is no token', function()
      assert.is_nil(http._build_config(nil):find('Authorization', 1, true))
    end)

    it('escapes quotes and backslashes so a token cannot break out of the entry', function()
      local config = http._build_config('a"b\\c')

      assert.is_truthy(config:find('header = "Authorization: Bearer a\\"b\\\\c"', 1, true))
    end)
  end)

  describe('_build_argv', function()
    -- The token must never reach argv: it is readable there through
    -- /proc/<pid>/cmdline by anything running as the same user.
    it('keeps the token out of the argument vector', function()
      local argv = http._build_argv({ url = 'https://example.com', token = 'ghp_secret' })

      assert.is_nil(table.concat(argv, ' '):find('ghp_secret', 1, true))
    end)

    it('reads its configuration from stdin', function()
      local argv = http._build_argv({ url = 'https://example.com' })

      assert.are.equal('curl', argv[1])
      assert.are.equal('--config', argv[2])
      assert.are.equal('-', argv[3])
    end)

    it('defaults to GET', function()
      local argv = http._build_argv({ url = 'https://example.com' })
      local index = vim.fn.index(argv, '--request')

      assert.are.equal('GET', argv[index + 2])
    end)

    it('uses the requested method', function()
      local argv = http._build_argv({ url = 'https://example.com', method = 'PATCH' })
      local index = vim.fn.index(argv, '--request')

      assert.are.equal('PATCH', argv[index + 2])
    end)

    it('appends the status code to the body on its own line', function()
      local argv = http._build_argv({ url = 'https://example.com' })
      local index = vim.fn.index(argv, '--write-out')

      assert.are.equal('\n%{http_code}', argv[index + 2])
    end)

    it('encodes a body as JSON', function()
      local argv = http._build_argv({ url = 'https://example.com', method = 'POST', body = { name = 'repo' } })
      local index = vim.fn.index(argv, '--data-binary')

      assert.is_true(index >= 0)
      assert.are.same({ name = 'repo' }, vim.json.decode(argv[index + 2]))
    end)

    it('sends no body when none was given', function()
      assert.are.equal(-1, vim.fn.index(http._build_argv({ url = 'https://example.com' }), '--data-binary'))
    end)

    it('puts the url last', function()
      local argv = http._build_argv({ url = 'https://example.com', method = 'POST', body = { a = 1 } })

      assert.are.equal('https://example.com', argv[#argv])
    end)
  end)

  describe('_split_response', function()
    it('separates the trailing status code from the body', function()
      local body, status = http._split_response('{"a":1}\n201')

      assert.are.equal('{"a":1}', body)
      assert.are.equal(201, status)
    end)

    it('keeps newlines inside a multi line body', function()
      local body, status = http._split_response('{\n  "a": 1\n}\n200')

      assert.are.equal('{\n  "a": 1\n}', body)
      assert.are.equal(200, status)
    end)

    it('reports a nil status when the trailing line is not a number', function()
      local _, status = http._split_response('total nonsense')

      assert.is_nil(status)
    end)

    -- A fine grained token sends the scope header empty, which is a different
    -- thing from a curl too old to report one, but reads the same from here.
    it('reports no header for one the server sent empty', function()
      local body, status, captured = http._split_response('{}\n\n200', true)

      assert.are.equal('{}', body)
      assert.are.equal(200, status)
      assert.is_nil(captured)
    end)

    it('handles an empty body', function()
      local body, status = http._split_response('\n204')

      assert.are.equal('', body)
      assert.are.equal(204, status)
    end)
  end)

  describe('request', function()
    ---Runs an async request to completion and returns what the callback got.
    local function await(request)
      local done, captured = false, nil

      http.request(request, function(request_ok, result)
        captured = { ok = request_ok, result = result }
        done = true
      end)

      vim.wait(10000, function()
        return done
      end)

      return captured
    end

    -- Exercises the real curl process end to end, without touching the
    -- network, by reading a local file through curl's file:// support.
    it('runs curl and decodes a JSON body', function()
      local path = vim.fn.tempname()
      vim.fn.writefile({ '{"name":"agitate","private":true}' }, path)

      local captured = await({ url = 'file://' .. path })

      assert.is_true(captured.ok)
      assert.are.equal('agitate', captured.result.body.name)
      assert.is_true(captured.result.body.private)
    end)

    -- An issue without a description has a null body, and a pull request GitHub
    -- is still checking has a null `mergeable`. The default is `vim.NIL`, which
    -- is truthy, so the first crashed the view and the second read as mergeable.
    it('reads a null field as nil', function()
      local path = vim.fn.tempname()
      vim.fn.writefile({ '{"number":2,"title":"No body","state":"open","body":null,"mergeable":null}' }, path)

      local body = await({ url = 'file://' .. path }).result.body

      assert.is_nil(body.body)
      assert.is_truthy(vim.tbl_contains(require('agitate.ui.document').render(body), '*No description provided.*'))
      assert.is_false(require('agitate.core.pr')._plan_merge(body).allowed)
    end)

    it('keeps the raw body available when it is not JSON', function()
      local path = vim.fn.tempname()
      vim.fn.writefile({ 'not json at all' }, path)

      local captured = await({ url = 'file://' .. path })

      assert.is_true(captured.ok)
      assert.is_nil(captured.result.body)
      -- `writefile` terminates the line, so the trailing newline is part of
      -- the resource. The body is returned exactly as served.
      assert.are.equal('not json at all\n', captured.result.raw)
    end)

    it('reports a failure when curl cannot complete the request', function()
      local captured = await({ url = 'file:///definitely/not/here/agitate' })

      assert.is_false(captured.ok)
      assert.is_truthy(captured.result.message:find('curl exited with code', 1, true))
    end)

    it('invokes the callback on the main loop, where the vim API is usable', function()
      local path = vim.fn.tempname()
      vim.fn.writefile({ '{}' }, path)

      local done, api_ok = false, nil

      http.request({ url = 'file://' .. path }, function()
        -- Fails inside a fast event context, which is exactly what
        -- scheduling the callback is meant to prevent.
        api_ok = pcall(vim.api.nvim_get_current_buf)
        done = true
      end)

      vim.wait(10000, function()
        return done
      end)

      assert.is_true(api_ok)
    end)
  end)
end)

describe('service.http registration', function()
  local http = require('agitate.service.http')
  local operations = require('agitate.operations')
  local token = require('agitate.service.token')
  local original_system, original_defer, original_resolve
  local on_exit, killed, start_fails

  before_each(function()
    original_system, original_defer, original_resolve = vim.system, operations._defer, token.resolve
    killed, on_exit, start_fails = {}, nil, false

    -- Answered in place rather than on the main loop. These tests are about
    -- what the registry records, and a scheduled answer would have curl spawn
    -- after the assertions rather than before them.
    token.resolve = function(callback)
      callback(nil, nil)
    end

    -- The escalation runs at once, so the two signals are observable without
    -- waiting out the grace period.
    operations._defer = function(_, fn)
      fn()
    end

    vim.system = function(_, _, callback)
      if start_fails then
        error('no such executable')
      end

      on_exit = callback

      -- The table identity is bound at spawn, not read at kill time. A handle
      -- from an earlier test is still live, and reading the upvalue would have
      -- it writing into whichever test is running now.
      local log = killed

      return {
        kill = function(_, signal)
          log[#log + 1] = signal
        end,
      }
    end
  end)

  after_each(function()
    vim.system, operations._defer, token.resolve = original_system, original_defer, original_resolve
  end)

  it('registers a running operation and hands back its id', function()
    local id = http.request({ url = 'https://api.github.com/user', token = 'secret' }, function() end)

    assert.are.equal('running', operations.get(id).state)
    assert.is_truthy(operations.get(id).label:find('user', 1, true))
  end)

  it('never keeps the token in the record', function()
    local id = http.request({ url = 'https://api.github.com/user', token = 'ghp_secret', body = { a = 1 } }, function() end)
    local record = operations.get(id)

    -- Asserted field by field. A `vim.inspect` of the whole record passes
    -- trivially while `vim.system` is a stub, so it would not catch a future
    -- change that put the token in the label or in the retry inputs.
    assert.is_nil(record.label:find('ghp_secret', 1, true))
    assert.is_nil(record.target)
    assert.is_nil(record.inputs)
  end)

  it('records the response body as the operation output', function()
    local id = http.request({ url = 'https://api.github.com/user' }, function() end)

    on_exit({ code = 0, stdout = '{"login":"acme"}\n200', stderr = '' })

    assert.are.equal('{"login":"acme"}', operations.get(id).output[1])
  end)

  it('marks a cancelled request as cancelled rather than as an error', function()
    local reported

    local id = http.request({ url = 'https://api.github.com/user' }, function(_, result)
      reported = result
    end)

    operations.cancel(id)
    on_exit({ signal = 15, code = nil, stdout = '', stderr = '' })
    vim.wait(50, function()
      return reported ~= nil
    end)

    assert.is_true(reported.cancelled)
  end)

  it('sends one sigterm however many times a cancel is asked for', function()
    local id = http.request({ url = 'https://api.github.com/user' }, function() end)

    operations._defer = function() end
    operations.cancel(id)
    operations.cancel(id)

    assert.are.same({ 'sigterm' }, killed)
  end)

  it('finishes the record when the request completes', function()
    local id = http.request({ url = 'https://api.github.com/user' }, function() end)

    on_exit({ code = 0, stdout = '{}\n200', stderr = '' })

    assert.are.equal('done', operations.get(id).state)
  end)

  it('marks the record failed when curl exits badly', function()
    local id = http.request({ url = 'https://api.github.com/user' }, function() end)

    on_exit({ code = 7, stdout = '', stderr = 'could not connect' })

    assert.are.equal('failed', operations.get(id).state)
  end)

  it('marks the record failed when curl cannot start', function()
    start_fails = true

    local id = http.request({ url = 'https://api.github.com/user' }, function() end)

    assert.are.equal('failed', operations.get(id).state)
  end)

  it('escalates a cancel from sigterm to sigkill', function()
    local id = http.request({ url = 'https://api.github.com/user' }, function() end)

    operations.cancel(id)

    assert.are.same({ 'sigterm', 'sigkill' }, killed)
    assert.are.equal('cancelled', operations.get(id).state)
  end)

  it('reports a cancelled request as cancelled, not as a failure', function()
    local id = http.request({ url = 'https://api.github.com/user' }, function() end)

    operations.cancel(id)
    -- curl exits because it was killed, and reports it the way any kill reads.
    on_exit({ signal = 15, code = nil, stdout = '', stderr = '' })

    assert.are.equal('cancelled', operations.get(id).state)
  end)

  it('does not escalate when the process has already gone', function()
    local escalate

    operations._defer = function(_, fn)
      escalate = fn
    end

    local id = http.request({ url = 'https://api.github.com/user' }, function() end)

    operations.cancel(id)
    on_exit({ signal = 15, code = nil, stdout = '', stderr = '' })
    escalate()

    assert.are.same({ 'sigterm' }, killed)
    assert.are.equal('cancelled', operations.get(id).state)
  end)

  it('kills what is still running when Neovim leaves', function()
    local id = http.request({ url = 'https://api.github.com/user' }, function() end)

    vim.api.nvim_exec_autocmds('VimLeavePre', {})

    assert.are.equal('cancelled', operations.get(id).state)
    -- `SIGTERM` is what exit can actually deliver. The escalation is scheduled
    -- like any other deferred function and never runs, because the event loop
    -- is on its way out; here it fires only because the spec's `_defer` is
    -- immediate.
    assert.are.equal('sigterm', killed[1])
  end)
end)

describe('service.http token resolution', function()
  local http = require('agitate.service.http')
  local operations = require('agitate.operations')
  local token = require('agitate.service.token')
  local original_system, original_resolve, original_invalidate, original_defer
  local stdin, spawns, invalidations, on_exit, held

  before_each(function()
    original_system, original_resolve, original_invalidate = vim.system, token.resolve, token.invalidate
    original_defer = operations._defer
    stdin, spawns, invalidations, on_exit, held = nil, 0, 0, nil, nil

    operations._defer = function(_, fn)
      fn()
    end

    -- Answered at once unless a test holds it, which is how the window
    -- between registering an operation and spawning its process is reached.
    token.resolve = function(callback)
      if held ~= nil then
        held = callback
        return
      end

      callback('ghp_resolved', 'command')
    end

    token.invalidate = function()
      invalidations = invalidations + 1
    end

    vim.system = function(_, options, callback)
      spawns, stdin, on_exit = spawns + 1, options.stdin, callback

      return { kill = function() end }
    end
  end)

  after_each(function()
    vim.system, token.resolve, token.invalidate = original_system, original_resolve, original_invalidate
    operations._defer = original_defer
  end)

  it('resolves a token when the request carries none', function()
    http.request({ url = 'https://api.github.com/user' }, function() end)

    assert.is_truthy(stdin:find('header = "Authorization: Bearer ghp_resolved"', 1, true))
  end)

  it('uses the token the request carries without resolving', function()
    local resolved = false
    token.resolve = function()
      resolved = true
    end

    http.request({ url = 'https://api.github.com/user', token = 'ghp_explicit' }, function() end)

    assert.is_false(resolved)
    assert.is_truthy(stdin:find('header = "Authorization: Bearer ghp_explicit"', 1, true))
  end)

  -- A caller asking what anyone can see must not pay for a credential, and
  -- the answer it gets says nothing about the session's token either way.
  it('sends no credential at all for an anonymous request', function()
    local resolved = false
    token.resolve = function()
      resolved = true
    end

    http.request({ url = 'https://api.github.com/repos/acme/agitate', anonymous = true }, function() end)

    assert.is_false(resolved)
    assert.is_nil(stdin:find('Authorization', 1, true))
  end)

  it('keeps the cache when an anonymous request is refused', function()
    http.request({ url = 'https://api.github.com/repos/acme/agitate', anonymous = true }, function() end)
    on_exit({ code = 0, stdout = '{"message":"Bad credentials"}\n401', stderr = '' })

    assert.are.equal(0, invalidations)
  end)

  it('drops the cached token when GitHub answers 401', function()
    http.request({ url = 'https://api.github.com/user' }, function() end)
    on_exit({ code = 0, stdout = '{"message":"Bad credentials"}\n401', stderr = '' })

    assert.are.equal(1, invalidations)
  end)

  it('keeps the cache when a 401 answers a token the caller supplied', function()
    http.request({ url = 'https://api.github.com/user', token = 'ghp_explicit' }, function() end)
    on_exit({ code = 0, stdout = '{"message":"Bad credentials"}\n401', stderr = '' })

    assert.are.equal(0, invalidations)
  end)

  it('leaves the cache alone on any other status', function()
    http.request({ url = 'https://api.github.com/user' }, function() end)
    on_exit({ code = 0, stdout = '{"login":"octocat"}\n200', stderr = '' })

    assert.are.equal(0, invalidations)
  end)

  it('hands back a cancellable operation id before the token resolves', function()
    held = false

    local id = http.request({ url = 'https://api.github.com/user' }, function() end)

    assert.are.equal('running', operations.get(id).state)
    assert.are.equal(0, spawns)
  end)

  it('never spawns a request that was cancelled while the token resolved', function()
    held = false

    local reported
    local id = http.request({ url = 'https://api.github.com/user' }, function(_, result)
      reported = result
    end)

    operations.cancel(id)
    held('ghp_resolved', 'command')

    assert.are.equal(0, spawns)
    assert.are.equal('cancelled', operations.get(id).state)

    vim.wait(2000, function()
      return reported ~= nil
    end)

    assert.is_true(reported.cancelled)
  end)
end)

describe('service.http header capture', function()
  local http = require('agitate.service.http')

  it('captures a named response header when the request asks for one', function()
    local argv = http._build_argv({ url = 'https://api.github.com/user', capture_header = 'x-oauth-scopes' })
    local index = vim.fn.index(argv, '--write-out')

    assert.are.equal('\n%header{x-oauth-scopes}\n%{http_code}', argv[index + 2])
  end)

  it('asks only for the status code when it does not', function()
    local argv = http._build_argv({ url = 'https://api.github.com/user' })
    local index = vim.fn.index(argv, '--write-out')

    assert.are.equal('\n%{http_code}', argv[index + 2])
  end)

  it('reads the captured header from the line above the status', function()
    local body, status, captured = http._split_response('{"login":"octocat"}\nrepo, gist\n200', true)

    assert.are.equal('{"login":"octocat"}', body)
    assert.are.equal(200, status)
    assert.are.equal('repo, gist', captured)
  end)

  it('leaves the captured value nil when nothing was asked for', function()
    local body, status, captured = http._split_response('{"login":"octocat"}\n200')

    assert.are.equal('{"login":"octocat"}', body)
    assert.are.equal(200, status)
    assert.is_nil(captured)
  end)

  -- A curl older than 7.84 does not understand `%header{}` and prints it
  -- literally, which would otherwise be reported to the user as a scope.
  it('reports nothing captured when curl echoed the directive back', function()
    local _, _, captured = http._split_response('{}\n%header{x-oauth-scopes}\n200', true)

    assert.is_nil(captured)
  end)
end)

describe('service.http accept', function()
  local http = require('agitate.service.http')

  it('asks for the GitHub JSON media type by default', function()
    assert.is_truthy(http._build_config(nil):find('header = "Accept: application/vnd.github+json"', 1, true))
  end)

  it('sends the media type the request named instead', function()
    local config = http._build_config(nil, 'application/vnd.github.diff')

    assert.is_truthy(config:find('header = "Accept: application/vnd.github.diff"', 1, true))
    assert.is_nil(config:find('vnd.github+json', 1, true))
  end)
end)
