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

local operations = require('agitate.operations')
local parse_args = require('agitate.parse_args')

---Create a new repository on GitHub
---@param optional_parameters? string[] Parameters can be passed in order or explicitly
---with their corresponding flags:
---  -r: The name of the repository to create.
---  -u: The GitHub username or organization to create the repository under.
---  -v: The visibility of the repository. Can be 'public' or 'private'.
---Defaults:
---  -u: GitHub username from config
---  -r: Current directory name
---  -v: 'public'
function M.Create(optional_parameters)
  local options = require('agitate.config').options

  local parameters, leftover, incomplete = parse_args({
    '-r',
    '-u',
    '-v',
  }, optional_parameters)

  if #incomplete > 0 then
    return agitate_error.throw('core.repo.Create -- Error: missing a value for ' .. table.concat(incomplete, ' '))
  end

  if #leftover > 0 then
    return agitate_error.throw('core.repo.Create -- Error: unrecognised arguments: ' .. table.concat(leftover, ' '))
  end

  local visibility = parameters['-v']

  if visibility and visibility ~= 'public' and visibility ~= 'private' then
    return agitate_error.throw('core.repo.Create -- Error: `-v` expects `public` or `private`, got `' .. visibility .. '`')
  end

  local repository_name = parameters['-r'] or util.get_directory_name()
  local is_private = visibility == 'private'

  M._create(parameters['-u'] or options.github_username, repository_name, is_private)
end

---Creates the repository once the account that will own it is known.
---@param github_username string|nil The account, or nil to ask `gh` who is logged in
---@param repository_name string
---@param is_private boolean
function M._create(github_username, repository_name, is_private)
  if not github_username then
    -- Nothing named the account. `gh` knows who is logged in, and asking it
    -- is what lets the command work with an empty configuration.
    return require('agitate.service.token').username(function(login)
      if not login then
        return agitate_error.throw('core.repo.Create -- Error: undefined GitHub username')
      end

      M._create(login, repository_name, is_private)
    end)
  end

  github.is_organization(github_username, function(lookup_ok, result)
    if not lookup_ok then
      return agitate_error.throw(result)
    end

    -- Named only after the error check. The callback's second value is a
    -- boolean on success and an error object on failure, so calling it
    -- `is_org` throughout invited reading the error as a truthy answer.
    local is_org = result

    vim.notify(
      (is_private and 'Private r' or 'R')
        .. 'epository '
        .. repository_name
        .. ' will be created under '
        .. (is_org and 'organization ' or 'user ')
        .. github_username,
      vim.log.levels.INFO
    )

    github.create_repository({
      name = repository_name,
      is_private = is_private,
      path = is_org and ('orgs/' .. github_username) or 'user',
    }, function(created_ok, repository)
      if not created_ok then
        return agitate_error.throw(repository)
      end

      vim.notify(
        'Created remote GitHub repository at '
          .. repository.html_url
          .. '\nYou can initialize the current directory to this remote origin with `:AgitateRepoInit '
          .. repository_name
          .. '`',
        vim.log.levels.INFO
      )
    end)
  end)
end

---Initialize the current directory as a repository and push it to GitHub
---@param optional_parameters? string[] Parameters can be passed in order or explicitly
---with their corresponding flags:
---  -r: The name of the repository. Defaults to the current directory name.
---  -u: The GitHub username or organization. Defaults to the configured username.
function M.Init(optional_parameters)
  local options = require('agitate.config').options

  local parameters, leftover, incomplete = parse_args({
    '-r',
    '-u',
  }, optional_parameters)

  if #incomplete > 0 then
    return agitate_error.throw('core.repo.Init -- Error: missing a value for ' .. table.concat(incomplete, ' '))
  end

  if #leftover > 0 then
    return agitate_error.throw('core.repo.Init -- Error: unrecognised arguments: ' .. table.concat(leftover, ' '))
  end

  local github_repository_name = parameters['-r'] or util.get_directory_name()
  local github_username = parameters['-u'] or options.github_username

  -- An empty string passes a nil check but produces an invalid URL and an
  -- invalid git command, so `-r ""` has to be rejected here rather than
  -- surfacing later as a confusing failure.
  if github_username == '' or not github_repository_name or github_repository_name == '' then
    return agitate_error.throw('core.repo.Init -- Error: undefined GitHub username or repository name')
  end

  -- Resolved once, before anything can move. `Init` initialises the directory
  -- the user was in when they typed the command, and the repository is named
  -- after it, so reading it again after an asynchronous login would let a `:cd`
  -- in that window initialise one directory under another one's name. The
  -- README is written here rather than by git, so it has to agree.
  local directory = vim.fn.getcwd()

  if not github_username then
    -- Asked before anything is written or committed, so a run that cannot
    -- name its remote stops before it has touched the working tree. The
    -- repository name and the directory are already settled, so the retry
    -- only needs the login.
    return require('agitate.service.token').username(function(login)
      if not login then
        return agitate_error.throw('core.repo.Init -- Error: undefined GitHub username or repository name')
      end

      M._init(github_repository_name, login, directory)
    end)
  end

  M._init(github_repository_name, github_username, directory)
