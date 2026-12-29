local M = {}

-- The registry is a peer at the package root and requires nothing itself, so
-- depending on it here does not reverse the one way layering.
local operations = require('agitate.operations')

-- Function to get the current directory name
function M.get_directory_name()
  return vim.fn.getcwd():match('^.+/(.+)$')
end

-- Function to execute shell commands
function M.execute_command(command)
  return vim.fn.systemlist(command)
end

---@class FlattenTableOptions
---@field skip? number The number of lines to skip before constructing the table

---Flattens a table of strings into a single space separated string
---@param lines string[] the lines to flatten
---@param opts? FlattenTableOptions the optional options table
---@return string Flattened The joined lines
function M.flatten_table(lines, opts)
  local skip = opts and opts.skip or 0
  local parts = {}

  for index = skip + 1, #lines do
    parts[#parts + 1] = lines[index]
  end

  return table.concat(parts, ' ')
end

---Builds the git remote URL for a repository.
---
---`https` matches what the GitHub web UI offers by default. `ssh` produces the
---`git@github.com:owner/repo.git` form, which is what a user with keys
---configured needs; without it they would have to rewrite the remote by hand
---after every `Init`.
---@param username string The GitHub username or organization
---@param repository_name string The name of the repository
---@param protocol? string Either `https` or `ssh`, defaulting to `https`
---@return string The git remote URL
function M.build_github_remote_url(username, repository_name, protocol)
  if protocol == 'ssh' then
    return 'git@github.com:' .. username .. '/' .. repository_name .. '.git'
  end

  -- Only nil means "use the default". Treating every unrecognised value as
  -- https would turn a typo into a silently wrong remote. `core.repo.Init`
  -- validates before calling, so this guards the helper itself rather than
  -- that one path.
  if protocol ~= nil and protocol ~= 'https' then
    error('util.build_github_remote_url -- Error: protocol expects `https` or `ssh`, got `' .. tostring(protocol) .. '`', 0)
  end

  return M.build_github_html_url(username, repository_name) .. '.git'
end

---Builds a github html url from the provided username and repository name
---@param username string The GitHub username or organization
---@param repository_name string The name of the repository
---@return string The GitHub repository html url
function M.build_github_html_url(username, repository_name)
  return 'https://github.com/' .. username .. '/' .. repository_name
end

---Extracts the owner and repository name from a GitHub remote URL.
---
---Recognises the https URL and the scp style ssh remote. `git remote get-url`
---can return other shapes too, so an unrecognised one resolves to nil rather
---than a guess. The trailing `.git` is optional, because it is optional in
---what git accepts.
---@param url string|nil A git remote URL
---@return string|nil owner
---@return string|nil repository
function M.parse_github_remote(url)
  if type(url) ~= 'string' then
    return nil, nil
  end

  local owner, repository = url:match('^https://github%.com/([^/]+)/([^/]+)$')

  if not owner then
    owner, repository = url:match('^git@github%.com:([^/]+)/([^/]+)$')
  end

  -- `git remote get-url` also returns the full ssh URL form, optionally with a
  -- port. Without it an `ssh://` origin resolved to nil and every command that
  -- defaults from the remote asked for `-u` and `-r` instead.
  if not owner then
    -- Two exact alternatives rather than one loose pattern. `:?%d*` made the
    -- colon optional as well as the digits, so `github.com443/owner/repo` was
    -- accepted as GitHub. Lua patterns have no optional group, so the port
    -- form is spelled out separately.
    owner, repository = url:match('^ssh://git@github%.com/([^/]+)/([^/]+)$')

    if not owner then
      owner, repository = url:match('^ssh://git@github%.com:%d+/([^/]+)/([^/]+)$')
    end
  end

  if not owner then
    return nil, nil
  end

  return owner, (repository:gsub('%.git$', ''))
end

---Removes anything secret from a remote before it is shown to anyone.
---
---`https://user:token@host/owner/repo.git` is a remote git accepts and people
---really do configure, and the credential in it is as secret as the one in the
---configuration. The userinfo goes, and so does a query or a fragment, which
---some hosts use to carry a token.
---
---Only for a URL with a scheme. `git@github.com:owner/repo.git` is scp syntax,
---where the part before the colon is a user name and cannot be a password, and
---stripping it would leave an address that reads as a bare host.
---@param remote string|nil
---@return string|nil
function M.redact_remote(remote)
  if type(remote) ~= 'string' then
    return nil
  end

  return (remote:gsub('^(%a[%w+.%-]*://)[^/]*@', '%1'):gsub('[?#].*$', ''))
end

---Reads the owner and repository from the `origin` remote of the current
---repository, so commands can default to the checkout the user is sitting in.
---
---Does not register an operation. It runs on nearly every command and finishes
---in milliseconds, so a row for it would bury the work worth watching.
---@param callback fun(owner: string|nil, repository: string|nil, unreadable_remote: string|nil)
function M.origin_repository(callback)
  M.git_async({ 'remote', 'get-url', 'origin' }, { register = false }, function(output, ok)
    if not ok then
      return callback(nil, nil)
    end

    local owner, repository = M.parse_github_remote(output[1])

    -- The remote rides along when it could not be read as a GitHub one, so a
    -- caller can tell "there is no origin here" from "origin points somewhere
    -- this plugin cannot talk to", which are different things to be told.
    -- Redacted, because a remote can carry a credential in it and the caller
    -- that asks this is the one that puts it on the screen.
    callback(owner, repository, owner == nil and M.redact_remote(output[1]) or nil)
  end)
end

---Percent encodes a string for use as a single URL path segment.
---
---Leaves the unreserved set alone and encodes everything else. GitHub has
---template names such as `C++`, and a name containing `#` or a space would
---otherwise change which endpoint the request reaches rather than failing
---visibly.
---@param segment string
---@return string
function M.encode_path_segment(segment)
  return (segment:gsub('[^%w%-%_%.%~]', function(character)
    return string.format('%%%02X', string.byte(character))
  end))
end

---Runs a git command without blocking the editor.
---
---The contract is `service.http`'s, which is already written down: the
---callback fires exactly once, always through `vim.schedule`, and `ok` is
---false when the process failed to start or died, not when git merely
---disagreed with you. The first two values are the output and the result; the
---third says the user cancelled.
---
---@param argv string[] The git arguments, without `git` itself
---@param opts table|nil `{ directory, label, target, progress, register, env, id }`
---@param callback fun(output: string[], ok: boolean, cancelled: boolean)
---@return number|nil id The registered operation, or nil when `register` is false
function M.git_async(argv, opts, callback)
  opts = opts or {}

  local function report(lines, ok, cancelled)
    vim.schedule(function()
      callback(lines, ok, cancelled or false)
    end)
  end

  if type(vim.system) ~= 'function' then
    report({ 'agitate requires Neovim 0.10 or newer for git operations' }, false)

    return nil
  end

  local command = { 'git', '-C', opts.directory or M.buffer_directory() }
  vim.list_extend(command, argv)

  -- git suppresses progress entirely when stderr is not a terminal, and under
  -- `vim.system` it never is, so asking for it is the only way to get any.
  --
  -- Placed right after the subcommand rather than appended. Every push ends in
  -- `--` and a ref, and git reads everything after `--` as a refspec, so an
  -- appended flag asks to push a branch called `--progress`.
  if opts.progress then
    table.insert(command, 5, '--progress')
  end

  -- A caller that had to register before it could start, because something
  -- slow had to happen first, hands its record in rather than getting a second
  -- one. The clone resolves a credential before it has a command to run.
  local id = opts.id

  if id == nil and opts.register ~= false then
    id = operations.start({
      kind = 'git',
      label = opts.label or table.concat(argv, ' '),
      target = opts.target,
    })
  end

  local stderr_text = ''
  local remainder = ''

  local system_ok, handle = pcall(vim.system, command, {
    text = true,
    env = opts.env,
    stderr = function(_, data)
      if not data then
        return
      end

      stderr_text = stderr_text .. data

      if id then
        operations.append_output(id, data)
      end

      if opts.progress then
        local phase, fraction
        phase, fraction, remainder = M.parse_git_progress(remainder .. data)

        if fraction and id then
          operations.progress(id, phase, fraction)
        end
      end
    end,
  }, function(completed)
    -- The signal is read as well as the code. A killed process arrives with
    -- `code = 0` and the signal carrying the reason, so reading the code alone
    -- records a cancelled operation as one that finished.
    local ok = completed.code == 0 and (completed.signal == nil or completed.signal == 0)
    local cancelled = false

    if id then
      local record = operations.get(id)
      cancelled = record ~= nil and (record.state == 'cancelling' or record.state == 'cancelled')

      operations.finish(id, ok and 'done' or 'failed')
    end

    local lines = {}

    for _, stream in ipairs({ completed.stdout, stderr_text }) do
      -- Split on carriage returns too: progress arrives separated by them, and
      -- a newline-only split would hand back one line the width of the clone.
      for _, line in ipairs(vim.split(stream or '', '[\r\n]')) do
        -- Progress updates are dropped from what the caller receives. They are
        -- already on the record, where the view shows them, and a failed push
        -- would otherwise hand back dozens of percentages with the one line
        -- that explains the failure buried at the end of a notification.
        if line ~= '' and not (opts.progress and line:match('(%a[%a%s]-):%s+(%d+)%%')) then
          lines[#lines + 1] = line
        end
      end
    end

    -- A success that lands inside the cancel window stays a success: the work
    -- happened, and telling the user their branch was not pushed when it was
    -- is worse than a cancel that arrived too late to matter.
    report(lines, ok, not ok and cancelled)
  end)

  if not system_ok then
    if id then
      operations.finish(id, 'failed')
    end

    return report({ 'agitate could not start git.', tostring(handle) }, false)
  end

  if id then
    operations.attach(id, handle)
  end

  return id
end

---Runs git commands one after another, stopping at the first failure.
---
---Sequential steps were a `for` loop while git was synchronous. Asynchronously
---they have to chain, because each one depends on the last having finished:
---`git commit` before `git branch -M main` before `git push`.
---@param steps string[][] The argument vectors, in order. A step may carry an
---`opts` field of its own, merged over the shared options for that step alone.
---@param opts table|nil Passed to each call, as `git_async` takes it
---@param callback fun(ok: boolean, step: string[]|nil, output: string[]|nil, cancelled: boolean|nil)
function M.git_sequence(steps, opts, callback)
  local function run(index)
    if index > #steps then
      return callback(true)
    end

    -- A step may carry its own options alongside its arguments, merged over
    -- the shared ones. `git push` reports progress and `git init` has no such
    -- flag, so one value for the whole sequence can only be wrong for one of
    -- them. `list_extend` copies the array part only, so the key never reaches
    -- the argument vector.
    local step_opts = steps[index].opts and vim.tbl_extend('force', opts or {}, steps[index].opts) or opts

    M.git_async(steps[index], step_opts, function(output, ok, cancelled)
      if not ok then
        return callback(false, steps[index], output, cancelled)
      end

      run(index + 1)
    end)
  end

  run(1)
end

---Returns the directory git commands should run in.
---
---The current buffer's directory, not the process working directory. Fugitive
---resolved the repository from the buffer, so every direct git call has to do
---the same or `:cd` silently changes which repository Agitate acts on. Falls
---back to the working directory for a buffer with no file, which is what the
---scratch buffers are.
---@return string
function M.buffer_directory()
  local buffer_path = vim.api.nvim_buf_get_name(0)

  if buffer_path == '' then
    return vim.fn.getcwd()
  end

  local directory = vim.fn.fnamemodify(buffer_path, ':p:h')

  return vim.fn.isdirectory(directory) == 1 and directory or vim.fn.getcwd()
end

---Reads git's progress output.
---
---git writes progress to stderr, separated with carriage returns rather than
---newlines, because on a terminal it is overwriting one line. A reader that
---splits on newlines alone receives a single line that grows for the whole
---clone and never parses.
---
---Returns the last complete update in the text, plus whatever came after it.
---A chunk that does not end on a separator ends mid-update, and that fragment
---is handed back so the caller can put it in front of the next read.
---@param text string A chunk of stderr, possibly with an earlier remainder in front
---@return string|nil phase The phase git named, such as `Receiving objects`
---@return number|nil fraction Between 0 and 1
---@return string remainder The incomplete tail, or an empty string
function M.parse_git_progress(text)
  local pieces = vim.split(text, '\r', { plain = true })
  local remainder = ''

  if not text:match('[\r\n]$') then
    remainder = table.remove(pieces) or ''
  end

  local phase, fraction

  for _, piece in ipairs(pieces) do
    -- Not anchored: git prefixes some updates with `remote:`, and the phase
    -- name is what follows. `[%a%s]` cannot cross a colon, so the match starts
    -- at the phase rather than at the prefix.
    local name, percent = piece:match('(%a[%a%s]-):%s+(%d+)%%')

    if name then
      phase, fraction = name, tonumber(percent) / 100
    end
  end

  return phase, fraction, remainder
end

---Opens a URL in the user's browser.
---@param url string|nil
---@return boolean ok
---@return string|nil reason
function M.open_url(url)
  -- Validated because the usual caller passes a field straight off a GitHub
  -- payload, so a response without `html_url` would reach `vim.ui.open` as nil
  -- and raise from inside the UI layer instead of saying what was missing.
  if type(url) ~= 'string' or not url:match('%S') then
    return false, 'no URL to open'
  end

  -- `vim.ui.open` raises when it cannot find an opener, which depends on the
  -- platform and the user's configuration, so the caller gets a reason rather
  -- than a traceback from inside the UI layer.
  local opened, err = pcall(vim.ui.open, url)

  if not opened then
    return false, tostring(err)
  end

  return true
end

---Returns the name of the currently checked out branch.
---
---Returns nil in a detached HEAD or outside a repository, where there is no
---branch name to report.
---@param callback fun(branch: string|nil)
---@param directory string|nil The repository to read, defaulting to the buffer's.
---Passed by a command that resolved its repository once, so every step of it
---reads the same one however long the user takes over a confirmation.
function M.current_branch(callback, directory)
  -- `symbolic-ref` rather than `rev-parse --abbrev-ref HEAD`. The latter exits
  -- 128 on an unborn branch, so a freshly initialised repository reported no
  -- branch even though it plainly has one checked out. `symbolic-ref` answers
  -- from the ref itself, so it works before the first commit, and still exits
  -- non-zero on a detached HEAD, which is the case that genuinely has none.
  --
  -- Resolved through git in the given repository, or the buffer's, rather than
  -- the working directory. Calling git straight from the cwd read the wrong
  -- repository whenever the two had drifted apart. Unregistered, for the same
  -- reason `origin_repository` is.
  M.git_async({ 'symbolic-ref', '--short', '--quiet', 'HEAD' }, { directory = directory, register = false }, function(output, ok)
    if not ok or not output[1] or output[1] == '' then
      return callback(nil)
    end

    callback(output[1])
  end)
end

return M
