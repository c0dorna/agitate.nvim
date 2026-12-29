describe('util', function()
  local util = require('agitate.util')

  ---Runs an asynchronous call and waits for its callback.
  ---
  ---The callbacks fire through `vim.schedule`, so a spec that read the result
  ---straight after the call would read it before it existed.
  ---@param fn fun(callback: fun(...))
  ---@return any ...
  local function settled(fn)
    local result = nil

    fn(function(...)
      result = { ... }
    end)

    vim.wait(2000, function()
      return result ~= nil
    end)

    return unpack(result or {})
  end
  describe('flatten_table', function()
    it('joins lines with a single space and no leading space', function()
      assert.are.equal('one two three', util.flatten_table({ 'one', 'two', 'three' }))
    end)

    it('returns an empty string for an empty table', function()
      assert.are.equal('', util.flatten_table({}))
    end)

    it('skips the requested number of leading lines', function()
      assert.are.equal('three', util.flatten_table({ 'one', 'two', 'three' }, { skip = 2 }))
    end)

    it('returns an empty string when skip covers every line', function()
      assert.are.equal('', util.flatten_table({ 'one' }, { skip = 5 }))
    end)
  end)

  describe('parse_git_progress', function()
    it('reads a phase and a fraction from a progress line', function()
      local phase, fraction = util.parse_git_progress('Receiving objects:  42% (123/456)\r')

      assert.are.equal('Receiving objects', phase)
      assert.are.equal(0.42, fraction)
    end)

    it('takes the last update in a chunk of several', function()
      local _, fraction = util.parse_git_progress('Receiving objects:  10% (1/10)\rReceiving objects:  90% (9/10)\r')

      assert.are.equal(0.9, fraction)
    end)

    it('keeps an incomplete update as the remainder', function()
      local phase, fraction, remainder = util.parse_git_progress('Receiving objects:  10% (1/10)\rResolving del')

      assert.are.equal('Receiving objects', phase)
      assert.are.equal(0.1, fraction)
      assert.are.equal('Resolving del', remainder)
    end)

    it('joins an update split across two reads', function()
      local _, _, remainder = util.parse_git_progress('Resolving deltas:  5')
      local phase, fraction = util.parse_git_progress(remainder .. '0% (5/10)\r')

      assert.are.equal('Resolving deltas', phase)
      assert.are.equal(0.5, fraction)
    end)

    it('reports nothing for output that carries no progress', function()
      local phase, fraction, remainder = util.parse_git_progress('fatal: repository not found\n')

      assert.is_nil(phase)
      assert.is_nil(fraction)
      assert.are.equal('', remainder)
    end)
  end)

  describe('parse_github_remote', function()
    it('parses an https remote', function()
      local owner, repository = util.parse_github_remote('https://github.com/octocat/hello.git')

      assert.are.equal('octocat', owner)
      assert.are.equal('hello', repository)
    end)

    it('parses an https remote with no .git suffix', function()
      local owner, repository = util.parse_github_remote('https://github.com/octocat/hello')

      assert.are.equal('octocat', owner)
      assert.are.equal('hello', repository)
    end)

    it('parses the scp style ssh remote', function()
      local owner, repository = util.parse_github_remote('git@github.com:octocat/hello.git')

      assert.are.equal('octocat', owner)
      assert.are.equal('hello', repository)
    end)

    it('keeps a dot inside the repository name', function()
      local _, repository = util.parse_github_remote('git@github.com:octocat/agitate.nvim.git')

      assert.are.equal('agitate.nvim', repository)
    end)

    it('parses the full ssh url form', function()
      local owner, repository = util.parse_github_remote('ssh://git@github.com/octocat/hello.git')

      assert.are.equal('octocat', owner)
      assert.are.equal('hello', repository)
    end)

    it('parses the full ssh url form with a port', function()
      local owner, repository = util.parse_github_remote('ssh://git@github.com:443/octocat/hello.git')

      assert.are.equal('octocat', owner)
      assert.are.equal('hello', repository)
    end)

    -- `github.com.evil.com` is a different host that merely starts the same
    -- way; resolving it as GitHub would send a token to it.
    it('rejects a lookalike host that only starts with github.com', function()
      assert.is_nil(util.parse_github_remote('ssh://git@github.com.evil.com/octocat/hello.git'))
      -- digits with no colon are not a port
      assert.is_nil(util.parse_github_remote('ssh://git@github.com443/octocat/hello.git'))
      assert.is_nil(util.parse_github_remote('https://github.com.evil.com/octocat/hello.git'))
    end)

    it('returns nil for a remote that is not GitHub', function()
      local owner, repository = util.parse_github_remote('https://gitlab.com/octocat/hello.git')

      assert.is_nil(owner)
      assert.is_nil(repository)
    end)

    it('returns nil for a nil or malformed url', function()
      assert.is_nil(util.parse_github_remote(nil))
      assert.is_nil(util.parse_github_remote('not a url'))
    end)
  end)

  describe('origin_repository', function()
    ---Creates a repository with a known `origin` and moves into it.
    ---
    ---Asserting against Agitate's own checkout passed here and would fail for
    ---anyone who forked the repository, cloned it under a different remote, or
    ---ran the suite from a mirror. A scratch repository makes the expected
    ---owner a property of the test rather than of whoever is running it.
    local function with_origin(url, body)
      local previous = vim.fn.getcwd()
      local directory = vim.fn.tempname()

      vim.fn.mkdir(directory, 'p')
      vim.fn.system({ 'git', '-C', directory, 'init' })

      if url then
        vim.fn.system({ 'git', '-C', directory, 'remote', 'add', 'origin', url })
      end

      vim.fn.chdir(directory)

      local called_ok, err = pcall(body)

      vim.fn.chdir(previous)
      vim.fn.delete(directory, 'rf')

      assert(called_ok, err)
    end

    it('reads the owner and repository from an https origin', function()
      with_origin('https://github.com/octocat/hello.git', function()
        local owner, repository = settled(util.origin_repository)

        assert.are.equal('octocat', owner)
        assert.are.equal('hello', repository)
      end)
    end)

    it('reads them from an ssh origin', function()
      with_origin('git@github.com:octocat/hello.git', function()
        local owner, repository = settled(util.origin_repository)

        assert.are.equal('octocat', owner)
        assert.are.equal('hello', repository)
      end)
    end)

    it('returns nil when origin is not a GitHub remote', function()
      with_origin('https://gitlab.com/octocat/hello.git', function()
        assert.is_nil(settled(util.origin_repository))
      end)
    end)

    it('returns nil when there is no origin at all', function()
      with_origin(nil, function()
        assert.is_nil(settled(util.origin_repository))
      end)
    end)
  end)

  describe('build_github_remote_url', function()
    it('builds an https remote by default', function()
      assert.are.equal('https://github.com/octocat/hello.git', util.build_github_remote_url('octocat', 'hello'))
    end)

    it('builds an https remote when asked explicitly', function()
      assert.are.equal('https://github.com/octocat/hello.git', util.build_github_remote_url('octocat', 'hello', 'https'))
    end)

    it('builds the scp style form for ssh', function()
      assert.are.equal('git@github.com:octocat/hello.git', util.build_github_remote_url('octocat', 'hello', 'ssh'))
    end)

    it('rejects an unrecognised protocol instead of assuming https', function()
      assert.is_false(pcall(util.build_github_remote_url, 'octocat', 'hello', 'htps'))
    end)

    it('always ends in .git', function()
      for _, protocol in ipairs({ 'https', 'ssh' }) do
        assert.is_truthy(util.build_github_remote_url('octocat', 'hello', protocol):find('%.git$'))
      end
    end)
  end)

  describe('current_branch', function()
    ---Creates a repository on a known branch, with one commit, and moves into it.
    ---
    ---A scratch repository rather than Agitate's own checkout: a
    ---`pull_request` workflow run checks out a detached merge commit, where
    ---there is correctly no branch name to report.
    ---
    ---The commit is required, because `git rev-parse HEAD` exits 128 on an
    ---unborn branch, and it carries its own identity because a CI runner has
    ---none configured.
    local function in_repository(name, body)
      local previous = vim.fn.getcwd()
      local directory = vim.fn.tempname()

      vim.fn.mkdir(directory, 'p')
      vim.fn.system({ 'git', '-C', directory, 'init', '-b', name })
      vim.fn.system({
        'git',
        '-C',
        directory,
        '-c',
        'user.name=agitate tests',
        '-c',
        'user.email=tests@agitate.invalid',
        'commit',
        '--allow-empty',
        '-m',
        'init',
        '--no-gpg-sign',
      })

      vim.fn.chdir(directory)

      local called_ok, err = pcall(body)

      vim.fn.chdir(previous)
      vim.fn.delete(directory, 'rf')

      assert(called_ok, err)
    end

    it('reports the checked out branch', function()
      in_repository('trunk', function()
        assert.are.equal('trunk', settled(util.current_branch))
      end)
    end)

    it('reports a branch whose name contains slashes', function()
      in_repository('feature/nested/name', function()
        assert.are.equal('feature/nested/name', settled(util.current_branch))
      end)
    end)

    -- `rev-parse --abbrev-ref HEAD` exits 128 before the first commit, so a
    -- freshly initialised repository reported no branch despite having one.
    it('reports the branch of a repository with no commits yet', function()
      local previous = vim.fn.getcwd()
      local directory = vim.fn.tempname()

      vim.fn.mkdir(directory, 'p')
      vim.fn.system({ 'git', '-C', directory, 'init', '-b', 'trunk' })
      vim.fn.chdir(directory)

      local name = settled(util.current_branch)

      vim.fn.chdir(previous)
      vim.fn.delete(directory, 'rf')

      assert.are.equal('trunk', name)
    end)

    it('returns nil outside a repository', function()
      local previous = vim.fn.getcwd()
      local directory = vim.fn.tempname()

      vim.fn.mkdir(directory, 'p')
      vim.fn.chdir(directory)

      local name = settled(util.current_branch)

      vim.fn.chdir(previous)
      vim.fn.delete(directory, 'rf')

      assert.is_nil(name)
    end)
  end)

  describe('build_github_html_url', function()
    it('builds a url with no trailing slash', function()
      assert.are.equal('https://github.com/octocat/hello', util.build_github_html_url('octocat', 'hello'))
    end)
  end)

  describe('encode_path_segment', function()
    it('leaves the unreserved set alone', function()
      assert.are.equal('mit-2.0_a~b', util.encode_path_segment('mit-2.0_a~b'))
    end)

    -- Verified against the API: both `C++` and `C%2B%2B` resolve, so encoding
    -- is safe, and a future name with `#` or a space would otherwise change
    -- which endpoint the request reaches.
    it('encodes characters that would change the URL', function()
      assert.are.equal('C%2B%2B', util.encode_path_segment('C++'))
      assert.are.equal('C%23', util.encode_path_segment('C#'))
      assert.are.equal('a%20b', util.encode_path_segment('a b'))
    end)
  end)

  describe('buffer_directory', function()
    it('returns the working directory for a buffer with no file', function()
      local previous_buffer = vim.api.nvim_get_current_buf()

      vim.api.nvim_set_current_buf(vim.api.nvim_create_buf(false, true))
      local resolved = util.buffer_directory()
      vim.api.nvim_set_current_buf(previous_buffer)

      assert.are.equal(vim.fn.getcwd(), resolved)
    end)

    -- This is what decides which repository every git command acts on, so the
    -- buffer has to win over the working directory.
    it("returns the current buffer's directory, not the working directory", function()
      local directory = vim.fn.tempname()
      vim.fn.mkdir(directory, 'p')
      vim.fn.writefile({ 'x' }, directory .. '/file.txt')

      local previous_buffer = vim.api.nvim_get_current_buf()

      -- A buffer of its own. `:edit` takes over an empty current one, which then stays
      -- behind and decides the repository for every spec after this.
      vim.api.nvim_set_current_buf(vim.fn.bufadd(directory .. '/file.txt'))
      local resolved = util.buffer_directory()
      vim.api.nvim_set_current_buf(previous_buffer)

      assert.are.equal(vim.fn.resolve(directory), vim.fn.resolve(resolved))
    end)
  end)

  describe('git', function()
    ---Builds a repository on `branch_name` with one commit.
    local function repository(branch_name)
      local directory = vim.fn.tempname()

      vim.fn.mkdir(directory, 'p')
      vim.fn.system({ 'git', '-C', directory, 'init', '-b', branch_name })
      vim.fn.system({
        'git',
        '-C',
        directory,
        '-c',
        'user.name=agitate tests',
        '-c',
        'user.email=tests@agitate.invalid',
        'commit',
        '--allow-empty',
        '-m',
        'init',
        '--no-gpg-sign',
      })

      return directory
    end

    ---Drives `git_async` to completion, so these cases read sequentially.
    ---
    ---They exercise the real git, one command after another, and each depends
    ---on the one before it having finished.
    ---@param argv string[]
    ---@param directory string|nil
    ---@return string[] output
    ---@return boolean ok
    local function git(argv, directory)
      local output, ok = nil, nil

      require('agitate.util').git_async(argv, { directory = directory, register = false }, function(lines, succeeded)
        output, ok = lines, succeeded
      end)

      vim.wait(5000, function()
        return ok ~= nil
      end)

      return output or {}, ok == true
    end

    it('reports success and failure', function()
      local directory = repository('main')

      local _, ok = git({ 'rev-parse', 'HEAD' }, directory)
      assert.is_true(ok)

      local output, failed = git({ 'branch', '-d', 'no-such-branch' }, directory)
      assert.is_false(failed)
      -- git writes this to stderr, which a stdout-only runner would have lost.
      assert.is_truthy(table.concat(output, '\n'):lower():find('not found'))
    end)

    it('runs in the directory it is given', function()
      local directory = repository('given-repo')

      local output, ok = git({ 'symbolic-ref', '--short', 'HEAD' }, directory)

      assert.is_true(ok)
      assert.are.equal('given-repo', output[1])
    end)
  end)
end)

