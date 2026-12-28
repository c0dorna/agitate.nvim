local M = {}

local ok, agitate_error = pcall(require, 'agitate.error')
if not ok then
  local message = require('agitate.const.error').import
  vim.notify(message, vim.log.levels.ERROR)
  error(message, 0)
end

local util_ok, util_or_err = pcall(require, 'agitate.util')
if not util_ok then
  agitate_error.throw(util_or_err)
  error(util_or_err, 0)
end

local github_ok, github_or_err = pcall(require, 'agitate.service.github')
if not github_ok then
  agitate_error.throw(github_or_err)
  error(github_or_err, 0)
end

local util = util_or_err
local github = github_or_err

local editor = require('agitate.ui.buffer')
local list = require('agitate.ui.list')
local document = require('agitate.ui.document')
local parse_args = require('agitate.parse_args')

local MERGE_METHODS = { merge = true, squash = true, rebase = true }

---Verdicts GitHub refuses without a body, and how to name them in the refusal.
---
---`APPROVE` is the exception: an approval with nothing to add is the common
---case. GitHub answers 422 for the other two, which would arrive after the
---review has been written and take the text with it.
local BODY_REQUIRED = {
  REQUEST_CHANGES = 'requesting changes',
  COMMENT = 'a review comment',
}

---The verdicts offered in the picker, in the order they are offered.
---
---`Comment` first, as GitHub's own review widget has it. Most `vim.ui.select`
---frontends start with the cursor on the first item, and an approval needs no
---body, so leading with `Approve` would put a submitted approval two
---keystrokes from an accidental one.
local REVIEW_LABELS = { 'Comment', 'Approve', 'Request changes' }

---What GitHub calls each of those verdicts.
local REVIEW_EVENTS = {
  ['Approve'] = 'APPROVE',
  ['Request changes'] = 'REQUEST_CHANGES',
  ['Comment'] = 'COMMENT',
}

---How each verdict reads once it has been submitted.
local REVIEW_SUBMITTED = {
  APPROVE = 'Approved',
  REQUEST_CHANGES = 'Requested changes on',
  COMMENT = 'Commented on',
}

---States GitHub reports that mean a merge would not go through.
---
---`clean` and `has_hooks` are mergeable. `unstable` means required checks are
---failing but the merge is still permitted, which is a judgement call rather
---than a blocker, so it asks rather than refuses. Everything here is a refusal.
local BLOCKED_STATES = {
  dirty = 'it has conflicts',
  blocked = 'a required review or check is missing',
  behind = 'the branch is behind its base and the repository requires it to be up to date',
  draft = 'it is still a draft',
}

---Resolves the repository and token every pull request command needs.
---@param parameters table<string, string>
---@return table|nil context
---@return string|nil reason
local function context(parameters, callback)
  local options = require('agitate.config').options
  local token = options.github_access_token

  if not token then
    return callback(nil, 'undefined GitHub access token')
  end

  -- Nothing to learn from the remote when both are named, and reading it
  -- anyway runs git outside a checkout for no answer.
  if parameters['-u'] and parameters['-r'] then
    return callback({ token = token, owner = parameters['-u'], repository = parameters['-r'] })
  end

  util.origin_repository(function(origin_owner, origin_repository)
    local owner = parameters['-u'] or origin_owner or options.github_username
    local repository = parameters['-r'] or origin_repository

    if not owner or not repository then
      return callback(
        nil,
        'could not determine which repository to use.' .. '\nPass `-u` and `-r`, or run this inside a repository whose `origin` points at GitHub.'
      )
    end

    callback({ token = token, owner = owner, repository = repository })
  end)
end

