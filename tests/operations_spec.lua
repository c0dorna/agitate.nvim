describe('operations', function()
  local operations = require('agitate.operations')
  local original_now

  ---Counts only the records this test started, so the assertions do not depend
  ---on an empty store. Every spec in the suite shares one Neovim, and anything
  ---that performs a request registers here.
  ---@param records table[]
  ---@param ids table<number, boolean>
  ---@return number
  local function mine(records, ids)
    local count = 0

    for _, record in ipairs(records) do
      if ids[record.id] then
        count = count + 1
      end
    end

    return count
  end

  before_each(function()
    original_now = operations._now
  end)

  after_each(function()
    operations._now = original_now
  end)

  it('lists a started operation as running', function()
    local id = operations.start({ kind = 'http', label = 'GET repos/acme/agitate' })

    assert.are.equal('running', operations.get(id).state)
    assert.are.equal(1, mine(operations.list(0), { [id] = true }))
  end)

  it('records when an operation finished', function()
    operations._now = function()
      return 5000
    end

    local id = operations.start({ kind = 'http', label = 'GET' })

    operations._now = function()
      return 9000
    end

    operations.finish(id, 'done')

    assert.are.equal('done', operations.get(id).state)
    assert.are.equal(9000, operations.get(id).finished_at)
  end)

  it('keeps a cancelled operation cancelled when its callback arrives late', function()
    local id = operations.start({ kind = 'http', label = 'GET' })

    operations.finish(id, 'cancelled')
    operations.finish(id, 'failed')

    assert.are.equal('cancelled', operations.get(id).state)
  end)

  it('stops listing an operation five minutes after it finished', function()
    operations._now = function()
      return 0
    end

    local id = operations.start({ kind = 'http', label = 'GET' })
    operations.finish(id, 'done')

    assert.are.equal(1, mine(operations.list(operations.RETENTION - 1), { [id] = true }))
    assert.are.equal(0, mine(operations.list(operations.RETENTION + 1), { [id] = true }))
  end)

  it('keeps only the last 200 lines of output', function()
    local id = operations.start({ kind = 'git', label = 'clone' })

    for index = 1, 250 do
      operations.append_output(id, 'line ' .. index .. '\n')
    end

    local output = operations.get(id).output

    assert.are.equal(200, #output)
    assert.are.equal('line 250', output[200])
  end)

  it('lists running work before finished work, oldest first within each', function()
    local first = operations.start({ kind = 'http', label = 'GET one' })
    local second = operations.start({ kind = 'http', label = 'GET two' })
    local third = operations.start({ kind = 'http', label = 'GET three' })

    operations.finish(second, 'done')

    local order = {}

    for _, record in ipairs(operations.list(0)) do
      if record.id == first or record.id == second or record.id == third then
        order[#order + 1] = record.id
      end
    end

    assert.are.same({ first, third, second }, order)
  end)

  it('forgets an expired record when something new registers', function()
    operations._now = function()
      return 0
    end

    local expired = operations.start({ kind = 'http', label = 'GET' })
    operations.finish(expired, 'done')

    operations._now = function()
      return operations.RETENTION + 1
    end

    operations.start({ kind = 'http', label = 'GET later' })

    assert.is_nil(operations.get(expired))
  end)

  it('lets a success stand when it arrives during a cancel', function()
    local id = operations.start({ kind = 'http', label = 'GET' })

    operations.finish(id, 'cancelling')
    operations.finish(id, 'done')

    assert.are.equal('done', operations.get(id).state)
  end)

  it('clears finished operations and keeps running ones', function()
    local running = operations.start({ kind = 'http', label = 'GET' })
    local finished = operations.start({ kind = 'http', label = 'GET' })

    operations.finish(finished, 'done')
    operations.clear_done()

    assert.is_nil(operations.get(finished))
    assert.are.equal('running', operations.get(running).state)
  end)
end)