end

---Initialises a repository once its name, account and directory are settled.
---@param github_repository_name string
---@param github_username string
---@param directory string The directory the command was invoked in
function M._init(github_repository_name, github_username, directory)
  local options = require('agitate.config').options

  -- The option is documented and typed as optional, so an absent value means
  -- the default rather than a mistake. Only a value that is present and wrong
  -- is worth refusing.
  -- `== nil` rather than `or`: only an absent value means the default. `or`
  -- also swallowed `false`, which is a misconfiguration the check below exists
  -- to report.
  local protocol = options.repo.init.remote_protocol
  if protocol == nil then
    protocol = 'https'
  end

  if protocol ~= 'https' and protocol ~= 'ssh' then
    return agitate_error.throw('core.repo.Init -- Error: `repo.init.remote_protocol` expects `https` or `ssh`, got `' .. tostring(protocol) .. '`')
  end

  -- Written directly rather than shelled out to `echo ... >> README.md`, which
  -- ran through a shell with the repository name interpolated unescaped. The
  -- result is checked, so a readonly directory is reported here rather than
  -- surfacing as a confusing `git add` failure two steps later.
  if vim.fn.writefile({ '# ' .. github_repository_name }, directory .. '/README.md', 'a') ~= 0 then
    return agitate_error.throw('core.repo.Init -- Error: could not write README.md')
  end
  -- Run through git directly rather than `:G`. Every one of these
  -- interpolated a value into an Ex command line: the commit message is user
  -- configured and a `"` in it broke the quoting, while `|` in any of them is
  -- an Ex separator that would run the remainder as a second command. An
  -- argument vector is parsed by neither Ex nor a shell.
  -- Defaulted rather than passed through: the option is optional, and a nil
  -- would produce `git commit -m` with no message and a git usage error that
  -- says nothing about Agitate's configuration.
  local commit_message = options.repo.init.first_commit_message
  if type(commit_message) ~= 'string' or commit_message == '' then
    commit_message = 'first commit'
  end

  local steps = {
    { 'init' },
    { 'add', 'README.md' },
    { 'commit', '-m', commit_message },
    { 'branch', '-M', 'main' },
    { 'remote', 'add', 'origin', util.build_github_remote_url(github_username, github_repository_name, protocol) },
    -- The one step that can take a while, so the only one that asks for
    -- progress. `git init` and `git add` have no such flag.
    { 'push', '-u', 'origin', 'main', opts = { progress = true } },
  }

  -- Explicitly the directory the command was given in, not the buffer's.
  -- `Init` initialises where the user is, and its README is written there, so
  -- letting git resolve the buffer's directory instead would split one command
  -- across two places: README here, `git init` there.
  util.git_sequence(steps, { directory = directory }, function(ran, step, output, cancelled)
    if not ran then
      -- Nothing is undone. The steps that ran left ordinary git state the user
      -- can see and act on, and rolling back a commit or a branch rename on
      -- their behalf risks discarding work that exists nowhere else.
      if cancelled then
        return vim.notify('Cancelled at `git ' .. table.concat(step, ' ') .. '`. The steps before it have been applied.', vim.log.levels.INFO)
      end

      return agitate_error.throw('core.repo.Init -- Error: `git ' .. table.concat(step, ' ') .. '` failed.\n' .. table.concat(output, '\n'))
    end

    -- Open fugitive status window
    if options.repo.init.show_status then
      vim.cmd('G')
    end
  end)
end