---Parses arguments and resolves the context, reporting either failure.
---@param flags string[]
---@param optional_parameters string[]|nil
---@param command string
---@param callback fun(context: table, parameters: table<string, string>)
local function prepare(flags, optional_parameters, command, callback)
  local parameters, leftover, incomplete = parse_args(flags, optional_parameters)

  -- Without this, `:AgitatePrMerge -n` reports nothing and falls back to the
  -- defaults, which for a merge means acting on a pull request nobody named.
  if #incomplete > 0 then
    return agitate_error.throw(command .. ' -- Error: missing a value for ' .. table.concat(incomplete, ' '))
  end

  if #leftover > 0 then
    return agitate_error.throw(command .. ' -- Error: unrecognised arguments: ' .. table.concat(leftover, ' '))
  end

  context(parameters, function(resolved, reason)
    if not resolved then
      return agitate_error.throw(command .. ' -- Error: ' .. reason)
    end

    callback(resolved, parameters)
  end)
end

---Reads a pull request number, reporting anything that is not one.
---@param value string|nil
---@param command string
---@return number|nil
local function pull_number(value, command)
  -- A missing flag and a malformed one are different mistakes, and "expected
  -- a positive number, got `nil`" does not tell the user to pass `-n`.
  if value == nil or value == '' then
    agitate_error.throw(command .. ' -- Error: no pull request number given. Pass `-n <number>`.')

    return nil
  end

  local number = tonumber(value)

  -- Pull request numbers are positive integers. `3.14`, `0` and `-1` all
  -- survive `tonumber` and would build a path GitHub cannot answer.
  if not number or number < 1 or number % 1 ~= 0 then
    agitate_error.throw(command .. ' -- Error: expected a positive pull request number, got `' .. tostring(value) .. '`')

    return nil
  end

  return number
end

---Decides whether a review verdict can be submitted with the body given.
---
---Kept pure, like `_plan_merge`, so the rule can be tested without a network.
---@param event string `APPROVE`, `REQUEST_CHANGES` or `COMMENT`
---@param body string
---@return boolean ok
---@return string|nil reason
function M._plan_review(event, body)
  local requirement = BODY_REQUIRED[event]

  -- `%S` rather than a comparison with the empty string: a buffer the user
  -- opened and left alone still holds a newline, and GitHub counts that as no
  -- body at all.
  if requirement and not body:find('%S') then
    return false, requirement .. ' needs a body'
  end

  return true
end

---Decides whether a pull request can be merged, and what to warn about.
---
---Kept pure so the rules can be tested without a repository or a network. The
---distinction that matters: a state GitHub reports as blocked is a refusal,
---while failing checks on an otherwise mergeable branch is the user's call.
---@param pull table The pull request, as GitHub returns it
---@return table decision `{ allowed = boolean, reason = string|nil, warning = string|nil }`
function M._plan_merge(pull)
  if pull.merged then
    return { allowed = false, reason = 'it is already merged' }
  end

  if pull.state ~= 'open' then
    return { allowed = false, reason = 'it is ' .. tostring(pull.state) }
  end

  -- The canonical draft flag, checked before `mergeable_state`. A draft whose
  -- state GitHub reports as something other than `draft` would otherwise reach
  -- the confirmation prompt.
  if pull.draft then
    return { allowed = false, reason = 'it is still a draft' }
  end

  local blocked = BLOCKED_STATES[pull.mergeable_state]

  if blocked then
    return { allowed = false, reason = blocked }
  end

  if pull.mergeable == false then
    return { allowed = false, reason = 'GitHub reports it as not mergeable' }
  end

  -- `mergeable` is nil while GitHub is still computing it, which it does
  -- asynchronously. Treating an unknown as permission is how a surprise
  -- conflict gets forced through, so it is a refusal rather than a default.
  if pull.mergeable == nil then
    return { allowed = false, reason = 'GitHub has not finished checking whether it can be merged, try again shortly' }
  end

  if pull.mergeable_state == 'unstable' then
    return { allowed = true, warning = 'Required checks are failing or still running.' }
  end

  return { allowed = true }
end

