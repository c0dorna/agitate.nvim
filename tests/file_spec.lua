describe('core.file', function()
  local file = require('agitate.core.file')

  describe('apply_license_placeholders', function()
    -- GitHub returns the template verbatim. Writing it out unchanged produces
    -- a LICENSE that names nobody while looking finished.
    it('fills the bracket style placeholders', function()
      local body = file.apply_license_placeholders('Copyright (c) [year] [fullname]', 2026, 'Paulo Granthon')

      assert.are.equal('Copyright (c) 2026 Paulo Granthon', body)
    end)

    it('fills the angle style placeholders', function()
      local body = file.apply_license_placeholders('Copyright (C) <year> <name of author>', 2026, 'Paulo Granthon')

      assert.are.equal('Copyright (C) 2026 Paulo Granthon', body)
    end)

    it('replaces every occurrence', function()
      local body = file.apply_license_placeholders('[year] and [year]', 2026, 'anyone')

      assert.are.equal('2026 and 2026', body)
    end)

    it('accepts a year given as a string', function()
      assert.are.equal('2026', file.apply_license_placeholders('[year]', '2026', 'anyone'))
    end)

    -- Substituting the author first meant the later `<year>` pass ran over the
    -- name that had just been inserted.
    it('does not rewrite a placeholder that came from the author name', function()
      local body = file.apply_license_placeholders('[fullname] in [year]', 2026, 'Team <year>')

      assert.are.equal('Team <year> in 2026', body)
    end)

    it('leaves a body with no placeholders untouched', function()
      assert.are.equal('All rights reserved.', file.apply_license_placeholders('All rights reserved.', 2026, 'anyone'))
    end)

    -- An author containing `%` would otherwise be read as a gsub capture
    -- reference and corrupt the output.
    it('does not treat the author as a replacement pattern', function()
      assert.are.equal('100% Free', file.apply_license_placeholders('[fullname] Free', 2026, '100%'))
    end)
  end)

  describe('is_valid_username', function()
    it('accepts ordinary account names', function()
      for _, name in ipairs({ 'octocat', 'paulo-granthon', 'a', 'a1-b2' }) do
        assert.is_true(file.is_valid_username(name), name)
      end
    end)

    -- The name is written into a YAML flow sequence, so these would produce a
    -- FUNDING.yml that looks written but does not parse.
    it('rejects anything that would break the YAML', function()
      -- Underscore is included deliberately: Lua's `%w` does not match it, so
      -- this pins the behaviour the docstring describes.
      for _, name in ipairs({ 'oct]cat', 'oct,cat', 'oct cat', 'oct"cat', 'octo_cat', '' }) do
        assert.is_false(file.is_valid_username(name), name)
      end
    end)

    it('rejects names GitHub itself would not issue', function()
      for _, name in ipairs({ '-leading', 'trailing-', 'double--hyphen', string.rep('a', 40) }) do
        assert.is_false(file.is_valid_username(name), name)
      end
    end)
  end)

  describe('funding_content', function()
    it('lists the username under the github platform', function()
      local lines = file.funding_content('octocat')

      assert.are.equal('github: [octocat]', lines[#lines])
    end)

    it('returns a list of lines rather than one blob', function()
      assert.is_true(#file.funding_content('octocat') > 1)
    end)
  end)
end)

describe('core.file funding', function()
  local file = require('agitate.core.file')
  local token = require('agitate.service.token')
  local original = {}
  local written, notified, cwd, login

  before_each(function()
    original = {
      username = token.username,
      notify = vim.notify,
      writefile = vim.fn.writefile,
      getcwd = vim.fn.getcwd,
      filereadable = vim.fn.filereadable,
      mkdir = vim.fn.mkdir,
      options = require('agitate.config').options,
    }

    require('agitate').setup({})

    written, notified, cwd, login = {}, '', '/tmp/first', nil

    vim.notify = function(message)
      notified = notified .. tostring(message)
    end

    vim.fn.getcwd = function()
      return cwd
    end

    vim.fn.filereadable = function()
      return 0
    end

    vim.fn.mkdir = function()
      return 1
    end

    vim.fn.writefile = function(lines, path)
      written[#written + 1] = { lines = lines, path = path }

      return 0
    end

    token.username = function(callback)
      login = callback
    end
  end)

  after_each(function()
    token.username, vim.notify = original.username, original.notify
    vim.fn.writefile, vim.fn.getcwd = original.writefile, original.getcwd
    vim.fn.filereadable, vim.fn.mkdir = original.filereadable, original.mkdir
    require('agitate.config').options = original.options
  end)

  -- The login is a network call, and the user is free to move while it runs.
  -- The funding file belongs to the repository they were in when they asked.
  it('writes the funding file where the command was given, not where it ends', function()
    file.Funding({})

    assert.are.equal(0, #written)

    cwd = '/tmp/second'
    login('octocat', 'gh')

    assert.are.equal('/tmp/first/.github/FUNDING.yml', written[1].path)
    assert.is_truthy(table.concat(written[1].lines, '\n'):find('octocat', 1, true))
  end)
end)