---Change the visibility of an existing repository on GitHub
---@param optional_parameters? string[] Parameters can be passed in order or explicitly
---with their corresponding flags:
---  -v: The visibility to set. Either 'public' or 'private'. Required.
---  -u: The owner. Defaults to the one in the `origin` remote.
---  -r: The repository name. Defaults to the one in the `origin` remote.
function M.Visibility(optional_parameters)
  -- Owner before repository: `parse_args` fills positionally in declaration
  -- order, and GitHub names a repository `owner/repo`, so `public acme agitate`
  -- has to mean acme's `agitate`, not `agitate`'s `acme`.
  local parameters, leftover, incomplete = parse_args({
    '-v',
    '-u',
    '-r',
  }, optional_parameters)

  -- Without this, `-u` with no value silently falls back to the `origin`
  -- defaults, which is the opposite of what the user asked for.
  if #incomplete > 0 then
    return agitate_error.throw('core.repo.Visibility -- Error: missing a value for ' .. table.concat(incomplete, ' '))
  end

  if #leftover > 0 then
    return agitate_error.throw('core.repo.Visibility -- Error: unrecognised arguments: ' .. table.concat(leftover, ' '))
  end

  local visibility = parameters['-v']

  if visibility ~= 'public' and visibility ~= 'private' then
    return agitate_error.throw('core.repo.Visibility -- Error: `-v` expects `public` or `private`, got `' .. tostring(visibility) .. '`')
  end

  -- The owner comes from `-u` or from the GitHub `origin` remote, never from
  -- the configured username. Falling back to the configured account would let
  -- `-r other-repo` outside a checkout silently target a different owner's
  -- repository, which is not something a visibility change should guess at.
  -- Only shell out when something is actually missing. With both `-u` and
  -- `-r` given there is nothing to learn from the remote, and running git
  -- anyway is noise outside a checkout.
  if parameters['-u'] and parameters['-r'] then
    return M._set_visibility(parameters['-u'], parameters['-r'], visibility)
  end

  util.origin_repository(function(origin_owner, origin_repository)
    -- Named `owner` rather than `github_username`: it is the account that owns
    -- the repository, which is not necessarily the configured one, and reusing
    -- the other name is what made the unsafe fallback easy to reintroduce.
    local owner = parameters['-u'] or origin_owner
    local repository_name = parameters['-r'] or origin_repository

    if not owner or not repository_name then
      return agitate_error.throw(
        'core.repo.Visibility -- Error: could not determine which repository to change.'
          .. '\nPass `-u` and `-r`, or run this inside a repository whose `origin` points at GitHub.'
      )
    end

    M._set_visibility(owner, repository_name, visibility)
  end)
end

---Changes a repository's visibility, with the repository already resolved.
---@param owner string
---@param repository_name string
---@param visibility string `public` or `private`
function M._set_visibility(owner, repository_name, visibility)
  local is_private = visibility == 'private'

  -- Going public exposes the repository and anything in its history to
  -- everyone, and it cannot be meaningfully undone once it has been seen,
  -- forked or indexed. Going private is not a disclosure, so it does not ask.
  if not is_private then
    local choice = vim.fn.confirm(
      'Make `' .. owner .. '/' .. repository_name .. '` public?' .. '\nEverything in it, including its full history, becomes visible to everyone.',
      '&Make public\n&Cancel',
      2,
      'Question'
    )

    if choice ~= 1 then
      return vim.notify('Visibility change cancelled.', vim.log.levels.INFO)
    end
  end

  github.set_repository_visibility(owner, repository_name, is_private, function(changed_ok, result)
    if not changed_ok then
      return agitate_error.throw(result)
    end

    vim.notify('`' .. owner .. '/' .. repository_name .. '` is now ' .. visibility .. '.', vim.log.levels.INFO)
  end)
end

---Reads the owner and repository from a clone argument.
---
---`owner/repo` names both. A bare name takes the account given, which is the
---configured username or the login `gh` reports, matching how `Create` and
---`Init` read theirs.
---@param argument string|nil
---@param username string|nil
---@return string|nil owner
---@return string|nil repository
function M._clone_target(argument, username)
  if type(argument) ~= 'string' or argument == '' then
    return nil
  end

  local owner, repository = argument:match('^([^/]+)/([^/]+)$')

  if owner then
    return owner, repository
  end

  -- Anything else with a slash in it is neither a bare name nor `owner/repo`,
  -- and guessing at it would clone something nobody asked for.
  if argument:find('/') or not username then
    return nil
  end

  return username, argument
end

