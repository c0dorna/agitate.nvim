local M = {}

---How each source is named where one is reported to the user.
---
---Here rather than in each reporter: `:AgitateTokenReload` and the health
---report both name them, and two copies of a user-visible vocabulary drift.
M.SOURCES = {
  config = 'the configured `github_access_token`',
  command = '`github_access_token_cmd`',
  gh = '`gh auth token`',
}

---Milliseconds a token command gets before it is killed.
local TIMEOUT = 10000

---Takes the first non-blank line and reports nothing for an empty result.
---
---A token command almost always prints a trailing newline, and a credential
---with one in it does not exist, so the trimmed value is the only one worth
---carrying. An empty string is reported as nothing so every caller has one
---answer to test rather than two.
---
---The first line, not the whole output: `pass show <entry>` prints the secret
---on line one and its metadata below, which is what the recipes in the README
---mean. Carrying the blob through would build an Authorization header out of
---the credential with the metadata glued onto it, and every request would then
---answer 401, drop the cache and ask the password manager again.
---@param text string|nil
---@return string|nil
local function trimmed(text)
  local value = (text and text:match('^%s*([^\r\n]+)') or ''):match('^(.-)%s*$')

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
---next one. A command killed by the timeout joins them: it arrives with
---`code = 0` and the signal carrying the reason, and whatever it had printed
---by then is a fragment of a credential rather than one.
---@param argv string[]
---@param callback fun(value: string|nil)
local function run(argv, callback)
  -- Bounded, because nothing else can bound it. A command that waits on a
  -- prompt nobody answers holds every GitHub command in the session behind it:
  -- the resolution is deliberately absent from the operations registry, so
  -- there is no record to cancel and no handle to kill. Ten seconds is long
  -- for a password manager that is going to answer at all, and a timeout is
  -- read as this source having no token, which the fall-through handles.
  local started = pcall(vim.system, argv, { text = true, timeout = TIMEOUT }, function(completed)
    local finished = completed.code == 0 and (completed.signal == nil or completed.signal == 0)

    callback(finished and trimmed(completed.stdout) or nil)
  end)

  if not started then
    callback(nil)
  end
end

---A resolution that is cached for the session and shared by every waiter.
---
---`generation` counts the drops. A resolution started before a drop answers
---the waiters it collected and nothing else: its value is the one the drop
---threw away.
---@class TokenState
---@field resolved boolean
---@field value string|nil
---@field source string|nil
---@field generation integer
---@field waiters fun(value: string|nil, source: string|nil)[]
---@field dropped table<integer, fun(value: string|nil, source: string|nil)[]>

---@type TokenState
local token_state = { resolved = false, generation = 1, waiters = {}, dropped = {} }

---@type TokenState
local username_state = { resolved = false, generation = 1, waiters = {}, dropped = {} }

---Answers everyone who asked for a resolution, and caches it if it is current.
---
---A resolution whose generation has been dropped is still delivered, because
---those callers asked before the drop and are owed an answer, but it is not
---written back to the cache: `:AgitateTokenReload` and a 401 both exist to get
---rid of exactly that value.
---@param state TokenState
---@param generation integer
---@param value string|nil
---@param source string|nil
local function answer(state, generation, value, source)
  local waiters

  if generation == state.generation then
    state.resolved, state.value, state.source = true, value, source

    -- Taken and replaced before the loop. A waiter is free to ask again, and
    -- appending to the list being iterated would hand it the stale answer.
    waiters, state.waiters = state.waiters, {}
  else
    waiters, state.dropped[generation] = state.dropped[generation] or {}, nil
  end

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

---Resolves what can be had without stopping to ask anyone.
---
---`github_access_token_cmd` is the only source that can prompt, for a master
---password or a hardware key, so the quiet path skips it and asks `gh`, which
---either has a token or does not.
---
---Outside the session queue, and nothing it reads from `gh` is cached: the
---full order prefers the configured command, and writing `gh`'s answer into
---the cache would hide that command from every caller for the rest of the
---session. An explicit `github_access_token` is cached, because it is the top
---of the order whichever path asked for it.
---@param callback fun(value: string|nil, source: string|nil)
local function quiet(callback)
  local configured = trimmed(require('agitate.config').options.github_access_token)

  if configured then
    answer(token_state, token_state.generation, configured, 'config')

    return callback(configured, 'config')
  end

  if vim.fn.executable('gh') ~= 1 then
    return callback(nil, nil)
  end

  run({ 'gh', 'auth', 'token' }, function(value)
    -- Scheduled here, because the queue's own scheduling only covers callers
    -- that joined it and a finished process arrives in a fast event context.
    vim.schedule(function()
      callback(value, value and 'gh' or nil)
    end)
  end)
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
---@param opts table|nil `{ quiet = boolean }`. Quiet skips the configured command, which is the only source that can prompt
function M.resolve(callback, opts)
  if opts ~= nil and opts.quiet and not token_state.resolved then
    return quiet(callback)
  end

  if not enqueue(token_state, callback) then
    return
  end

  local generation = token_state.generation
  local options = require('agitate.config').options
  local configured = trimmed(options.github_access_token)

  if configured then
    return answer(token_state, generation, configured, 'config')
  end

  -- Read here, on the main loop, rather than inside a completion handler:
  -- `vim.fn` is largely unavailable in the fast event context a finished
  -- process arrives in.
  local has_gh = vim.fn.executable('gh') == 1

  local function try_gh()
    if not has_gh then
      return answer(token_state, generation, nil, nil)
    end

    run({ 'gh', 'auth', 'token' }, function(value)
      answer(token_state, generation, value, value and 'gh' or nil)
    end)
  end

  if options.github_access_token_cmd then
    return run(M._argv(options.github_access_token_cmd), function(value)
      if value then
        return answer(token_state, generation, value, 'command')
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

  local generation = username_state.generation
  local configured = trimmed(require('agitate.config').options.github_username)

  if configured then
    return answer(username_state, generation, configured, 'config')
  end

  if vim.fn.executable('gh') ~= 1 then
    return answer(username_state, generation, nil, nil)
  end

  run({ 'gh', 'api', 'user', '--jq', '.login' }, function(value)
    answer(username_state, generation, value, value and 'gh' or nil)
  end)
end

---The token the session already resolved, if it has one.
---
---Never spawns and never queues. A caller that would rather do without a
---credential than pay for one asks this first.
---@return string|nil
function M.cached()
  return token_state.resolved and token_state.value or nil
end

---Drops a state's cached resolution and sets the one in flight aside.
---
---The waiters move with the generation they joined, so a resolution that is
---still running answers them and nothing more, and the next caller starts work
---of its own rather than queueing behind a value this drop rejected.
---@param state TokenState
local function drop(state)
  state.resolved, state.value, state.source = false, nil, nil

  if #state.waiters > 0 then
    state.dropped[state.generation] = state.waiters
    state.waiters = {}
  end

  state.generation = state.generation + 1
end

---Drops both cached resolutions.
---
---Called when GitHub answers 401, so a rotated token works on the next
---command, and by `:AgitateTokenReload`. A resolution already in flight keeps
---its waiters and still answers them: they asked before the drop.
function M.invalidate()
  drop(token_state)
  drop(username_state)
end

return M
