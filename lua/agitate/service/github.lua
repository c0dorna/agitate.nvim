local M = {}

local ok, agitate_error = pcall(require, 'agitate.error')
if not ok then
  local message = require('agitate.const.error').import
  vim.notify(message, vim.log.levels.ERROR)
  error(message, 0)
end

local http_ok, http_or_err = pcall(require, 'agitate.service.http')
if not http_ok then
  agitate_error.throw(http_or_err)
  error(http_or_err, 0)
end

local types_ok, types_or_err = pcall(require, 'agitate.types.github')
if not types_ok then
  agitate_error.throw(types_or_err)
  error(types_or_err, 0)
end

local http = http_or_err
local util = require('agitate.util')

---GitHub's hard ceiling for a page of results.
local PER_PAGE = 100

---How many pages a list command will walk before reporting a truncated list.
local MAX_PAGES = 10

---Builds a readable message from a GitHub error response.
---
---GitHub reports a failure in two layers: a top level `message` describing
---what went wrong, and an optional `errors` array explaining which field
---caused it. The second layer carries the part a user can act on, such as
---`name already exists on this account`, so both are surfaced.
---@param action string What was being attempted, phrased to follow "could not"
---@param response HttpResponse The response that failed
---@return string
function M.describe_failure(action, response)
  -- A JSON body is usually an object, but a proxy or a malformed endpoint can
  -- return a bare number or string, and indexing one of those throws while
  -- trying to format the very error being reported.
  local body = type(response.body) == 'table' and response.body or {}
  local reasons = {}

  if body.message then
    reasons[#reasons + 1] = body.message
  end

  for _, err in ipairs(body.errors or {}) do
    reasons[#reasons + 1] = err.message or vim.inspect(err)
  end

  if #reasons == 0 then
    reasons[#reasons + 1] = response.raw ~= '' and response.raw or 'GitHub gave no reason.'
  end

  return 'GitHub could not ' .. action .. '.\nHTTP ' .. response.status .. ': ' .. table.concat(reasons, '\n')
end

---Performs a request and hands back the decoded body on the expected status.
---
---Every GitHub endpoint Agitate uses has the same shape: succeed on one
---status, otherwise explain what went wrong. Sharing that keeps the handling
---in one place rather than repeating it once per endpoint.
---
---@param request table `{ path, method, body, capture_header }`, as `http.request` takes them
---@param action string What was being attempted, phrased to follow "could not"
---@param expected number The status that means success
---@param callback fun(ok: boolean, result: table|AgitateError, response: HttpResponse|nil) Completion handler
function M.call(request, action, expected, callback)
  http.request({
    url = http.github_url(request.path),
    method = request.method,
    body = request.body,
    capture_header = request.capture_header,
  }, function(request_ok, response)
    if not request_ok then
      return callback(false, response)
    end

    if response.status ~= expected then
      return callback(false, { message = M.describe_failure(action, response) })
    end

    -- `== nil` rather than falsey: `false` is valid JSON and decodes to a
    -- Lua false, which a truthiness test would reject as "not JSON".
    if response.body == nil then
      return callback(false, { message = 'service.github -- Error: expected JSON from `' .. request.path .. '`.\nRaw response: ' .. response.raw })
    end

    -- The response rides along as a third value for the callers that asked for
    -- a header: `capture_header` puts it on the response, and the body alone
    -- would leave it unreachable.
    callback(true, response.body, response)
  end)
end

---Performs a plain GET, succeeding on 200.
---@param path string
---@param action string
---@param callback fun(ok: boolean, result: table|AgitateError)
function M.get(path, action, callback)
  M.call({ path = path }, action, 200, callback)
end

---Determines whether a name belongs to an organization rather than a user.
---
---A 404 is the ordinary answer for a personal account, not a failure, so it
---resolves to `false` rather than an error. Anything else, an expired token
---or a rate limit for instance, is reported, because silently treating it as
---"not an organization" would create the repository in the wrong place.
---@param name string The user or organization name to test
---@param callback fun(ok: boolean, result: boolean|AgitateError) Completion handler
function M.is_organization(name, callback)
  http.request({
    url = http.github_url('orgs/' .. name),
  }, function(request_ok, response)
    if not request_ok then
      return callback(false, response)
    end

    -- A 200 alone is not enough. The transport reports `body = nil` when the
    -- response was not JSON, which a proxy or an outage page can produce, and
    -- treating that as an organization would create the repository under
    -- `orgs/<name>` on the strength of an HTML error page.
    if response.status == 200 then
      -- `== nil` rather than falsey: `false` is valid JSON and decodes to a
      -- Lua false, which a truthiness test would reject as "not JSON".
      if response.body == nil then
        return callback(false, {
          message = 'service.github.is_organization -- Error: expected JSON from the organization lookup.\nRaw response: ' .. response.raw,
        })
      end

      return callback(true, true)
    end

    if response.status == 404 then
      return callback(true, false)
    end

    callback(false, { message = M.describe_failure('look up `' .. name .. '`', response) })
  end)
end

---Reports whether a repository is visible without a credential.
---
---Asked anonymously on purpose: the caller is deciding whether it needs a
---credential at all, and resolving one to find out would be the prompt it is
---trying to avoid.
---
---Three answers, not two. A private repository and one that does not exist
---both answer 404 to a request carrying nothing, so "not public" is as much as
---this can say about either. Anything else, a rate limit or an outage page,
---is reported as not known, because treating it as private sends the caller
---looking for a credential and treating it as public clones without one.
---@param owner string
---@param repository string
---@param callback fun(known: boolean, public: boolean) `known` is false when the lookup itself could not answer
function M.is_public(owner, repository, callback)
  http.request({
    url = http.github_url('repos/' .. owner .. '/' .. repository),
    anonymous = true,
  }, function(request_ok, response)
    if not request_ok then
      return callback(false, false)
    end

    if response.status == 404 then
      return callback(true, false)
    end

    if response.status ~= 200 then
      return callback(false, false)
    end

    -- `body == nil` is the transport's way of saying the response was not
    -- JSON, which a proxy or a captive portal produces with a 200. Reading
    -- that as public would clone a private repository with no credential.
    if type(response.body) ~= 'table' then
      return callback(false, false)
    end

    callback(true, response.body.private ~= true)
  end)
end

---Creates a new remote repository on GitHub.
---@param options CreateRepositoryOptions Where and what to create
---@param callback fun(ok: boolean, result: GitHubNewRepoSuccessResponse|AgitateError) Completion handler
function M.create_repository(options, callback)
  M.call(
    {
      path = options.path .. '/repos',
      method = 'POST',
      body = {
        name = options.name,
        private = options.is_private,
      },
    },
    'create the repository `' .. options.name .. '`',
    201,
    function(created_ok, result)
      if not created_ok then
        return callback(false, result)
      end

      -- Type checked: the transport allows any JSON type, so a valid but
      -- unexpected body such as a bare string would raise on indexing rather
      -- than be reported as a malformed success.
      if type(result) ~= 'table' or not result.html_url then
        return callback(false, {
          message = 'service.github.create_repository -- Error: GitHub reported success but returned no `html_url`.',
        })
      end

      callback(true, result)
    end
  )
end

---Changes the visibility of an existing repository.
---@param owner string The user or organization owning the repository
---@param repository string The repository name
---@param is_private boolean `true` makes the repository private, `false` public
---@param callback fun(ok: boolean, result: table|AgitateError) Completion handler
function M.set_repository_visibility(owner, repository, is_private, callback)
  M.call({
    path = 'repos/' .. owner .. '/' .. repository,
    method = 'PATCH',
    body = { private = is_private },
  }, 'change the visibility of `' .. owner .. '/' .. repository .. '`', 200, callback)
end

---Lists the names of every available `.gitignore` template.
---@param callback fun(ok: boolean, result: string[]|AgitateError)
function M.list_gitignore_templates(callback)
  M.get('gitignore/templates', 'list the gitignore templates', callback)
end

---Fetches one `.gitignore` template.
---@param name string The template name, as returned by `list_gitignore_templates`
---@param callback fun(ok: boolean, result: table|AgitateError)
function M.get_gitignore_template(name, callback)
  -- Encoded: GitHub has a `C++` template, and a name containing `#` or a
  -- space would change which endpoint is reached rather than failing visibly.
  M.get('gitignore/templates/' .. util.encode_path_segment(name), 'fetch the gitignore template `' .. name .. '`', callback)
end

---Lists the licenses GitHub can supply.
---@param callback fun(ok: boolean, result: table[]|AgitateError)
function M.list_licenses(callback)
  M.get('licenses', 'list the available licenses', callback)
end

---Fetches one license, including its full text.
---@param key string The license key, such as `mit`
---@param callback fun(ok: boolean, result: table|AgitateError)
function M.get_license(key, callback)
  M.get('licenses/' .. util.encode_path_segment(key), 'fetch the license `' .. key .. '`', callback)
end

---Fetches every page of a list endpoint.
---
---GitHub caps a page at 100 regardless of what is asked for, so a single
---request silently truncates any longer list. Pages until a short page comes
---back, which is how the API signals the end.
---
---Bounded at `MAX_PAGES`. A repository large enough to hit that is possible,
---and stopping silently would read as "this is everything", so hitting the
---bound notifies the user. It is not signalled to the caller: the result is
---still `ok` with a partial list, because every caller wants to display what
---it has rather than fail.
---@param path string An API path, with or without an existing query string
---@param action string
---@param callback fun(ok: boolean, result: table[]|AgitateError)
function M.get_all(path, action, callback)
  local collected = {}
  local separator = path:find('?', 1, true) and '&' or '?'

  local function fetch(page)
    M.get(path .. separator .. 'per_page=' .. PER_PAGE .. '&page=' .. page, action, function(page_ok, result)
      if not page_ok then
        return callback(false, result)
      end

      -- An object such as `{ "message": ... }` is a table with no array part,
      -- so it read as a short page and came back as `ok` with an empty list.
      -- An empty JSON array is also an empty table, hence the `next` check
      -- rather than a length one.
      if type(result) ~= 'table' or (next(result) ~= nil and result[1] == nil) then
        return callback(false, {
          message = 'service.github -- Error: expected a list from `' .. path .. '`, got ' .. vim.inspect(result, { newline = ' ', indent = '' }):sub(1, 200),
        })
      end

      for _, item in ipairs(result) do
        collected[#collected + 1] = item
      end

      if #result < PER_PAGE then
        return callback(true, collected)
      end

      if page >= MAX_PAGES then
        vim.notify('Agitate: showing the first ' .. #collected .. ' results only, there are more.', vim.log.levels.WARN)

        return callback(true, collected)
      end

      fetch(page + 1)
    end)
  end

  fetch(1)
end

---Fetches the comments on an issue or pull request.
---
---GitHub models a pull request as an issue for conversation comments, so this
---one function serves both and neither feature needs its own.
---@param owner string
---@param repository string
---@param number number The issue or pull request number
---@param callback fun(ok: boolean, result: table[]|AgitateError)
function M.list_comments(owner, repository, number, callback)
  M.get_all('repos/' .. owner .. '/' .. repository .. '/issues/' .. number .. '/comments', 'read the comments on #' .. number, callback)
end

---Fetches a repository, which is how the default branch is discovered.
---@param owner string
---@param repository string
---@param callback fun(ok: boolean, result: table|AgitateError)
function M.get_repository(owner, repository, callback)
  M.get('repos/' .. owner .. '/' .. repository, 'read `' .. owner .. '/' .. repository .. '`', callback)
end

---Adds a comment to an issue or a pull request.
---
---GitHub models a pull request as an issue for commenting, so both go through
---this one endpoint and neither needs its own.
---@param owner string
---@param repository string
---@param number number The issue or pull request number
---@param body string The comment text
---@param callback fun(ok: boolean, result: table|AgitateError)
function M.create_comment(owner, repository, number, body, callback)
  M.call({
    path = 'repos/' .. owner .. '/' .. repository .. '/issues/' .. number .. '/comments',
    method = 'POST',
    body = { body = body },
  }, 'comment on `' .. owner .. '/' .. repository .. '#' .. number .. '`', 201, callback)
end

---Lists the pull requests of a repository.

---Lists the issues of a repository.
---
---GitHub's issues endpoint also returns pull requests, which is a long
---standing quirk of the API rather than something the caller asked for. Any
---entry carrying a `pull_request` key is one, and is filtered out here so an
---issue list is only issues.
---@param owner string
---@param repository string
---@param state string `open`, `closed` or `all`
---@param callback fun(ok: boolean, result: table[]|AgitateError)
function M.list_pull_requests(owner, repository, state, callback)
  M.get_all('repos/' .. owner .. '/' .. repository .. '/pulls?state=' .. state, 'list the pull requests of `' .. owner .. '/' .. repository .. '`', callback)
end

---Fetches a single pull request.
---
---The list endpoint omits `mergeable` and `mergeable_state`; only the single
---pull request endpoint computes them, which is why merging fetches first.

function M.list_issues(owner, repository, state, callback)
  M.get_all(
    'repos/' .. owner .. '/' .. repository .. '/issues?state=' .. state,
    'list the issues of `' .. owner .. '/' .. repository .. '`',
    function(list_ok, result)
      if not list_ok then
        return callback(false, result)
      end

      local issues = {}

      for _, entry in ipairs(result) do
        if not entry.pull_request then
          issues[#issues + 1] = entry
        end
      end

      callback(true, issues)
    end
  )
end

---Fetches a single issue.
---@param owner string
---@param repository string
---@param number number
---@param callback fun(ok: boolean, result: table|AgitateError)
function M.get_pull_request(owner, repository, number, callback)
  M.get('repos/' .. owner .. '/' .. repository .. '/pulls/' .. number, 'read pull request #' .. number, callback)
end

---Opens a new pull request.
---@param owner string
---@param repository string
---@param pull table `{ title = string, body = string, head = string, base = string }`
---@param callback fun(ok: boolean, result: table|AgitateError)
function M.create_pull_request(owner, repository, pull, callback)
  M.call({
    path = 'repos/' .. owner .. '/' .. repository .. '/pulls',
    method = 'POST',
    body = {
      title = pull.title,
      body = pull.body,
      head = pull.head,
      base = pull.base,
    },
  }, 'open a pull request on `' .. owner .. '/' .. repository .. '`', 201, callback)
end

---Merges a pull request.
---@param owner string
---@param repository string
---@param number number
---@param method string `merge`, `squash` or `rebase`
---@param callback fun(ok: boolean, result: table|AgitateError)
function M.merge_pull_request(owner, repository, number, method, callback)
  M.call({
    path = 'repos/' .. owner .. '/' .. repository .. '/pulls/' .. number .. '/merge',
    method = 'PUT',
    body = { merge_method = method },
  }, 'merge pull request #' .. number, 200, callback)
end

function M.get_issue(owner, repository, number, callback)
  M.get('repos/' .. owner .. '/' .. repository .. '/issues/' .. number, 'read issue #' .. number, function(read_ok, result)
    if not read_ok then
      return callback(false, result)
    end

    -- A 200 guarantees valid JSON, not an object. Passing a decoded string or
    -- boolean through would defer the failure to the renderer, which indexes
    -- `title`, `state` and `user`.
    if type(result) ~= 'table' then
      return callback(false, { message = 'service.github.get_issue -- Error: expected an object for issue #' .. number .. '.' })
    end

    callback(true, result)
  end)
end

---Opens a new issue.
---@param owner string
---@param repository string
---@param issue table `{ title = string, body = string }`
---@param callback fun(ok: boolean, result: table|AgitateError)
function M.create_issue(owner, repository, issue, callback)
  M.call(
    {
      path = 'repos/' .. owner .. '/' .. repository .. '/issues',
      method = 'POST',
      body = { title = issue.title, body = issue.body },
    },
    'open an issue on `' .. owner .. '/' .. repository .. '`',
    201,
    function(created_ok, result)
      if not created_ok then
        return callback(false, result)
      end

      -- The caller reports the new issue by concatenating both of these, so a
      -- success missing either would crash while announcing itself.
      -- Type checked: the transport allows any JSON type, so a valid body that
      -- decoded to a string or a boolean would raise on the index rather than be
      -- reported as the malformed success it is. `create_repository` already does
      -- this; the two are the same check.
      if type(result) ~= 'table' or not result.number or not result.html_url then
        return callback(false, {
          message = 'service.github.create_issue -- Error: GitHub reported success but returned no `number` or `html_url`.',
        })
      end

      callback(true, result)
    end
  )
end

---Opens or closes an issue.
---@param owner string
---@param repository string
---@param number number
---@param state string `open` or `closed`
---@param callback fun(ok: boolean, result: table|AgitateError)
function M.set_issue_state(owner, repository, number, state, callback)
  M.call({
    path = 'repos/' .. owner .. '/' .. repository .. '/issues/' .. number,
    method = 'PATCH',
    body = { state = state },
  }, (state == 'closed' and 'close' or 'reopen') .. ' issue #' .. number, 200, callback)
end

---Opens or closes a pull request.
---
---Separate from `set_issue_state` despite the identical body. The issues
---endpoint does accept a pull request number, but it answers with the issue
---representation, which carries neither the `merged` flag nor the head and
---base refs, so a caller reading the result back cannot tell what it acted
---on.
---@param owner string
---@param repository string
---@param number number The pull request number
---@param state string `closed` or `open`
---@param callback fun(ok: boolean, result: table|AgitateError)
function M.set_pull_request_state(owner, repository, number, state, callback)
  M.call({
    path = 'repos/' .. owner .. '/' .. repository .. '/pulls/' .. number,
    method = 'PATCH',
    body = { state = state },
  }, (state == 'closed' and 'close' or 'reopen') .. ' pull request #' .. number, 200, callback)
end

---Submits a review verdict on a pull request.
---
---201 would be the obvious status for something created, but GitHub answers a
---submitted review with 200.
---@param owner string
---@param repository string
---@param number number The pull request number
---`commit_id` is what binds the verdict to a commit. Without it GitHub
---attaches the review to whatever the head is when the request lands, which
---is not necessarily what the reviewer read.
---@param review table `{ event = string, body = string|nil, commit_id = string|nil }`
---@param callback fun(ok: boolean, result: table|AgitateError)
function M.create_review(owner, repository, number, review, callback)
  M.call({
    path = 'repos/' .. owner .. '/' .. repository .. '/pulls/' .. number .. '/reviews',
    method = 'POST',
    body = { event = review.event, body = review.body, commit_id = review.commit_id },
  }, 'review pull request #' .. number, 200, callback)
end

---Fetches a pull request as a unified diff.
---
---Deliberately not through `M.call`: the response is not JSON, so `body` is
---nil and `raw` carries the diff, which `call` reports as a failure. The same
---direct route `is_organization` takes, for the same kind of reason.
---
---The transport normalises line endings, so the diff of a file with CRLF
---endings arrives without its carriage returns. Harmless for reading it, which
---is all this is for, but what comes back is not a patch to apply.
---@param owner string
---@param repository string
---@param number number
---@param callback fun(ok: boolean, result: string|AgitateError|table) The diff,
---or an error. A diff GitHub refuses to generate comes back as
---`{ too_large = true }`, which the caller reports with the web URL.
function M.pull_request_diff(owner, repository, number, callback)
  http.request({
    url = http.github_url('repos/' .. owner .. '/' .. repository .. '/pulls/' .. number),
    accept = 'application/vnd.github.diff',
  }, function(request_ok, response)
    if not request_ok then
      return callback(false, response)
    end

    if response.status == 200 then
      return callback(true, response.raw)
    end

    -- GitHub answers 406 for a diff it will not generate, which is usually one
    -- too large. There is nothing to retry and nothing to fix, so the caller
    -- is told what it is rather than handed a status code.
    if response.status == 406 then
      return callback(false, { too_large = true })
    end

    callback(false, { message = M.describe_failure('read the diff of #' .. number, response) })
  end)
end

return M