---Resolves where a clone should land.
---
---A destination is a path, so one that is already absolute or written from the
---home directory is taken as it stands. Joining it onto the working directory
---cloned into `<cwd>/~/src/agitate`, which git creates without complaint, so
---the tree appeared somewhere the user never named.
---@param value string|nil What `-d` was given, if anything
---@param repository string
---@return string
function M._clone_destination(value, repository)
  local target = vim.fs.normalize(value or repository)

  -- The working directory, not the buffer's. Cloning is about where the user
  -- is, not which repository the file they have open belongs to.
  if target:sub(1, 1) ~= '/' then
    target = vim.fn.getcwd() .. '/' .. target
  end

  return (target:gsub('(.)/+$', '%1'))
end

---The topmost directory a clone will have to create to reach its destination.
---
---git creates every directory on the way, so a clone into `a/b/repo` where `a`
---does not exist creates three. A cancel that leaves anything behind leaves
---all of them, and removing only the last one leaves empty directories the
---user never asked for. Walking up stops at the first one that already exists,
---which is the user's and is never touched.
---@param destination string Absolute path
---@return string
function M._clone_root(destination)
  local path = destination
  local parent = path:match('^(.+)/[^/]+$')

  while parent and vim.fn.isdirectory(parent) == 0 do
    path, parent = parent, parent:match('^(.+)/[^/]+$')
  end

  -- Belt and braces. Reaching the top of the tree means nothing on the way
  -- existed, which cannot happen for a real destination under a real working
  -- directory, and removing a directory at that level would be catastrophic.
  if not parent then
    return destination
  end

  return path
end

---Clones a GitHub repository.
---@param optional_parameters? string[] Parameters can be passed in order or explicitly
---with their corresponding flags:
---  -r: `owner/repo`, or a bare repository name under your account. Required.
---  -d: Where to put it. Defaults to the repository name under the working directory.
function M.Clone(optional_parameters)
  local options = require('agitate.config').options
  local parameters, leftover, incomplete = parse_args({ '-r', '-d' }, optional_parameters)

  if #incomplete > 0 then
    return agitate_error.throw('core.repo.Clone -- Error: missing a value for ' .. table.concat(incomplete, ' '))
  end

  if #leftover > 0 then
    return agitate_error.throw('core.repo.Clone -- Error: unrecognised arguments: ' .. table.concat(leftover, ' '))
  end

  local owner, repository = M._clone_target(parameters['-r'], options.github_username)

  if not owner then
    local bare = parameters['-r']

    -- A bare name with no account to put it under is the one case worth
    -- asking `gh` about, and the only reason it can fail here. `Create` and
    -- `Init` resolve their login the same way, so the clone matches them.
    if not options.github_username and type(bare) == 'string' and bare ~= '' and not bare:find('/') then
      return require('agitate.service.token').username(function(login)
        if not login then
          return agitate_error.throw('core.repo.Clone -- Error: no account to clone `' .. bare .. '` from. Pass `owner/repo`, or set `github_username`.')
        end

        local retry = { '-r', login .. '/' .. bare }

        if parameters['-d'] then
          vim.list_extend(retry, { '-d', parameters['-d'] })
        end

        M.Clone(retry)
      end)
    end

    return agitate_error.throw('core.repo.Clone -- Error: no repository to clone. Pass `owner/repo`, or a bare name to clone one of your own.')
  end

  local destination = M._clone_destination(parameters['-d'], repository)

  -- An empty directory is somewhere to clone into, which is what plain `git
  -- clone` does with one, so refusing it only made the user move a directory
  -- they had just made. A directory with anything in it is refused here rather
  -- than left to git, so the message names the destination.
  local existing_destination = vim.fn.isdirectory(destination) == 1

  if existing_destination and #vim.fn.readdir(destination) > 0 then
    return agitate_error.throw('core.repo.Clone -- Error: `' .. destination .. '` already exists and is not empty. Pass another destination.')
  end

  local protocol = options.repo.init.remote_protocol

  if protocol ~= nil and protocol ~= 'https' and protocol ~= 'ssh' then
    return agitate_error.throw('core.repo.Clone -- Error: `repo.init.remote_protocol` expects `https` or `ssh`, got `' .. tostring(protocol) .. '`')
  end

  -- Registered before anything is looked up or resolved, the way the transport
  -- does it: finding a credential can sit for seconds on a locked password
  -- manager, and for that whole window the clone is something the user can see
  -- and stop.
  --
  -- Labelled with the repository rather than the URL. A row carries a progress
  -- bar, a percentage, a timer and the phase beside it, and the URL pushed
  -- that past the width of an ordinary split.
  --
  -- The command it was started by is kept, so `r` in the registry can run it
  -- again. The destination is the one that was resolved, not the one that was
  -- typed, so a retry lands where the first attempt did.
  local id = operations.start({
    kind = 'git',
    label = 'clone ' .. owner .. '/' .. repository,
    target = destination,
    retryable = true,
    inputs = { command = 'AgitateRepoClone', args = { '-r', owner .. '/' .. repository, '-d', destination } },
  })

  local url = util.build_github_remote_url(owner, repository, protocol)
  local service_token = require('agitate.service.token')

  -- Read before the clone runs, while the answer is still "what was here
  -- before Agitate touched anything". A destination that was already there is
  -- the user's: the clone fills it, and a cancel empties it again rather than
  -- taking the directory with it.
  local created_root = not existing_destination and M._clone_root(destination) or nil

  local function clone(token)
    local record = operations.get(id)

    -- Cancelled while the credential was being found. Nothing has been written
    -- yet, so there is nothing to clean up and nothing to report but the
    -- cancel.
    if record ~= nil and (record.state == 'cancelling' or record.state == 'cancelled') then
      return vim.notify('Clone cancelled.', vim.log.levels.INFO)
    end

    M._clone(url, destination, token, id, created_root)
  end

  -- ssh authenticates with the user's keys, so there is nothing to ask about
  -- and nothing a token would be used for.
  if url:sub(1, 8) ~= 'https://' then
    return clone(nil)
  end

  -- A token the session already resolved costs nothing to use, and a private
  -- repository would need it anyway.
  local cached = service_token.cached()

  if cached then
    return clone(cached)
  end

  -- Nothing in hand, so the question is whether this needs a credential at
  -- all. Asked anonymously, because prompting a password manager for a clone
  -- that does not need one is the habit-forming noise the session cache exists
  -- to avoid.
  github.is_public(owner, repository, function(known, public)
    if known and public then
      return clone(nil)
    end

    -- Private, absent, or not known, so a credential is needed after all.
    -- Quietly first, because the cache and `gh` answer without stopping to ask
    -- anyone. Only when neither has one does the configured command run, which
    -- is the source that can prompt for a master password or a hardware key.
    -- This is the point where asking is earned: the clone cannot go ahead
    -- without a credential, and the user asked for the clone.
    service_token.resolve(function(quiet_token)
      if quiet_token then
        return clone(quiet_token)
      end

      service_token.resolve(clone)
    end, { quiet = true })
  end)