---Opens the view for one pull request.
---@param resolved table
---@param number number
local function view(resolved, number)
  github.get_pull_request(resolved.token, resolved.owner, resolved.repository, number, function(pull_ok, pull)
    if not pull_ok then
      return agitate_error.throw(pull)
    end

    github.list_comments(resolved.token, resolved.owner, resolved.repository, number, function(comments_ok, comments)
      document.open(
        'agitate://pr/' .. resolved.owner .. '/' .. resolved.repository .. '/' .. number,
        document.render(pull, comments_ok and comments or nil, {
          '- Base: ' .. tostring((pull.base or {}).ref or 'unknown'),
          '- Head: ' .. tostring((pull.head or {}).ref or 'unknown'),
        })
      )

      if not comments_ok then
        vim.notify('Could not load the comments for #' .. number .. '.', vim.log.levels.WARN)
      end
    end)
  end)
end

---Open a new pull request
---@param optional_parameters? string[] `-H` head branch, `-B` base branch,
---`-u` owner and `-r` repository, in that order if passed positionally. Head
---defaults to the current branch and base to the repository's default branch.
function M.Create(optional_parameters)
  -- `-H` first: `parse_args` fills declared flags positionally in declaration
  -- order, so declaring the base first made `:AgitatePrCreate feature` set the
  -- base to `feature` and open the pull request in the opposite direction.
  prepare({ '-H', '-B', '-u', '-r' }, optional_parameters, 'core.pr.Create', function(resolved, parameters)
    if parameters['-H'] then
      return M._create(resolved, parameters, parameters['-H'])
    end

    util.current_branch(function(branch)
      if not branch then
        return agitate_error.throw('core.pr.Create -- Error: could not determine the branch to open from. Pass `-H`.')
      end

      M._create(resolved, parameters, branch)
    end)
  end)
end

---Opens the editor for a new pull request, with the head already resolved.
---@param resolved table
---@param parameters table<string, string>
---@param head string
function M._create(resolved, parameters, head)
  do
    ---Strips an `owner:` prefix that names this repository's own owner.
    ---
    ---GitHub accepts a qualified head such as `octocat:feature` for a cross
    ---repository pull request, and tolerates it for a same repository one. The
    ---self merge check compared the raw string, so `acme:main` onto `main` in
    ---acme's own repository slipped past it.
    ---@param reference string
    ---@return string
    local function local_branch(reference)
      return (reference:gsub('^' .. vim.pesc(resolved.owner) .. ':', ''))
    end

    local function compose(base)
      if local_branch(head) == local_branch(base) then
        return agitate_error.throw('core.pr.Create -- Error: the head and base branches are both `' .. base .. '`.')
      end

      editor.open({
        -- Repository qualified so two repositories do not collide on one
        -- buffer name.
        name = 'agitate://pr/' .. resolved.owner .. '/' .. resolved.repository .. '/new',
        help = {
          head .. ' into ' .. base,
          'First line is the title, the rest is the body.',
          'Write the buffer to submit, `:q!` to abandon.',
        },
      }, function(title, body, finish)
        github.create_pull_request(resolved.token, resolved.owner, resolved.repository, {
          title = title,
          body = body,
          head = head,
          base = base,
        }, function(created_ok, pull)
          finish(created_ok)

          if not created_ok then
            return agitate_error.throw(pull)
          end

          -- Both are concatenated into the message, so a payload missing
          -- either would raise while announcing the success.
          if not pull.number or not pull.html_url then
            return agitate_error.throw('core.pr.Create -- Error: GitHub reported success but returned no `number` or `html_url`.')
          end

          vim.notify('Opened #' .. pull.number .. ': ' .. pull.html_url, vim.log.levels.INFO)
        end)
      end)
    end

    if parameters['-B'] then
      return compose(parameters['-B'])
    end

    -- The default branch is a property of the repository, not something to
    -- guess at. `main` and `master` are both still common.
    github.get_repository(resolved.token, resolved.owner, resolved.repository, function(repository_ok, repository)
      if not repository_ok then
        return agitate_error.throw(repository)
      end

      -- `compose` builds strings from this, so a payload without it would
      -- error while formatting rather than say what went wrong.
      if not repository.default_branch then
        return agitate_error.throw(
          'core.pr.Create -- Error: GitHub returned no default branch for `'
            .. resolved.owner
            .. '/'
            .. resolved.repository
            .. '`. Pass `-B` to name the base branch explicitly.'
        )
      end

      compose(repository.default_branch)
    end)
  end
