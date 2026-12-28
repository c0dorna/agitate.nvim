local M = {}

---Trims surrounding whitespace and reports nothing for an empty result.
---
---A token command almost always prints a trailing newline, and a credential
---with one in it does not exist, so the trimmed value is the only one worth
---carrying. An empty string is reported as nothing so every caller has one
---answer to test rather than two.
---@param text string|nil
---@return string|nil
local function trimmed(text)
  local value = text and text:match('^%s*(.-)%s*$') or ''

  return value ~= '' and value or nil
end

---Runs a command and hands back its trimmed stdout, or nothing.
---
---Deliberately not `util.git_async`: this is not git, and more importantly
---nothing here may reach the operations registry. A record is rendered in a
---buffer and kept for five minutes, and the output of a token command is the
---token. Keeping the credential out of the process table was only half the
---job; this is the other half.
---
---A non-zero exit resolves to nothing rather than to an error. A password
---manager that is locked, a `gh` that is not logged in and a typo in the
---command are all the same thing from here: this source has no token, try the
---next one.
---@param argv string[]
---@param callback fun(value: string|nil)
local function run(argv, callback)
  local started = pcall(vim.system, argv, { text = true }, function(completed)
    callback(completed.code == 0 and trimmed(completed.stdout) or nil)
  end)

  if not started then
    callback(nil)
  end
end

---A resolution that is cached for the session and shared by every waiter.
---@class TokenState
---@field resolved boolean
---@field value string|nil
---@field source string|nil
---@field waiters fun(value: string|nil, source: string|nil)[]

---@type TokenState
local token_state = { resolved = false, waiters = {} }

---@type TokenState
local username_state = { resolved = false, waiters = {} }

---Caches a resolution and answers everyone who asked for it.
---@param state TokenState
---@param value string|nil
---@param source string|nil
local function answer(state, value, source)
  state.resolved, state.value, state.source = true, value, source

  -- Taken and replaced before the loop. A waiter is free to ask again, and
  -- appending to the list being iterated would hand it the stale answer.
  local waiters = state.waiters
  state.waiters = {}

  for _, waiter in ipairs(waiters) do
    -- Resolution completes in a fast event context, where most of `vim.api`
    -- is off limits. Scheduling here means no caller has to remember that.
    vim.schedule(function()
      waiter(value, source)
    end)
  end
end

---Registers a waiter and reports whether this caller should start the work.
---
---A resolution can take seconds when it prompts a password manager, and in
---that window every command the user runs asks again. Queueing means the
---prompt appears once and everyone waiting gets that answer.
---@param state TokenState
---@param callback fun(value: string|nil, source: string|nil)
---@return boolean start
local function enqueue(state, callback)
  -- Answered in place, not scheduled. A caller that is rendering now, as the
  -- health report is, can only use an answer it receives now, and deferring
  -- one that is already in hand would have every run report it as pending
  -- however warm the cache. The first answer still arrives on the main loop,
  -- which is the part a caller cannot arrange for itself.
  if state.resolved then
    callback(state.value, state.source)

    return false
  end

  state.waiters[#state.waiters + 1] = callback

  return #state.waiters == 1
end

---Turns a configured command into an argument vector.
---
---A table is the exact vector, which involves no shell and so has no quoting
---hazard. A string is run through `sh -c` because that is what makes a
---pipeline or a shell variable work, and those appear in nearly every real
---password manager recipe.
---@param value string|string[]
---@return string[]
function M._argv(value)
  return type(value) == 'table' and value or { 'sh', '-c', value }
end

---Resolves the GitHub access token.
---
---Order: an explicit `github_access_token`, so no working configuration
---breaks; then `github_access_token_cmd`; then `gh auth token`. The first
---non-empty value wins and the result is cached for the session, the absence
---of one included, so a locked password manager is not asked on every
---command.
---A resolution already cached answers in place; the first one answers on the
---main loop, once the command or `gh` has finished.
---@param callback fun(value: string|nil, source: string|nil) Receives `nil, nil` when nothing resolved
function M.resolve(callback)
  if not enqueue(token_state, callback) then
    return
  end

  local options = require('agitate.config').options
  local configured = trimmed(options.github_access_token)

  if configured then
    return answer(token_state, configured, 'config')
  end

  -- Read here, on the main loop, rather than inside a completion handler:
  -- `vim.fn` is largely unavailable in the fast event context a finished
  -- process arrives in.
  local has_gh = vim.fn.executable('gh') == 1

  local function try_gh()
    if not has_gh then
      return answer(token_state, nil, nil)
    end

    run({ 'gh', 'auth', 'token' }, function(value)
      answer(token_state, value, value and 'gh' or nil)
    end)
  end

  if options.github_access_token_cmd then
    return run(M._argv(options.github_access_token_cmd), function(value)
      if value then
        return answer(token_state, value, 'command')
      end

      try_gh()
    end)
  end

  try_gh()
end

---Resolves the GitHub login.
---
---`github_username` still comes first, and `gh api user --jq .login` answers
---when it is unset, so a configuration with nothing in it still builds URLs.
---@param callback fun(value: string|nil, source: string|nil) Receives `nil, nil` when nothing resolved
function M.username(callback)
  if not enqueue(username_state, callback) then
    return
  end

  local configured = trimmed(require('agitate.config').options.github_username)

  if configured then
    return answer(username_state, configured, 'config')
  end

  if vim.fn.executable('gh') ~= 1 then
    return answer(username_state, nil, nil)
  end

  run({ 'gh', 'api', 'user', '--jq', '.login' }, function(value)
    answer(username_state, value, value and 'gh' or nil)
  end)
end

---Drops both cached resolutions.
---
---Called when GitHub answers 401, so a rotated token works on the next
---command, and by `:AgitateTokenReload`. A resolution already in flight keeps
---its waiters and still answers them: they asked before the drop.
function M.invalidate()
  token_state.resolved, token_state.value, token_state.source = false, nil, nil
  username_state.resolved, username_state.value, username_state.source = false, nil, nil
end

return M