end

---Runs the clone once the credential is settled.
---@param url string
---@param destination string
---@param token string|nil
---@param id number|nil The record registered before the resolution
---@param created_root string|nil The topmost directory the clone had to create
function M._clone(url, destination, token, id, created_root)
  local env = {
    -- Not optional. Cloning a private repository over https makes git ask for
    -- credentials, and under `vim.system` there is no terminal to ask on, so
    -- without this the process waits forever for input that cannot arrive.
    GIT_TERMINAL_PROMPT = '0',
  }

  -- Only https authenticates with a credential. ssh uses the user's keys, and
  -- putting the token in the environment of a clone that cannot use it would
  -- expose it for nothing.
  if token and url:sub(1, 8) == 'https://' then
    -- The credential goes in the environment, which only this user can read,
    -- rather than in the argument vector, which anything running as this user
    -- can read out of `/proc/<pid>/cmdline` while the clone is open.
    --
    -- Set through `GIT_CONFIG_*` rather than `git -c`: both are one-shot and
    -- neither is written into the clone's config, but a `-c` would sit ahead
    -- of the subcommand in the argument vector, where a progress flag can no
    -- longer be placed after it.
    env.AGITATE_TOKEN = token

    -- Two entries. The first clears whatever helpers the user has configured,
    -- so theirs does not answer first for a clone meant to use this
    -- credential. The second is scoped to GitHub over https: an unscoped
    -- helper offers the token to whatever host git ends up talking to, a
    -- redirect included.
    env.GIT_CONFIG_COUNT = '2'
    env.GIT_CONFIG_KEY_0 = 'credential.helper'
    env.GIT_CONFIG_VALUE_0 = ''
    env.GIT_CONFIG_KEY_1 = 'credential.https://github.com.helper'
    env.GIT_CONFIG_VALUE_1 = '!f(){ echo username=x; echo "password=$AGITATE_TOKEN"; };f'
  end

  util.git_async({ 'clone', url, destination }, {
    id = id,
    label = 'clone ' .. url,
    target = destination,
    progress = true,
    env = env,
  }, function(output, cloned, cancelled)
    if cloned then
      return vim.notify('Cloned into ' .. destination .. '.', vim.log.levels.INFO)
    end

    if cancelled then
      -- With no created root, the destination was already there: its contents
      -- go and the directory stays.
      return M._clean_clone(created_root or destination, created_root == nil)
    end

    local reported = table.concat(output, '\n')

    -- git names an authentication failure in its own words, which differ by
    -- version and by transport, so the test is deliberately loose. Worth
    -- separating from a plain failure: this is the one the user can do
    -- something about, and a private repository and an absent one look alike
    -- from here.
    local complaint = reported:lower()
    local unauthenticated = complaint:find('authentication failed') ~= nil or complaint:find('could not read username') ~= nil

    -- The same signal the transport acts on for a 401: a credential that did
    -- not open the repository is not the session's answer any more, so a
    -- retry resolves a fresh one rather than offering the same dead token.
    --
    -- `repository not found` is deliberately not one of these. The credential
    -- may be perfectly good and the repository genuinely absent, and dropping
    -- it there would send the user back to their password manager for nothing.
    if unauthenticated and token then
      require('agitate.service.token').invalidate()
    end

    if unauthenticated or complaint:find('repository not found') then
      return agitate_error.throw(
        'core.repo.Clone -- Error: '
          .. url
          .. ' needs a credential Agitate does not have, or does not exist.'
          .. '\nLog in with `gh` or set `github_access_token_cmd`, then press `r` in `:AgitateOpList` to try again.\n'
          .. reported
      )
    end

    agitate_error.throw('core.repo.Clone -- Error: could not clone ' .. url .. '.\n' .. reported)
  end)