describe('util.origin_repository', function()
  local util = require('agitate.util')
  local original_async

  before_each(function()
    original_async = util.git_async
  end)

  after_each(function()
    util.git_async = original_async
  end)

  -- A caller that has to explain the answer needs to know which of the two
  -- cases it got: no remote at all, or one pointing somewhere else.
  it('hands back a remote it could not read as a GitHub one', function()
    util.git_async = function(_, _, callback)
      callback({ 'git@gitlab.com:acme/agitate.git' }, true, false)
    end

    local owner, repository, remote
    util.origin_repository(function(value_owner, value_repository, value_remote)
      owner, repository, remote = value_owner, value_repository, value_remote
    end)

    assert.is_nil(owner)
    assert.is_nil(repository)
    assert.are.equal('git@gitlab.com:acme/agitate.git', remote)
  end)

  -- A remote can carry the credential in it, and the caller that asks for this
  -- is the one that writes it into a health report and `:messages`.
  it('strips a credential out of a remote it hands back', function()
    util.git_async = function(_, _, callback)
      callback({ 'https://octocat:ghp_secret@gitlab.com/acme/agitate.git' }, true, false)
    end

    local remote
    util.origin_repository(function(_, _, value_remote)
      remote = value_remote
    end)

    assert.are.equal('https://gitlab.com/acme/agitate.git', remote)
    assert.is_nil(remote:find('ghp_secret', 1, true))
  end)

  it('leaves an scp style remote as it is, having no password to strip', function()
    util.git_async = function(_, _, callback)
      callback({ 'git@gitlab.com:acme/agitate.git' }, true, false)
    end

    local remote
    util.origin_repository(function(_, _, value_remote)
      remote = value_remote
    end)

    assert.are.equal('git@gitlab.com:acme/agitate.git', remote)
  end)

  it('hands back nothing at all when there is no origin', function()
    util.git_async = function(_, _, callback)
      callback({ 'fatal: No such remote' }, false, false)
    end

    local owner, remote
    util.origin_repository(function(value_owner, _, value_remote)
      owner, remote = value_owner, value_remote
    end)

    assert.is_nil(owner)
    assert.is_nil(remote)
  end)

  it('reports no remote for a GitHub origin it read', function()
    util.git_async = function(_, _, callback)
      callback({ 'https://github.com/acme/agitate.git' }, true, false)
    end

    local owner, repository, remote
    util.origin_repository(function(value_owner, value_repository, value_remote)
      owner, repository, remote = value_owner, value_repository, value_remote
    end)

    assert.are.equal('acme', owner)
    assert.are.equal('agitate', repository)
    assert.is_nil(remote)
  end)
end)