end

---List the pull requests of a repository
---@param optional_parameters? string[] `-s` state, `-u` owner, `-r` repository.
function M.List(optional_parameters)
  prepare({ '-s', '-u', '-r' }, optional_parameters, 'core.pr.List', function(resolved, parameters)
    local state = parameters['-s'] or 'open'

    if state ~= 'open' and state ~= 'closed' and state ~= 'all' then
      return agitate_error.throw('core.pr.List -- Error: `-s` expects `open`, `closed` or `all`, got `' .. state .. '`')
    end

    github.list_pull_requests(resolved.token, resolved.owner, resolved.repository, state, function(list_ok, pulls)
      if not list_ok then
        return agitate_error.throw(pulls)
      end

      list.open({
        name = 'agitate://prs/' .. resolved.owner .. '/' .. resolved.repository,
        entries = pulls,
        help = {
          '<CR> view   o open in browser   c comment   m merge   q quit',
        },
        keymaps = {
          ['<CR>'] = function(entry)
            view(resolved, entry.number)
          end,
          ['o'] = function(entry)
            local opened, reason = util.open_url(entry.html_url)

            if not opened then
              return agitate_error.throw('core.pr.List -- Error: #' .. tostring(entry.number) .. ': ' .. tostring(reason))
            end
          end,
          ['c'] = function(entry)
            M._comment(resolved, entry.number)
          end,
          ['m'] = function(entry)
            M._merge(resolved, entry.number, 'merge')
          end,
        },
      })
    end)
  end)
end

---View a single pull request
---@param optional_parameters? string[] `-n` number, `-u` owner, `-r` repository.
function M.View(optional_parameters)
  prepare({ '-n', '-u', '-r' }, optional_parameters, 'core.pr.View', function(resolved, parameters)
    local number = pull_number(parameters['-n'], 'core.pr.View')

    if number then
      view(resolved, number)
    end
  end)
end

---Adds a comment to a pull request, given an already resolved context.
---@param resolved table
---@param number number
function M._comment(resolved, number)
  editor.open({
    name = 'agitate://pr/' .. resolved.owner .. '/' .. resolved.repository .. '/' .. number .. '/comment',
    -- `raw` because a comment has no title. Without it the buffer went through
    -- the title split, which trimmed the first line and collapsed the blank
    -- line after it, contradicting the help text below.
    raw = true,
    help = {
      'Write your comment. The first line is not treated specially here.',
      'Write the buffer to submit, `:q!` to abandon.',
    },
  }, function(_, text, finish)
    github.create_comment(resolved.token, resolved.owner, resolved.repository, number, text, function(commented_ok, comment)
      finish(commented_ok)

      if not commented_ok then
        return agitate_error.throw(comment)
      end

      vim.notify('Commented on #' .. number .. '.', vim.log.levels.INFO)
    end)
  end)
end