end

---Removes what a cancelled clone wrote into a directory that was already there.
---
---The directory itself stays: the user made it. It was empty when the clone
---started, which is the only reason it was cloned into, so everything in it now
---came from the clone and nothing here has to guess.
---@param destination string
function M._empty_clone(destination)
  local entries = vim.fn.readdir(destination)

  if #entries == 0 then
    return vim.notify('Cancelled. Nothing was left behind in ' .. destination .. '.', vim.log.levels.INFO)
  end

  local id = operations.start({ kind = 'clean', label = 'empty ' .. destination, target = destination })
  local emptied = true

  for _, entry in ipairs(entries) do
    emptied = vim.fn.delete(destination .. '/' .. entry, 'rf') == 0 and emptied
  end

  operations.finish(id, emptied and 'done' or 'failed')

  if not emptied then
    return agitate_error.throw('core.repo.Clone -- Error: cancelled, but `' .. destination .. '` could not be emptied.')
  end

  vim.notify('Cancelled. Emptied the half written clone out of ' .. destination .. ', which was here before.', vim.log.levels.INFO)
end

---Removes what a cancelled clone left behind, as an operation of its own.
---
---Visible in the registry rather than silent: it deletes a directory tree, and
---work that deletes something the user can see should be something they can
---see too.
---
---Usually there is nothing to remove. A cancel sends `SIGTERM` first, and git
---removes the partial clone it created before it exits, so only a clone that
---had to be killed outright leaves a directory behind. Reporting that as a
---removal that failed told the user to clean up something already gone.
---@param destination string What to remove: the clone, or the topmost directory created to hold it
---@param keep_directory boolean|nil The destination was the user's, so empty it rather than removing it
function M._clean_clone(destination, keep_directory)
  if vim.fn.isdirectory(destination) == 0 then
    return vim.notify('Cancelled. Nothing was left behind at ' .. destination .. '.', vim.log.levels.INFO)
  end

  if keep_directory then
    return M._empty_clone(destination)
  end

  local id = operations.start({ kind = 'clean', label = 'remove ' .. destination, target = destination })
  local removed = vim.fn.delete(destination, 'rf') == 0

  operations.finish(id, removed and 'done' or 'failed')

  if not removed then
    return agitate_error.throw('core.repo.Clone -- Error: cancelled, but `' .. destination .. '` could not be removed.')
  end

  vim.notify('Cancelled. Removed the half written clone at ' .. destination .. '.', vim.log.levels.INFO)
end

return M
