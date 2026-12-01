-- The review queue's per-PR marks on this machine, kept in a JSON file.

local assert = require("luassert")
local queue_marks = require("nitpick.queue_marks")

describe("queue_marks", function()
  local path

  before_each(function()
    path = vim.fn.tempname() .. "/marks.json"
  end)

  after_each(function()
    vim.fn.delete(vim.fs.dirname(path), "rf")
  end)

  it("has no mark for a PR nobody marked, with no file yet", function()
    assert.same({}, queue_marks.new(path).get("o/r#1"))
  end)

  it("keeps a replied mark and a mute per PR, across stores on the same file", function()
    local marks = queue_marks.new(path)
    marks.set_replied("o/r#1", "HEAD2", 10)
    marks.set_muted("o/r#1", 20)
    marks.set_muted("o/r#2", 30)
    local again = queue_marks.new(path)
    assert.same({ replied = { at = 10, commit = "HEAD2" }, muted = 20 }, again.get("o/r#1"))
    assert.same({ muted = 30 }, again.get("o/r#2"))
  end)

  it("reads an unreadable file as no marks rather than failing the queue", function()
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    vim.fn.writefile({ "{ not json" }, path)
    assert.same({}, queue_marks.new(path).get("o/r#1"))
  end)
end)