---Merges a pull request, given an already resolved context.
---
---Fetches it first, because the list endpoint does not compute `mergeable`,
---and refuses rather than letting GitHub reject the request, so the reason is
---reported before anything is sent.
---@param resolved table
---@param number number
---@param method string
function M._merge(resolved, number, method)
  github.get_pull_request(resolved.token, resolved.owner, resolved.repository, number, function(pull_ok, pull)
    if not pull_ok then
      return agitate_error.throw(pull)
    end

    local decision = M._plan_merge(pull)

    if not decision.allowed then
      return agitate_error.throw('core.pr.Merge -- Error: cannot merge #' .. number .. ' because ' .. decision.reason .. '.')
    end

    local prompt = 'Merge #'
      .. number
      .. ' ('
      .. tostring(pull.title)
      .. ')'
      .. '\n'
      .. tostring((pull.head or {}).ref)
      .. ' into '
      .. tostring((pull.base or {}).ref)
      .. ' using the '
      .. method
      .. ' method?'

    if decision.warning then
      prompt = prompt .. '\n\n' .. decision.warning
    end

    if vim.fn.confirm(prompt, '&Merge\n&Cancel', 2, 'Question') ~= 1 then
      return vim.notify('Merge cancelled.', vim.log.levels.INFO)
    end

    github.merge_pull_request(resolved.token, resolved.owner, resolved.repository, number, method, function(merged_ok, result)
      if not merged_ok then
        return agitate_error.throw(result)
      end

      vim.notify('Merged #' .. number .. '. ' .. tostring(result.message or ''), vim.log.levels.INFO)
    end)
  end)
end

---Comment on a pull request
---@param optional_parameters? string[] `-n` number, `-u` owner, `-r` repository.
function M.Comment(optional_parameters)
  prepare({ '-n', '-u', '-r' }, optional_parameters, 'core.pr.Comment', function(resolved, parameters)
    local number = pull_number(parameters['-n'], 'core.pr.Comment')

    if number then
      M._comment(resolved, number)
    end
  end)
end

---Merge a pull request
---@param optional_parameters? string[] `-n` number, `-m` merge method
---(`merge`, `squash` or `rebase`, defaulting to `merge`), `-u` owner, `-r` repository.
function M.Merge(optional_parameters)
  prepare({ '-n', '-m', '-u', '-r' }, optional_parameters, 'core.pr.Merge', function(resolved, parameters)
    local number = pull_number(parameters['-n'], 'core.pr.Merge')

    if not number then
      return
    end

    local method = parameters['-m'] or 'merge'

    if not MERGE_METHODS[method] then
      return agitate_error.throw('core.pr.Merge -- Error: `-m` expects `merge`, `squash` or `rebase`, got `' .. method .. '`')
    end

    M._merge(resolved, number, method)
  end)
end

---Sets the state of a pull request, given an already resolved context.
---
---Reports the state GitHub answered with rather than the one that was asked
---for. Closing an already closed pull request answers 200 and changes nothing,
---and "Closed #7" would then claim an action that never happened.
---@param resolved table
---@param number number
---@param state string `closed` or `open`
local function set_state(resolved, number, state)
  github.set_pull_request_state(resolved.token, resolved.owner, resolved.repository, number, state, function(state_ok, pull)
    if not state_ok then
      return agitate_error.throw(pull)
    end

    vim.notify('#' .. number .. ' is now ' .. (pull.state or state) .. '.', vim.log.levels.INFO)
  end)
end

---Closes a pull request, given an already resolved context.
---
---Separate from `Close` so the list buffer can act on the entry under the
---cursor without going back through argument parsing, as `core.issue` does.
---@param resolved table
---@param number number
function M._close(resolved, number)
  set_state(resolved, number, 'closed')
end

---Close a pull request
---
---No confirmation: closing is reversible and `Reopen` exists, so this is the
---same call the confirmation policy already makes for issues.
---@param optional_parameters? string[] `-n` number, `-u` owner, `-r` repository.
function M.Close(optional_parameters)
  prepare({ '-n', '-u', '-r' }, optional_parameters, 'core.pr.Close', function(resolved, parameters)
    local number = pull_number(parameters['-n'], 'core.pr.Close')

    if number then
      M._close(resolved, number)
    end
  end)
end

---Reopen a closed pull request
---@param optional_parameters? string[] `-n` number, `-u` owner, `-r` repository.
function M.Reopen(optional_parameters)
  prepare({ '-n', '-u', '-r' }, optional_parameters, 'core.pr.Reopen', function(resolved, parameters)
    local number = pull_number(parameters['-n'], 'core.pr.Reopen')

    if number then
      set_state(resolved, number, 'open')
    end
  end)
end

