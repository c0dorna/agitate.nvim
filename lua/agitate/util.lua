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

---Removes any characters outside of the `json` object in the provided string
---@param input_string string String containing a `json` object
---@return boolean Ok If proccess was executed successfully
---@return string|nil Json Trimmed `json` string if found
function M.json_lr_trim(input_string)
  -- Find the position of the first '{' and the last '}' in the string
  local start_pos = input_string:find('{')
  local end_pos = input_string:reverse():find('}')

  -- If '{' and '}' are found, extract the substring between them
  if start_pos and end_pos then
    end_pos = #input_string - end_pos + 1
    return true, input_string:sub(start_pos, end_pos)
  end

  -- no `json` found
  return false, nil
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

---Reads the owner and repository from the `origin` remote of the current
---repository, so commands can default to the checkout the user is sitting in.
---@return string|nil owner
---@return string|nil repository
function M.origin_repository()
  -- Through `M.git`, so it reads the buffer's repository rather than whatever
  -- the process working directory happens to be.
  local output, ok = M.git({ 'remote', 'get-url', 'origin' })

  if not ok then
    return nil, nil
  end

  return M.parse_github_remote(output[1])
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
---disagreed with you. The result shape matches the synchronous `M.git`, so a
---caller reads the same two values either way, with a third that says the
---user cancelled.
---
---@param argv string[] The git arguments, without `git` itself
---@param opts table|nil `{ directory, label, target, progress, register, env }`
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
  if opts.progress then
    command[#command + 1] = '--progress'
  end

  local id = nil

  if opts.register ~= false then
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
    local ok = completed.code == 0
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
        if line ~= '' then
          lines[#lines + 1] = line
        end
      end
    end

    report(lines, ok and not cancelled, cancelled)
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

---Runs a git command in the current buffer's repository.
---
---Merges stdout and stderr, because git reports almost every failure on
---stderr and a caller that only sees stdout reports a failure with no reason.
---@param argv string[] The git command, without the leading `git`
---@param directory string|nil Where to run, defaulting to the buffer's directory
---@return string[] output
---@return boolean ok
function M.git(argv, directory)
  -- `vim.system` arrived in 0.10. Every other Neovim requirement in the plugin
  -- is stated up front, so this one reports itself rather than surfacing as
  -- "attempt to call field 'system' (a nil value)" from inside a git call.
  if type(vim.system) ~= 'function' then
    return { 'agitate requires Neovim 0.10 or newer for git operations' }, false
  end

  local command = { 'git', '-C', directory or M.buffer_directory() }
  vim.list_extend(command, argv)

  local completed = vim.system(command, { text = true }):wait()

  local lines = {}
  for _, stream in ipairs({ completed.stdout, completed.stderr }) do
    for _, line in ipairs(vim.split(stream or '', '\n')) do
      if line ~= '' then
        lines[#lines + 1] = line
      end
    end
  end

  return lines, completed.code == 0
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
---@return string|nil
function M.current_branch()
  -- `symbolic-ref` rather than `rev-parse --abbrev-ref HEAD`. The latter exits
  -- 128 on an unborn branch, so a freshly initialised repository reported no
  -- branch even though it plainly has one checked out. `symbolic-ref` answers
  -- from the ref itself, so it works before the first commit, and still exits
  -- non-zero on a detached HEAD, which is the case that genuinely has none.
  local output = vim.fn.systemlist({ 'git', 'symbolic-ref', '--short', '--quiet', 'HEAD' })

  if vim.v.shell_error ~= 0 or not output[1] or output[1] == '' then
    return nil
  end

  return output[1]
end

return M
