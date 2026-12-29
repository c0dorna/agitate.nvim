local M = {}

local ok, agitate_error = pcall(require, 'agitate.error')
if not ok then
  local message = require('agitate.const.error').import
  vim.notify(message, vim.log.levels.ERROR)
  error(message, 0)
end

local operations = require('agitate.operations')

local types_ok, types_or_err = pcall(require, 'agitate.types.http')
if not types_ok then
  agitate_error.throw(types_or_err)
  error(types_or_err, 0)
end

---The GitHub REST API version this client is written against.
---Pinned deliberately: GitHub changes behaviour between versions, and an
---unpinned request follows whatever the default happens to be that week.
local API_VERSION = '2022-11-28'

---Escapes a value for use inside a double quoted curl config entry.
---
---curl reads its config a line at a time, so a carriage return or newline in
---the value would end the entry early and let the remainder be parsed as
---further config directives. They are stripped rather than escaped, because a
---credential legitimately containing one does not exist and silently carrying
---it through would only produce an auth failure nobody could diagnose.
---@param value string
---@return string
local function escape_config_value(value)
  return (value:gsub('[\r\n]', ''):gsub('\\', '\\\\'):gsub('"', '\\"'))
end

---Builds the curl configuration handed to the process on stdin.
---
---The access token lives here rather than in argv on purpose. `vim.system`
---takes an argument vector and never involves a shell, so there is no
---quoting hazard, but argv is still world readable through
---`/proc/<pid>/cmdline` for as long as the request is in flight. Anything
---running as the same user could read the token straight out of it. Passing
---it on stdin keeps it out of the process table entirely.
---@param token string|nil
---@param accept string|nil The media type to ask for, defaulting to GitHub's JSON
---@return string
function M._build_config(token, accept)
  local lines = {
    'silent',
    'show-error',
    'location',
    'header = "Accept: ' .. escape_config_value(accept or 'application/vnd.github+json') .. '"',
    'header = "X-GitHub-Api-Version: ' .. API_VERSION .. '"',
  }

  if token then
    lines[#lines + 1] = 'header = "Authorization: Bearer ' .. escape_config_value(token) .. '"'
  end

  return table.concat(lines, '\n') .. '\n'
end

---Builds the argument vector for a request.
---@param request HttpRequest
---@return string[] argv
function M._build_argv(request)
  local argv = {
    'curl',
    '--config',
    '-',
    '--request',
    request.method or 'GET',
    -- The status code is appended to the body on its own trailing line so a
    -- single stdout stream carries both. `--fail` is deliberately not used:
    -- GitHub puts the useful explanation in the body of a 4xx, and `--fail`
    -- would throw that body away.
    '--write-out',
    -- One named response header can ride along above the status, for the
    -- requests that need one. Asked for here rather than added to every
    -- request on purpose: `%header{}` needs curl 7.84, and an older curl
    -- prints the directive back, which a global write-out would hand to every
    -- caller as a header value.
    request.capture_header and ('\n%header{' .. request.capture_header .. '}\n%{http_code}') or '\n%{http_code}',
  }

  if request.body ~= nil then
    -- curl defaults a request body to `application/x-www-form-urlencoded`,
    -- verified against httpbin. GitHub then reads the JSON as form fields and
    -- answers "Problems parsing JSON", so the header is not optional.
    argv[#argv + 1] = '-H'
    argv[#argv + 1] = 'Content-Type: application/json'
    argv[#argv + 1] = '--data-binary'
    argv[#argv + 1] = vim.json.encode(request.body)
  end

  argv[#argv + 1] = request.url

  return argv
end

---Splits curl's stdout into the body, the status code and a captured header.
---@param stdout string
---@param captured boolean|nil Whether a header was asked for, and so present
---@return string body
---@return number|nil status
---@return string|nil header The captured value, or nil when there is none to trust
function M._split_response(stdout, captured)
  local lines = vim.split(stdout or '', '\n')
  local status = tonumber(table.remove(lines))
  local header = captured and table.remove(lines) or nil

  -- A curl older than 7.84 does not understand the directive and prints it
  -- verbatim. Reporting that back as a value would turn a version problem
  -- into a wrong answer, so it is treated as no answer at all.
  if header ~= nil and (header == '' or header:find('%%header{')) then
    header = nil
  end

  return table.concat(lines, '\n'), status, header
end

---Performs an HTTP request asynchronously.
---
---The callback is always invoked, exactly once, and always on the main loop
---via `vim.schedule`. `vim.system` completes in a fast event context where
---most of the `vim.api` surface is off limits, so scheduling here means no
---caller has to remember to.
---
---A request that carries no token has one resolved for it. The transport is
---the only layer that sees the status code before it is collapsed into a
---message, so it is also the only layer that can drop a stale token on a 401.
---
---@param request HttpRequest The request to perform
---@param callback fun(ok: boolean, result: HttpResponse|AgitateError) Completion handler
---@return number id The operation this request registered, for `operations.cancel`
function M.request(request, callback)
  local argv = M._build_argv(request)

  -- The label is built from the method and the path, never from the config.
  -- The token stays out of argv because `/proc/<pid>/cmdline` is world
  -- readable while the request is open, and it stays out of the record for the
  -- same kind of reason: a record is rendered in a buffer and kept for five
  -- minutes.
  --
  -- No target. The only URL known here is the API endpoint, and opening that
  -- in a browser shows raw JSON at best and an authentication wall at worst,
  -- so the view says there is nothing to open rather than offering that.
  local id = operations.start({
    kind = 'http',
    label = (request.method or 'GET') .. ' ' .. (request.url:gsub('^https://api%.github%.com/', '')),
  })

  local function finish(success, result)
    -- The record settles here rather than inside the scheduled callback. This
    -- runs in a fast event context, where `vim.api` is mostly unavailable, but
    -- the registry only touches Lua tables and the clock, and a record that
    -- waited for the main loop would read `running` while the editor was busy.
    local record = operations.get(id)
    local cancelled = record ~= nil and (record.state == 'cancelling' or record.state == 'cancelled')

    operations.finish(id, success and 'done' or 'failed')

    -- A cancelled request reaches its caller through the failure path, because
    -- that is the only path a dead process has. The flag is what lets the
    -- caller tell the two apart, so a cancel the user asked for is not
    -- reported to them as an error.
    if cancelled and not success and type(result) == 'table' then
      result = { message = 'Cancelled.', cancelled = true }
    end

    vim.schedule(function()
      callback(success, result)
    end)
  end

  ---Spawns the request once a credential is settled.
  ---@param bearer string|nil
  ---@param resolved boolean Whether this layer resolved it, rather than the caller
  local function spawn(bearer, resolved)
    local system_ok, system_err = pcall(vim.system, argv, {
      stdin = M._build_config(bearer, request.accept),
      text = true,
    }, function(completed)
      -- A killed process reports `signal` with `code` left nil, so testing the
      -- code alone both misread that as an exit and concatenated nil into the
      -- message, replacing the real reason with a Lua error.
      if completed.signal ~= nil and completed.signal ~= 0 then
        return finish(false, {
          message = 'service.http -- Error: curl was terminated by signal ' .. tostring(completed.signal) .. '.',
        })
      end

      if completed.code ~= 0 then
        return finish(false, {
          message = 'service.http -- Error: curl exited with code '
            .. tostring(completed.code)
            .. '.\n'
            .. (completed.stderr ~= nil and completed.stderr ~= '' and completed.stderr or 'No error output.'),
        })
      end

      local raw, status, captured = M._split_response(completed.stdout, request.capture_header ~= nil)

      if not status then
        return finish(false, {
          message = 'service.http -- Error: could not read a status code from the response.\nRaw output: ' .. raw,
        })
      end

      -- Only a token this layer resolved is dropped. A caller that passed its
      -- own credential owns it, and clearing the session cache on its behalf
      -- would re-prompt a password manager for a failure that was never the
      -- cached token's.
      if status == 401 and resolved then
        require('agitate.service.token').invalidate()
      end

      local decode_ok, decoded = pcall(vim.json.decode, raw, { luanil = { object = true } })

      -- Recorded so the view has something to show. A request writes nothing
      -- until it is done, so this is the only moment its output exists.
      operations.append_output(id, raw)

      finish(true, {
        status = status,
        body = decode_ok and decoded or nil,
        raw = raw,
        captured = captured,
      })
    end)

    if not system_ok then
      finish(false, {
        message = 'service.http -- Error: could not start curl.\n' .. tostring(system_err),
      })
    else
      -- On success `pcall` hands back the `vim.system` object in the slot named
      -- for the error. Keeping it is what makes a cancel possible at all.
      operations.attach(id, system_err)
    end
  end

  if request.anonymous then
    -- Asked without a credential on purpose, by a caller testing what is
    -- visible to anyone at all. Resolving one would be exactly the prompt
    -- that caller is trying to avoid, and a refusal here says nothing about
    -- the session's own token, so the cache is left alone.
    spawn(nil, false)
  elseif request.token ~= nil then
    spawn(request.token, false)
  else
    -- Resolution can prompt a password manager and take seconds, so the
    -- record is registered before it starts: the operation is visible and
    -- cancellable for that whole window, not only once curl is running.
    require('agitate.service.token').resolve(function(value)
      local record = operations.get(id)

      -- Cancelled while the token resolved. Spawning now would start work the
      -- user already called off, and nothing would be left to kill it.
      if record ~= nil and (record.state == 'cancelling' or record.state == 'cancelled') then
        return finish(false, { message = 'Cancelled.' })
      end

      spawn(value, true)
    end)
  end

  return id
end

---Builds a full GitHub API URL from a path.
---@param path string A path relative to the API root, with no leading slash
---@return string
function M.github_url(path)
  return 'https://api.github.com/' .. path
end

return M