---Submits a review, given an already resolved context.
---@param resolved table
---@param number number
---@param event string `APPROVE`, `REQUEST_CHANGES` or `COMMENT`
---@param body string|nil
---@param finish fun(success: boolean)|nil The editor's completion handler, when a buffer is open
function M._review(resolved, number, event, body, finish)
  -- The pull request is read first so the verdict can be bound to a commit.
  -- Without `commit_id` GitHub attaches the review to whatever the head is
  -- when the request lands, so an approval can end up on commits that were
  -- pushed after the reviewer read the code. Reading here narrows that to a
  -- single round trip rather than the length of the review.
  --
  -- A failed read is a refusal, not a warning. Submitting an approval without
  -- knowing what is being approved is the thing this exists to prevent.
  github.get_pull_request(resolved.token, resolved.owner, resolved.repository, number, function(read_ok, pull)
    if not read_ok then
      if finish then
        finish(false)
      end

      return agitate_error.throw(pull)
    end

    local commit = (pull.head or {}).sha

    github.create_review(
      resolved.token,
      resolved.owner,
      resolved.repository,
      number,
      { event = event, body = body, commit_id = commit },
      function(review_ok, review)
        if finish then
          finish(review_ok)
        end

        if not review_ok then
          return agitate_error.throw(review)
        end

        -- The commit comes back from the response where GitHub reports it, so
        -- the notification names what the review actually landed on rather
        -- than what was asked for.
        local landed = review.commit_id or commit

        vim.notify(REVIEW_SUBMITTED[event] .. ' #' .. number .. (landed and ' at ' .. landed:sub(1, 7) or '') .. '.', vim.log.levels.INFO)
      end
    )
  end)
end

---Submit a review verdict on a pull request
---
---The verdict is picked first and the body written second, so the help text
---in the editor can name the verdict the text is for.
---@param optional_parameters? string[] `-n` number, `-u` owner, `-r` repository.
function M.Review(optional_parameters)
  prepare({ '-n', '-u', '-r' }, optional_parameters, 'core.pr.Review', function(resolved, parameters)
    local number = pull_number(parameters['-n'], 'core.pr.Review')

    if not number then
      return
    end

    vim.ui.select(REVIEW_LABELS, { prompt = 'Review #' .. number .. ':' }, function(label)
      -- Dismissing the picker is a decision rather than a mistake, and nothing
      -- has been written yet, so it passes without a word.
      if not label then
        return
      end

      local event = REVIEW_EVENTS[label]

      editor.open({
        name = 'agitate://pr/' .. resolved.owner .. '/' .. resolved.repository .. '/' .. number .. '/review',
        -- `raw`, as a comment is: a review has no title, and the title split
        -- would eat the first line of one.
        raw = true,
        -- An empty buffer reaches the callback rather than being refused by
        -- the editor, because whether a body is required depends on the
        -- verdict and only `_plan_review` knows the rule.
        submit_empty = true,
        help = {
          label .. ' #' .. number .. '. The whole buffer is the review body.',
          'Write the buffer to submit, `:q!` to abandon.',
        },
      }, function(_, text, finish)
        -- Checked here rather than left to GitHub: a 422 arrives after the
        -- review has been written and would take the text with it.
        local plan_ok, reason = M._plan_review(event, text)

        if not plan_ok then
          finish(false)

          return agitate_error.throw('core.pr.Review -- Error: ' .. reason)
        end

        M._review(resolved, number, event, text, finish)
      end)
    end)
  end)
end

---Approve a pull request
---
---Separate from `Review` because an approval needs no body, so the picker and
---the editor would both be ceremony around a single request.
---@param optional_parameters? string[] `-n` number, `-u` owner, `-r` repository.
function M.Approve(optional_parameters)
  prepare({ '-n', '-u', '-r' }, optional_parameters, 'core.pr.Approve', function(resolved, parameters)
    local number = pull_number(parameters['-n'], 'core.pr.Approve')

    if number then
      M._review(resolved, number, 'APPROVE')
    end
  end)
end

return M
