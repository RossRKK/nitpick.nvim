-- nitpick/async.lua's coroutine helpers.

local assert = require("luassert")
local async = require("nitpick.async")

describe("async.sh", function()
  local saved

  before_each(function()
    saved = { system = vim.system, schedule = vim.schedule, notify = vim.notify }
  end)

  after_each(function()
    vim.system, vim.schedule, vim.notify = saved.system, saved.schedule, saved.notify
  end)

  it("reports an error the coroutine raises once the command is done", function()
    local exited, notified
    vim.system = function(_, _, on_exit)
      exited = on_exit
    end
    vim.schedule = function(fn)
      fn()
    end
    vim.notify = function(msg)
      notified = msg
    end
    coroutine.wrap(function()
      async.sh({ "true" })
      error("after the command", 0)
    end)()
    exited({ code = 0, stdout = "", stderr = "" })
    assert.equals("nitpick: after the command", notified)
  end)
end)
