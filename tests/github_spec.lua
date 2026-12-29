describe('service.github', function()
  local http = require('agitate.service.http')
  local github = require('agitate.service.github')

  ---Reads one of the captured GitHub responses.
  local function fixture(name)
    local raw = table.concat(vim.fn.readfile('tests/fixtures/' .. name .. '.json'), '\n')

    return raw, vim.json.decode(raw)
  end

  local original_request
  local captured_request

  ---Replaces the transport with one that answers immediately.
  local function respond_with(request_ok, response)
    http.request = function(request, callback)
      captured_request = request
      callback(request_ok, response)
    end
  end

  before_each(function()
    captured_request = nil
    original_request = http.request
  end)

  after_each(function()
    http.request = original_request
  end)
  describe('describe_failure', function()
    it('surfaces both the top level message and the field level reason', function()
      local raw, body = fixture('repo_create_error')
      local message = github.describe_failure('create the repository', { status = 422, body = body, raw = raw })

      assert.is_truthy(message:find('Repository creation failed.', 1, true))
      assert.is_truthy(message:find('name is reserved', 1, true))
      assert.is_truthy(message:find('HTTP 422', 1, true))
    end)

    it('falls back to the raw body when GitHub sends no structured reason', function()
      local message = github.describe_failure('do the thing', { status = 502, body = nil, raw = '<html>bad gateway</html>' })

      assert.is_truthy(message:find('<html>bad gateway</html>', 1, true))
    end)

    it('says so explicitly when there is nothing at all to report', function()
      local message = github.describe_failure('do the thing', { status = 500, body = nil, raw = '' })

      assert.is_truthy(message:find('GitHub gave no reason', 1, true))
    end)
  end)

  describe('call', function()
    it('passes the path, method and body to the transport', function()
      respond_with(true, { status = 200, body = {}, raw = '{}' })

      github.call({ path = 'repos/acme/thing', method = 'PATCH', body = { a = 1 } }, 'do it', 200, function() end)

      assert.are.equal('https://api.github.com/repos/acme/thing', captured_request.url)
      assert.are.equal('PATCH', captured_request.method)
      assert.are.same({ a = 1 }, captured_request.body)
    end)

    it('succeeds only on the expected status', function()
      respond_with(true, { status = 200, body = { ok = true }, raw = '{}' })

      local result_ok
      github.call({ path = 'x' }, 'do it', 201, function(value_ok)
        result_ok = value_ok
      end)

      assert.is_false(result_ok)
    end)

    it('hands back the decoded body on the expected status', function()
      respond_with(true, { status = 201, body = { id = 7 }, raw = '{}' })

      local result
      github.call({ path = 'x' }, 'do it', 201, function(_, value)
        result = value
      end)

      assert.are.equal(7, result.id)
    end)

    -- A proxy or an outage can answer with HTML on a 200. Reporting that as a
    -- success would hand the caller a nil body to index.
    it('fails when a successful status carries no JSON', function()
      respond_with(true, { status = 200, body = nil, raw = '<html>hello</html>' })

      local result_ok, result
      github.call({ path = 'x' }, 'do it', 200, function(value_ok, value)
        result_ok, result = value_ok, value
      end)

      assert.is_false(result_ok)
      assert.is_truthy(result.message:find('expected JSON', 1, true))
    end)

    it('passes a transport failure straight through', function()
      respond_with(false, { message = 'curl exited with code 6' })

      local result_ok, result
      github.call({ path = 'x' }, 'do it', 200, function(value_ok, value)
        result_ok, result = value_ok, value
      end)

      assert.is_false(result_ok)
      assert.are.equal('curl exited with code 6', result.message)
    end)
  end)

  describe('capture_header', function()
    it('asks the transport for the header the caller named', function()
      respond_with(true, { status = 200, body = { login = 'octocat' }, raw = '{}' })

      github.call({ path = 'user', capture_header = 'x-oauth-scopes' }, 'read your account', 200, function() end)

      assert.are.equal('x-oauth-scopes', captured_request.capture_header)
    end)

    -- The captured header lives on the response, and `call` otherwise hands
    -- back only the decoded body, so a caller that asked for one could never
    -- read it.
    it('hands the whole response back as a third value', function()
      respond_with(true, { status = 200, body = { login = 'octocat' }, raw = '{}', captured = 'repo, gist' })

      local seen
      github.call({ path = 'user' }, 'read your account', 200, function(_, _, response)
        seen = response
      end)

      assert.are.equal('repo, gist', seen.captured)
    end)
  end)

  describe('is_organization', function()
    it('treats 200 as an organization', function()
      respond_with(true, { status = 200, body = { login = 'acme' }, raw = '{}' })

      local result
      github.is_organization('acme', function(_, value)
        result = value
      end)

      assert.is_true(result)
    end)

    -- A personal account 404s here. That is the common case, not a failure.
    it('treats 404 as a user rather than an error', function()
      respond_with(true, { status = 404, body = { message = 'Not Found' }, raw = '{}' })

      local lookup_ok, result
      github.is_organization('octocat', function(value_ok, value)
        lookup_ok, result = value_ok, value
      end)

      assert.is_true(lookup_ok)
      assert.is_false(result)
    end)

    -- Treating a bad token as "not an organization" would silently create the
    -- repository under the wrong owner.
    it('reports a 401 instead of assuming a user', function()
      respond_with(true, { status = 401, body = { message = 'Bad credentials' }, raw = '{}' })

      local lookup_ok, result
      github.is_organization('acme', function(value_ok, value)
        lookup_ok, result = value_ok, value
      end)

      assert.is_false(lookup_ok)
      assert.is_truthy(result.message:find('Bad credentials', 1, true))
    end)

    -- A proxy or outage page can answer 200 with HTML. Reading that as an
    -- organization would create the repository under `orgs/<name>`.
    it('refuses a 200 that carries no JSON', function()
      respond_with(true, { status = 200, body = nil, raw = '<html>proxy</html>' })

      local lookup_ok, result
      github.is_organization('acme', function(value_ok, value)
        lookup_ok, result = value_ok, value
      end)

      assert.is_false(lookup_ok)
      assert.is_truthy(result.message:find('expected JSON', 1, true))
    end)

    it('passes a transport failure straight through', function()
      respond_with(false, { message = 'curl exited with code 6' })

      local lookup_ok, result
      github.is_organization('acme', function(value_ok, value)
        lookup_ok, result = value_ok, value
      end)

      assert.is_false(lookup_ok)
      assert.are.equal('curl exited with code 6', result.message)
    end)
  end)

  -- The transport resolves the credential now. A caller that still passed one
  -- would be deciding for the whole session which token every request uses.
  describe('credentials', function()
    it('sends no token of its own', function()
      respond_with(true, { status = 200, body = { login = 'acme' }, raw = '{}' })

      github.get('user', 'read your account', function() end)

      assert.is_nil(captured_request.token)
      assert.is_nil(captured_request.anonymous)
    end)
  end)

  describe('is_public', function()
    ---@return boolean known, boolean public
    local function ask()
      local known, public
      github.is_public('acme', 'agitate', function(value_known, value_public)
        known, public = value_known, value_public
      end)

      return known, public
    end

    -- Asked before any credential exists, so it must never cost one.
    it('asks without a credential', function()
      respond_with(true, { status = 200, body = { private = false }, raw = '{}' })
      ask()

      assert.is_true(captured_request.anonymous)
      assert.is_nil(captured_request.token)
      assert.is_truthy(captured_request.url:find('repos/acme/agitate', 1, true))
    end)

    it('reads a repository anyone can see as public', function()
      respond_with(true, { status = 200, body = { private = false }, raw = '{}' })

      local known, public = ask()

      assert.is_true(known)
      assert.is_true(public)
    end)

    -- GitHub answers 200 with `private` set when the lookup carried a
    -- credential that can see it, which a later clone still has to use.
    it('reads a repository marked private as not public', function()
      respond_with(true, { status = 200, body = { private = true }, raw = '{}' })

      local known, public = ask()

      assert.is_true(known)
      assert.is_false(public)
    end)

    -- A private repository and one that does not exist answer the same 404
    -- without a credential, so the answer is "not public", never "not there".
    it('reads a 404 as not public rather than as missing', function()
      respond_with(true, { status = 404, body = { message = 'Not Found' }, raw = '{}' })

      local known, public = ask()

      assert.is_true(known)
      assert.is_false(public)
    end)

    -- A rate limit says nothing about the repository. Reporting it as private
    -- would send the caller looking for a credential it may not need.
    it('reports a rate limit as an answer it does not have', function()
      respond_with(true, { status = 403, body = { message = 'rate limit exceeded' }, raw = '{}' })

      local known, public = ask()

      assert.is_false(known)
      assert.is_false(public)
    end)

    it('reports a transport failure as an answer it does not have', function()
      respond_with(false, { message = 'service.http -- Error: could not start curl.' })

      local known = ask()

      assert.is_false(known)
    end)

    -- A proxy or a captive portal answers 200 with HTML, which the transport
    -- reports as no JSON at all. Reading that as public would clone without a
    -- credential a private repository needs.
    it('reports a 200 that carried no JSON as an answer it does not have', function()
      respond_with(true, { status = 200, body = nil, raw = '<html>hello</html>' })

      local known = ask()

      assert.is_false(known)
    end)
  end)

  describe('create_repository', function()
    it('posts the name and visibility to the given path', function()
      local raw, body = fixture('repo_create_success')
      respond_with(true, { status = 201, body = body, raw = raw })

      github.create_repository({ name = 'agitate', is_private = true, path = 'orgs/acme' }, function() end)

      assert.are.equal('POST', captured_request.method)
      assert.are.equal('https://api.github.com/orgs/acme/repos', captured_request.url)
      assert.are.same({ name = 'agitate', private = true }, captured_request.body)
    end)

    it('returns the created repository on 201', function()
      local raw, body = fixture('repo_create_success')
      respond_with(true, { status = 201, body = body, raw = raw })

      local created_ok, repository
      github.create_repository({ name = 'agitate', is_private = false, path = 'user' }, function(value_ok, value)
        created_ok, repository = value_ok, value
      end)

      assert.is_true(created_ok)
      assert.are.equal('https://github.com/paulo-granthon/test_agitate_save_output', repository.html_url)
    end)

    it('reports the GitHub reason on a rejected creation', function()
      local raw, body = fixture('repo_create_error')
      respond_with(true, { status = 422, body = body, raw = raw })

      local created_ok, result
      github.create_repository({ name = 'agitate', is_private = false, path = 'user' }, function(value_ok, value)
        created_ok, result = value_ok, value
      end)

      assert.is_false(created_ok)
      assert.is_truthy(result.message:find('name is reserved', 1, true))
    end)

    it('rejects a success that carries no html_url', function()
      respond_with(true, { status = 201, body = { name = 'agitate' }, raw = '{"name":"agitate"}' })

      local created_ok, result
      github.create_repository({ name = 'agitate', is_private = false, path = 'user' }, function(value_ok, value)
        created_ok, result = value_ok, value
      end)

      assert.is_false(created_ok)
      assert.is_truthy(result.message:find('no `html_url`', 1, true))
    end)
  end)
  describe('set_repository_visibility', function()
    it('patches the repository with the requested visibility', function()
      respond_with(true, { status = 200, body = { html_url = 'https://github.com/acme/agitate' }, raw = '{}' })

      github.set_repository_visibility('acme', 'agitate', true, function() end)

      assert.are.equal('PATCH', captured_request.method)
      assert.are.equal('https://api.github.com/repos/acme/agitate', captured_request.url)
      assert.are.same({ private = true }, captured_request.body)
      -- An unauthenticated PATCH would 404 rather than change anything, so the
    end)

    it('fails when a 200 carries no JSON body', function()
      respond_with(true, { status = 200, body = nil, raw = '<html>proxy</html>' })

      local changed_ok, result
      github.set_repository_visibility('acme', 'agitate', true, function(value_ok, value)
        changed_ok, result = value_ok, value
      end)

      assert.is_false(changed_ok)
      assert.is_truthy(result.message:find('expected JSON', 1, true))
    end)

    it('reports the GitHub reason when the change is refused', function()
      respond_with(true, { status = 403, body = { message = 'Must have admin rights' }, raw = '{}' })

      local changed_ok, result
      github.set_repository_visibility('acme', 'agitate', false, function(value_ok, value)
        changed_ok, result = value_ok, value
      end)

      assert.is_false(changed_ok)
      assert.is_truthy(result.message:find('Must have admin rights', 1, true))
    end)
  end)

  describe('get_gitignore_template', function()
    -- `C++` is a real template name. Unencoded, a name containing `#` would
    -- truncate the path at the fragment and hit the wrong endpoint entirely.
    it('percent encodes the template name in the path', function()
      respond_with(true, { status = 200, body = { source = 'build/' }, raw = '{}' })

      github.get_gitignore_template('C++', function() end)

      assert.are.equal('https://api.github.com/gitignore/templates/C%2B%2B', captured_request.url)
    end)

    it('names the template unencoded in the failure message', function()
      respond_with(true, { status = 404, body = { message = 'Not Found' }, raw = '{}' })

      local fetch_ok, result
      github.get_gitignore_template('C++', function(value_ok, value)
        fetch_ok, result = value_ok, value
      end)

      assert.is_false(fetch_ok)
      assert.is_truthy(result.message:find('C++', 1, true))
    end)
  end)

  describe('get_all', function()
    ---Answers each request with the next canned page.
    local function respond_with_pages(pages)
      local seen = 0

      http.request = function(request, callback)
        seen = seen + 1
        captured_request = request
        callback(true, { status = 200, body = pages[seen] or {}, raw = '[]' })
      end

      return function()
        return seen
      end
    end

    it('returns a single short page as is', function()
      respond_with_pages({ { { id = 1 }, { id = 2 } } })

      local result
      github.get_all('repos/acme/thing/issues', 'list', function(_, value)
        result = value
      end)

      assert.are.equal(2, #result)
    end)

    -- A full page is how GitHub signals there may be more; stopping there is
    -- what silently truncated every list.
    it('keeps paging while pages come back full', function()
      local full = {}
      for index = 1, 100 do
        full[index] = { id = index }
      end

      local requests = respond_with_pages({ full, { { id = 101 } } })

      local result
      github.get_all('repos/acme/thing/issues', 'list', function(_, value)
        result = value
      end)

      assert.are.equal(2, requests())
      assert.are.equal(101, #result)
    end)

    it('appends the page parameters with & when the path already has a query', function()
      respond_with_pages({ {} })

      github.get_all('repos/acme/thing/issues?state=open', 'list', function() end)

      assert.is_truthy(captured_request.url:find('state=open&per_page=100&page=1', 1, true))
    end)

    it('appends them with ? when the path has no query', function()
      respond_with_pages({ {} })

      github.get_all('repos/acme/thing/issues', 'list', function() end)

      assert.is_truthy(captured_request.url:find('issues?per_page=100&page=1', 1, true))
    end)

    -- `{ "message": ... }` is a table with no array part, so it read as a
    -- short page and came back as `ok` with an empty list.
    it('rejects an object shaped body instead of reading it as an empty page', function()
      respond_with(true, { status = 200, body = { message = 'Not Found' }, raw = '{}' })

      local list_ok, result
      github.get_all('repos/acme/thing/issues', 'list', function(value_ok, value)
        list_ok, result = value_ok, value
      end)

      assert.is_false(list_ok)
      assert.is_truthy(result.message:find('expected a list', 1, true))
    end)

    it('accepts an empty array as a legitimate empty page', function()
      respond_with(true, { status = 200, body = {}, raw = '[]' })

      local list_ok, result
      github.get_all('repos/acme/thing/issues', 'list', function(value_ok, value)
        list_ok, result = value_ok, value
      end)

      assert.is_true(list_ok)
      assert.are.same({}, result)
    end)

    it('passes a failure through instead of returning a partial list', function()
      respond_with(false, { message = 'curl exited with code 6' })

      local list_ok, result
      github.get_all('repos/acme/thing/issues', 'list', function(value_ok, value)
        list_ok, result = value_ok, value
      end)

      assert.is_false(list_ok)
      assert.are.equal('curl exited with code 6', result.message)
    end)
  end)

  describe('list_comments', function()
    -- `core.pr` called this and it did not exist on that branch, so viewing a
    -- pull request errored at runtime. It lives here because both the issue
    -- and pull request features need it.
    it('reads the issues comments endpoint for either kind', function()
      respond_with(true, { status = 200, body = {}, raw = '[]' })

      github.list_comments('acme', 'thing', 9, function() end)

      assert.is_truthy(captured_request.url:find('repos/acme/thing/issues/9/comments', 1, true))
    end)
  end)

  describe('create_pull_request', function()
    it('posts the title, body, head and base', function()
      respond_with(true, { status = 201, body = { number = 3 }, raw = '{}' })

      github.create_pull_request('acme', 'thing', {
        title = 'Add it',
        body = 'Why.',
        head = 'feature',
        base = 'main',
      }, function() end)

      assert.are.equal('POST', captured_request.method)
      assert.are.equal('https://api.github.com/repos/acme/thing/pulls', captured_request.url)
      assert.are.same({ title = 'Add it', body = 'Why.', head = 'feature', base = 'main' }, captured_request.body)
    end)
  end)

  describe('merge_pull_request', function()
    it('PUTs the merge method to the merge endpoint', function()
      respond_with(true, { status = 200, body = { merged = true }, raw = '{}' })

      github.merge_pull_request('acme', 'thing', 4, 'squash', function() end)

      assert.are.equal('PUT', captured_request.method)
      assert.are.equal('https://api.github.com/repos/acme/thing/pulls/4/merge', captured_request.url)
      assert.are.same({ merge_method = 'squash' }, captured_request.body)
    end)

    it('reports the GitHub reason when the merge is refused', function()
      respond_with(true, { status = 405, body = { message = 'Pull Request is not mergeable' }, raw = '{}' })

      local merged_ok, result
      github.merge_pull_request('acme', 'thing', 4, 'merge', function(value_ok, value)
        merged_ok, result = value_ok, value
      end)

      assert.is_false(merged_ok)
      assert.is_truthy(result.message:find('not mergeable', 1, true))
    end)
  end)

  describe('list_pull_requests', function()
    it('requests the given state from the pulls endpoint', function()
      respond_with(true, { status = 200, body = {}, raw = '[]' })

      github.list_pull_requests('acme', 'thing', 'all', function() end)

      assert.is_truthy(captured_request.url:find('repos/acme/thing/pulls', 1, true))
      assert.is_truthy(captured_request.url:find('state=all', 1, true))
    end)
  end)
  describe('get_pull_request', function()
    -- Merging fetches the pull request first, because the list endpoint does
    -- not compute `mergeable`. A wrong URL here would send every merge
    -- decision through the failure path.
    it('reads the single pull request endpoint', function()
      respond_with(true, { status = 200, body = { number = 12 }, raw = '{}' })

      github.get_pull_request('acme', 'thing', 12, function() end)

      assert.are.equal('https://api.github.com/repos/acme/thing/pulls/12', captured_request.url)
    end)

    it('reports the GitHub reason when the pull request cannot be read', function()
      respond_with(true, { status = 404, body = { message = 'Not Found' }, raw = '{}' })

      local read_ok, result
      github.get_pull_request('acme', 'thing', 12, function(value_ok, value)
        read_ok, result = value_ok, value
      end)

      assert.is_false(read_ok)
      assert.is_truthy(result.message:find('Not Found', 1, true))
    end)
  end)

  describe('list_issues', function()
    -- GitHub's issues endpoint also returns pull requests. Any entry with a
    -- `pull_request` key is one, and an issue list showing them would be wrong.
    it('filters out pull requests', function()
      local body = {
        { number = 1, title = 'A real issue' },
        { number = 2, title = 'A pull request', pull_request = { url = 'https://api.github.com/x' } },
        { number = 3, title = 'Another issue' },
      }

      -- `raw` derived from `body` rather than left as `[]`: it is only used in
      -- error messages today, but a fixture that disagrees with itself is a
      -- trap for whatever reads it next.
      respond_with(true, { status = 200, raw = vim.json.encode(body), body = body })

      local result
      github.list_issues('acme', 'thing', 'open', function(_, value)
        result = value
      end)

      assert.are.equal(2, #result)
      assert.are.equal(1, result[1].number)
      assert.are.equal(3, result[2].number)
    end)

    it('requests the given state and pages the results', function()
      respond_with(true, { status = 200, body = {}, raw = '[]' })

      github.list_issues('acme', 'thing', 'closed', function() end)

      assert.is_truthy(captured_request.url:find('state=closed', 1, true))
      assert.is_truthy(captured_request.url:find('repos/acme/thing/issues', 1, true))
      assert.is_truthy(captured_request.url:find('per_page=100&page=1', 1, true))
    end)

    it('passes a failure through without filtering it', function()
      respond_with(true, { status = 404, body = { message = 'Not Found' }, raw = '{}' })

      local list_ok, result
      github.list_issues('acme', 'thing', 'open', function(value_ok, value)
        list_ok, result = value_ok, value
      end)

      assert.is_false(list_ok)
      assert.is_truthy(result.message:find('Not Found', 1, true))
    end)
  end)

  describe('create_issue', function()
    it('posts the title and body', function()
      -- A realistic success shape. Without `html_url` the service treats the
      -- response as malformed, so the assertions below would have been
      -- checking the request of a call that reported failure.
      respond_with(true, { status = 201, body = { number = 5, html_url = 'https://github.com/acme/thing/issues/5' }, raw = '{}' })

      local created_ok
      github.create_issue('acme', 'thing', { title = 'Fix it', body = 'Please.' }, function(value_ok)
        created_ok = value_ok
      end)

      assert.is_true(created_ok)

      assert.are.equal('POST', captured_request.method)
      assert.are.equal('https://api.github.com/repos/acme/thing/issues', captured_request.url)
      assert.are.same({ title = 'Fix it', body = 'Please.' }, captured_request.body)
    end)

    -- The caller announces the new issue by concatenating both of these, so a
    -- success missing either would crash while reporting itself.
    it('rejects a success that carries no number or html_url', function()
      respond_with(true, { status = 201, body = { title = 'Fix it' }, raw = '{}' })

      local created_ok, result
      github.create_issue('acme', 'thing', { title = 'Fix it', body = '' }, function(value_ok, value)
        created_ok, result = value_ok, value
      end)

      assert.is_false(created_ok)
      assert.is_truthy(result.message:find('no `number` or `html_url`', 1, true))
    end)
  end)

  describe('set_issue_state', function()
    it('patches the state', function()
      respond_with(true, { status = 200, body = {}, raw = '{}' })

      github.set_issue_state('acme', 'thing', 7, 'closed', function() end)

      assert.are.equal('PATCH', captured_request.method)
      assert.are.equal('https://api.github.com/repos/acme/thing/issues/7', captured_request.url)
      assert.are.same({ state = 'closed' }, captured_request.body)
    end)
  end)

  describe('create_comment', function()
    -- GitHub models a pull request as an issue for commenting, which is why
    -- the path says `issues` even for a pull request number.
    it('posts to the issues comments endpoint', function()
      respond_with(true, { status = 201, body = {}, raw = '{}' })

      github.create_comment('acme', 'thing', 9, 'Looks good.', function() end)

      assert.are.equal('POST', captured_request.method)
      assert.are.equal('https://api.github.com/repos/acme/thing/issues/9/comments', captured_request.url)
      assert.are.same({ body = 'Looks good.' }, captured_request.body)
    end)
  end)
end)

describe('service.github pull_request_diff', function()
  local github = require('agitate.service.github')
  local http = require('agitate.service.http')
  local original_request
  local captured

  before_each(function()
    original_request = http.request
    captured = nil
  end)

  after_each(function()
    http.request = original_request
  end)

  ---Replaces the transport with one that answers immediately.
  local function respond_with(response)
    http.request = function(request, callback)
      captured = request

      callback(true, response)
    end
  end

  it('asks for the diff media type', function()
    respond_with({ status = 200, body = nil, raw = 'diff --git a/x b/x' })

    github.pull_request_diff('acme', 'agitate', 7, function() end)

    assert.are.equal('application/vnd.github.diff', captured.accept)
    assert.is_truthy(captured.url:find('repos/acme/agitate/pulls/7', 1, true))
  end)

  -- The response is not JSON, so it cannot go through `call`, which reports a
  -- nil body as a failure.
  it('hands back the raw diff rather than a decoded body', function()
    respond_with({ status = 200, body = nil, raw = 'diff --git a/x b/x' })

    local ok, result
    github.pull_request_diff('acme', 'agitate', 7, function(succeeded, value)
      ok, result = succeeded, value
    end)

    assert.is_true(ok)
    assert.are.equal('diff --git a/x b/x', result)
  end)

  -- GitHub answers 406 for a diff it will not generate, which is the one
  -- failure a user can still act on, by opening the pull request in a browser.
  it('reports a 406 as a diff too large to generate', function()
    respond_with({ status = 406, body = nil, raw = '' })

    local ok, result
    github.pull_request_diff('acme', 'agitate', 7, function(succeeded, value)
      ok, result = succeeded, value
    end)

    assert.is_false(ok)
    assert.is_true(result.too_large)
  end)

  it('reports any other status as a failure', function()
    respond_with({ status = 404, body = { message = 'Not Found' }, raw = '{"message":"Not Found"}' })

    local ok, result
    github.pull_request_diff('acme', 'agitate', 7, function(succeeded, value)
      ok, result = succeeded, value
    end)

    assert.is_false(ok)
    assert.is_truthy(result.message:find('Not Found', 1, true))
  end)
end)
