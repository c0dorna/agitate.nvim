describe('core.branch', function()
  local branch = require('agitate.core.branch')

  ---Runs an asynchronous call and waits for its callback.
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

  describe('plan_delete', function()
    it('deletes the branch that was asked for', function()
      local plan = branch._plan_delete('feature', 'main')

      assert.is_true(plan.ok)
      assert.are.equal('feature', plan.branch)
    end)

    -- git itself refuses this, and switching away on the user's behalf would be
    -- a surprising side effect of asking to delete something.
    it('refuses to delete the current branch', function()
      local plan = branch._plan_delete('main', 'main')

      assert.is_false(plan.ok)
      assert.is_truthy(plan.reason:find('current branch', 1, true))
    end)

    -- There is no default. Defaulting to the current branch and then refusing
    -- to delete the current branch made the no argument form unusable.
    it('refuses when no branch is named', function()
      for _, given in ipairs({ '' }) do
        local plan = branch._plan_delete(given, 'main')

        assert.is_false(plan.ok)
        assert.is_truthy(plan.reason:find('no branch name given', 1, true))
      end

      local plan = branch._plan_delete(nil, 'main')

      assert.is_false(plan.ok)
      assert.is_truthy(plan.reason:find('no branch name given', 1, true))
    end)
  end)

  describe('confirm_prompt', function()
    it('names both targets when the remote branch exists', function()
      local prompt = branch._confirm_prompt('feature', true, 'origin')

      assert.is_truthy(prompt:find('feature', 1, true))
      assert.is_truthy(prompt:find('origin', 1, true))
      assert.is_truthy(prompt:find('locally and from', 1, true))
    end)

    it('says the remote is left alone without claiming what is on it', function()
      local prompt = branch._confirm_prompt('feature', false, 'origin')

      assert.is_truthy(prompt:find('left alone', 1, true))
      -- The check is local, so the prompt must not assert the remote's state.
      assert.is_nil(prompt:find('no counterpart', 1, true))
    end)
  end)

  describe('exists_on_remote', function()
    -- Generated per run rather than hard coded. A fixed name is a bet that
    -- nobody ever pushes a branch called that, and the test would then fail
    -- while the code was right.
    it('is false for a branch that does not exist', function()
      local name = 'agitate-absent-' .. vim.fn.sha256(tostring(vim.uv.hrtime())):sub(1, 12)

      local exists = nil

      branch._exists_on_remote('origin', name, nil, function(found)
        exists = found
      end)

      vim.wait(2000, function()
        return exists ~= nil
      end)

      assert.is_false(exists)
    end)
  end)
  describe('git', function()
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

    ---Creates a repository with one commit and moves into it.
    local function in_repository(body)
      local previous = vim.fn.getcwd()
      local directory = vim.fn.tempname()

      vim.fn.mkdir(directory, 'p')
      vim.fn.system({ 'git', '-C', directory, 'init', '-b', 'main' })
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

      assert(called_ok, err)
    end

    it('reports success and failure through its second return value', function()
      in_repository(function()
        local _, ok = git({ 'rev-parse', 'HEAD' })
        assert.is_true(ok)

        local output, failed = git({ 'branch', '-d', 'no-such-branch' })
        assert.is_false(failed)
        assert.is_true(#output > 0)
        -- git writes this to stderr, which `systemlist` did not capture, so the
        -- reason used to be lost entirely.
        assert.is_truthy(table.concat(output, '\n'):lower():find('not found'))
      end)
    end)

    -- `|` is a valid git ref character and an Ex command separator. Routed
    -- through `vim.cmd('G branch -d ' .. ref)` the suffix ran as a second Ex
    -- command, so a branch named `topic|qall` quit Neovim on delete.
    it('handles a ref containing a pipe as one argument', function()
      in_repository(function()
        local _, created = git({ 'branch', 'topic|qall' })
        assert.is_true(created)

        local _, deleted = git({ 'branch', '-D', 'topic|qall' })
        assert.is_true(deleted)

        local _, gone = git({ 'rev-parse', '--verify', '--quiet', 'refs/heads/topic|qall' })
        assert.is_false(gone)
      end)
    end)

    -- The remote deletion is gated on this failing, so if git ever stopped
    -- refusing here the gate would silently open.
    it('refuses to delete an unmerged branch without force', function()
      in_repository(function()
        git({ 'checkout', '-b', 'unmerged' })
        vim.fn.writefile({ 'work' }, 'work.txt')
        git({ 'add', 'work.txt' })
        git({
          '-c',
          'user.name=agitate tests',
          '-c',
          'user.email=tests@agitate.invalid',
          'commit',
          '-m',
          'work',
          '--no-gpg-sign',
        })
        git({ 'checkout', 'main' })

        local _, safe = git({ 'branch', '-d', 'unmerged' })
        assert.is_false(safe)

        local _, forced = git({ 'branch', '-D', 'unmerged' })
        assert.is_true(forced)
      end)
    end)
  end)
  describe('repository resolution', function()
    ---Builds a repository on `branch_name` containing one committed file.
    local function repository(branch_name)
      local directory = vim.fn.tempname()

      vim.fn.mkdir(directory, 'p')
      vim.fn.system({ 'git', '-C', directory, 'init', '-b', branch_name })
      vim.fn.writefile({ 'x' }, directory .. '/file.txt')
      vim.fn.system({ 'git', '-C', directory, 'add', 'file.txt' })
      vim.fn.system({
        'git',
        '-C',
        directory,
        '-c',
        'user.name=agitate tests',
        '-c',
        'user.email=tests@agitate.invalid',
        'commit',
        '-m',
        'init',
        '--no-gpg-sign',
      })

      return directory
    end

    -- Fugitive resolved the repository from the buffer. Running git directly
    -- resolved it from the working directory instead, so with `:cd` pointing
    -- somewhere else these commands acted on the wrong repository entirely.
    it("uses the current buffer's repository, not the working directory", function()
      local elsewhere = repository('cwd-repo')
      local buffer_repo = repository('buffer-repo')

      local previous_cwd = vim.fn.getcwd()
      local previous_buffer = vim.api.nvim_get_current_buf()

      vim.fn.chdir(elsewhere)
      -- A buffer of its own. `:edit` takes over an empty current one, which then stays
      -- behind and decides the repository for every spec after this.
      vim.api.nvim_set_current_buf(vim.fn.bufadd(buffer_repo .. '/file.txt'))

      local resolved = settled(require('agitate.util').current_branch)

      vim.api.nvim_set_current_buf(previous_buffer)
      vim.fn.chdir(previous_cwd)

      assert.are.equal('buffer-repo', resolved)
    end)

    it('falls back to the working directory for a buffer with no file', function()
      local directory = repository('scratch-cwd')

      local previous_cwd = vim.fn.getcwd()
      local previous_buffer = vim.api.nvim_get_current_buf()

      vim.fn.chdir(directory)
      vim.api.nvim_set_current_buf(vim.api.nvim_create_buf(false, true))

      local resolved = settled(require('agitate.util').current_branch)

      vim.api.nvim_set_current_buf(previous_buffer)
      vim.fn.chdir(previous_cwd)

      assert.are.equal('scratch-cwd', resolved)
    end)
  end)
end)

describe('core.branch directory', function()
  local branch = require('agitate.core.branch')
  local util = require('agitate.util')
  local original_async, original_directory, original_notify
  local directories, answers

  before_each(function()
    original_async, original_directory, original_notify = util.git_async, util.buffer_directory, vim.notify
    directories, answers = {}, 0

    -- A different answer each time it is asked, which is what happens when the
    -- user moves to a buffer in another repository while a step is running.
    util.buffer_directory = function()
      answers = answers + 1

      return '/tmp/repo-' .. answers
    end

    util.git_async = function(_, opts, callback)
      directories[#directories + 1] = (opts or {}).directory

      callback({}, true, false)

      return 1
    end

    vim.notify = function() end
  end)

  after_each(function()
    util.git_async, util.buffer_directory, vim.notify = original_async, original_directory, original_notify
  end)

  -- The checkout can run for seconds. Re-reading the directory for the push
  -- would push from whichever repository the user happened to be looking at
  -- when the checkout finished.
  it('pushes from the repository the checkout ran in', function()
    branch.CreateCheckoutAndPush('feature')

    assert.are.equal(2, #directories)
    assert.are.equal(directories[1], directories[2])
  end)
end)