describe('util.git_async', function()
  local util = require('agitate.util')
  local operations = require('agitate.operations')
  local original_system, original_defer
  local command, system_opts, on_exit, killed, start_fails

  before_each(function()
    original_system, original_defer = vim.system, operations._defer
    command, system_opts, on_exit, killed, start_fails = nil, nil, nil, {}, false

    operations._defer = function() end

    vim.system = function(argv, opts, callback)
      if start_fails then
        error('no git here')
      end

      command, system_opts, on_exit = argv, opts, callback

      local log = killed

      return {
        kill = function(_, signal)
          log[#log + 1] = signal
        end,
      }
    end
  end)

  after_each(function()
    vim.system, operations._defer = original_system, original_defer
  end)

  it('runs git in the given directory', function()
    util.git_async({ 'status' }, { directory = '/tmp/elsewhere' }, function() end)

    assert.are.same({ 'git', '-C', '/tmp/elsewhere', 'status' }, command)
  end)

  it('asks git for progress only when progress is wanted', function()
    util.git_async({ 'clone', 'url' }, {}, function() end)
    assert.are.equal(0, vim.fn.index(command, '--progress') + 1)

    util.git_async({ 'clone', 'url' }, { progress = true }, function() end)
    assert.is_true(vim.fn.index(command, '--progress') >= 0)
  end)

  -- Asserted by position, not by membership. Every push ends in `--` and a
  -- ref, and git reads anything after `--` as a refspec, so a `--progress`
  -- appended to the end asks to push a branch by that name.
  it('asks for progress right after the subcommand, never after a refspec', function()
    util.git_async({ 'push', '-u', 'origin', '--', 'feature' }, { directory = '/tmp/here', progress = true }, function() end)

    assert.are.same({ 'git', '-C', '/tmp/here', 'push', '--progress', '-u', 'origin', '--', 'feature' }, command)
  end)

  -- The whole private clone rests on this hop. Dropping it would leave the
  -- suite green and every authenticated clone asking for a password that
  -- cannot be typed.
  it('hands the environment it was given to the process', function()
    util.git_async({ 'clone', 'url' }, { env = { GIT_TERMINAL_PROMPT = '0', AGITATE_TOKEN = 'ghp_secret' } }, function() end)

    assert.are.equal('0', system_opts.env.GIT_TERMINAL_PROMPT)
    assert.are.equal('ghp_secret', system_opts.env.AGITATE_TOKEN)
    assert.is_nil(table.concat(command, ' '):find('ghp_secret', 1, true))
  end)

  -- A caller that had to register before it had a command to run, as the
  -- clone does while a password manager answers, hands its record in.
  it('uses a record it was given rather than starting a second one', function()
    local id = operations.start({ kind = 'git', label = 'clone acme/agitate' })

    assert.are.equal(id, util.git_async({ 'clone', 'url' }, { id = id }, function() end))

    on_exit({ code = 0, stdout = '' })

    assert.are.equal('done', operations.get(id).state)
  end)

  it('calls back exactly once with the output and the result', function()
    local calls, lines, ok = 0, nil, nil

    util.git_async({ 'status' }, {}, function(output, succeeded)
      calls = calls + 1
      lines, ok = output, succeeded
    end)

    system_opts.stderr(nil, 'warning: something\n')
    on_exit({ code = 0, stdout = 'On branch main\n' })
    vim.wait(50, function()
      return calls > 0
    end)

    assert.are.equal(1, calls)
    assert.is_true(ok)
    assert.are.same({ 'On branch main', 'warning: something' }, lines)
  end)

  it('calls back when the process cannot start at all', function()
    start_fails = true

    local ok = nil

    util.git_async({ 'status' }, {}, function(_, succeeded)
      ok = succeeded
    end)

    vim.wait(50, function()
      return ok ~= nil
    end)

    assert.is_false(ok)
  end)

  it('registers an operation by default and skips it on request', function()
    local registered = util.git_async({ 'status' }, { label = 'status' }, function() end)
    local skipped = util.git_async({ 'symbolic-ref', 'HEAD' }, { register = false }, function() end)

    assert.is_not_nil(operations.get(registered))
    assert.is_nil(skipped)
  end)

  it('puts the phase and the fraction on the record', function()
    local id = util.git_async({ 'clone', 'url' }, { progress = true }, function() end)

    system_opts.stderr(nil, 'Receiving objects:  42% (42/100)\r')

    assert.are.equal('Receiving objects', operations.get(id).phase)
    assert.are.equal(0.42, operations.get(id).progress)
  end)

  it('reports a cancelled process as cancelled rather than as a failure', function()
    local cancelled = nil

    local id = util.git_async({ 'clone', 'url' }, {}, function(_, _, was_cancelled)
      cancelled = was_cancelled
    end)

    operations.cancel(id)
    -- The shape Neovim really delivers for a killed process: the exit code is
    -- zero and the signal carries the reason. A stub with `code = nil` made
    -- this pass against code that only ever read the exit code.
    on_exit({ signal = 15, code = 0, stdout = '' })
    vim.wait(50, function()
      return cancelled ~= nil
    end)

    assert.is_true(cancelled)
    assert.are.equal('cancelled', operations.get(id).state)
  end)

  -- The signal is sent and the process finishes on its own before it lands.
  -- The work happened, so reporting it as cancelled would tell the user their
  -- branch was not pushed when it was.
  it('reports a success that lands inside the cancel window as a success', function()
    local ok, cancelled = nil, nil

    local id = util.git_async({ 'push' }, {}, function(_, succeeded, was_cancelled)
      ok, cancelled = succeeded, was_cancelled
    end)

    operations.cancel(id)
    on_exit({ code = 0, stdout = 'Everything up-to-date\n' })
    vim.wait(50, function()
      return ok ~= nil
    end)

    assert.is_true(ok)
    assert.is_false(cancelled)
  end)

  -- Progress arrives on stderr, and a failed push would otherwise hand the
  -- caller dozens of `Receiving objects` lines with the reason buried at the
  -- end, inside a notification. The record keeps them; the caller gets the
  -- part that explains the failure.
  it('keeps progress chatter out of what it hands back', function()
    local lines = nil

    local id = util.git_async({ 'push' }, { progress = true }, function(output)
      lines = output
    end)

    system_opts.stderr(nil, 'Receiving objects:  42% (42/100)\r')
    system_opts.stderr(nil, 'Receiving objects: 100% (100/100), done.\r\n')
    system_opts.stderr(nil, 'error: failed to push some refs\n')
    on_exit({ code = 1, stdout = '' })
    vim.wait(50, function()
      return lines ~= nil
    end)

    assert.are.same({ 'error: failed to push some refs' }, lines)
    assert.is_true(#operations.get(id).output > 1)
  end)
end)

describe('util.current_branch', function()
  local util = require('agitate.util')
  local original_async
  local captured

  before_each(function()
    original_async = util.git_async
    captured = nil

    util.git_async = function(_, opts, callback)
      captured = opts

      callback({ 'main' }, true, false)
    end
  end)

  after_each(function()
    util.git_async = original_async
  end)

  -- A command that resolved its repository once has to be able to say which,
  -- or the branch it reads comes from wherever the user has moved to since.
  it('reads the branch of the repository it was given', function()
    util.current_branch(function() end, '/tmp/elsewhere')

    assert.are.equal('/tmp/elsewhere', captured.directory)
  end)

  it('falls back to the buffer when it was given none', function()
    util.current_branch(function() end)

    assert.is_nil(captured.directory)
  end)
end)

describe('util.git_sequence', function()
  local util = require('agitate.util')
  local original_async
  local calls

  before_each(function()
    original_async = util.git_async
    calls = {}

    util.git_async = function(argv, opts, callback)
      calls[#calls + 1] = { argv = argv, opts = opts }

      callback({}, true, false)
    end
  end)

  after_each(function()
    util.git_async = original_async
  end)

  it('runs every step in order with the shared options', function()
    util.git_sequence({ { 'init' }, { 'add', '.' } }, { directory = '/tmp/here' }, function() end)

    assert.are.equal(2, #calls)
    assert.are.same({ 'add', '.' }, calls[2].argv)
    assert.are.equal('/tmp/here', calls[2].opts.directory)
  end)

  -- `git push` reports progress and `git init` has no such flag, so one shared
  -- value for the whole sequence can only be wrong for one of them.
  it('lets a step carry options the others do not', function()
    util.git_sequence({ { 'init' }, { 'push', '-u', 'origin', 'main', opts = { progress = true } } }, { directory = '/tmp/here' }, function() end)

    assert.is_nil(calls[1].opts.progress)
    assert.is_true(calls[2].opts.progress)
    assert.are.equal('/tmp/here', calls[2].opts.directory)
  end)

  it('stops at the first step that fails and says which it was', function()
    util.git_async = function(argv, _, callback)
      calls[#calls + 1] = { argv = argv }

      callback({ 'nothing to commit' }, argv[1] ~= 'commit', false)
    end

    local ran, step, output = nil, nil, nil
    util.git_sequence({ { 'add', '.' }, { 'commit', '-m', 'first' }, { 'push' } }, {}, function(succeeded, failed, lines)
      ran, step, output = succeeded, failed, lines
    end)

    assert.is_false(ran)
    assert.are.same({ 'commit', '-m', 'first' }, step)
    assert.are.same({ 'nothing to commit' }, output)
    assert.are.equal(2, #calls)
  end)
end)
