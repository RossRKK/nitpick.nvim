-- The review queue as a buffer: laid out from a queue cache entry, its keys
-- handing the PR under the cursor to setup's hooks and the queue's marks.

local assert = require("luassert")
local queue = require("nitpick.queue")
local queue_buffer = require("nitpick.queue_buffer")

--- A queue item: PR `number` by `author`, in `tier`.
local function item(number, tier, author, reason)
  return {
    pr = { number = number, title = "PR " .. number, author = author or "pat", url = "https://pr/" .. number },
    verdict = { tier = tier, reason = reason or "r" .. number },
  }
end

local ENTRY = {
  at = 0,
  repo = { owner = "o", name = "r" },
  items = { item(8505, 1), item(42, 1), item(9371, 2) },
  mine = { item(12, 5, "me") },
}

describe("queue_buffer.layout", function()
  local function size(pr)
    return { { pr.number == 42 and "+1 -1" or "+120 -30", "Added" } }
  end

  it("lists each queue by tier, numbers and columns lined up, the author only on others' PRs", function()
    local layout = queue_buffer.layout(ENTRY, 3 * 60000, size)
    assert.same({
      "Review queue  o/r \u{b7} 3m ago",
      "back to you",
      "  #8505  +120 -30  PR 8505  @pat  r8505",
      "  #42    +1 -1     PR 42  @pat  r42",
      "needs you",
      "  #9371  +120 -30  PR 9371  @pat  r9371",
      "",
      "My PRs",
      "waiting",
      "  #12  +120 -30  PR 12  r12",
    }, layout.lines)
    local drawn = vim.tbl_keys(layout.rows)
    table.sort(drawn)
    assert.same({ 3, 4, 6, 10 }, drawn)
    assert.same({ 9371, "items" }, { layout.rows[6].pr.number, layout.rows[6].list })
    assert.same({ 12, "mine" }, { layout.rows[10].pr.number, layout.rows[10].list })
  end)

  it("says when a list is empty, the fetch failed, or nothing has been fetched yet", function()
    local layout = queue_buffer.layout({ at = 0, err = "gh logged out", items = {}, mine = {} }, 0, function()
      return {}
    end)
    assert.same({
      "Couldn't fetch the review queue: gh logged out",
      "",
      "Review queue",
      "  nothing needs your review",
      "",
      "My PRs",
      "  you have no open PRs here",
    }, layout.lines)
    assert.same({ "Fetching the review queue\u{2026}" }, queue_buffer.layout(nil, 0, size).lines)
  end)
end)

describe("queue_buffer.buffer", function()
  local saved, opened, marked

  before_each(function()
    saved = { key = queue.key, mark_replied = queue.mark_replied, mute = queue.mute }
    queue.key = function(_)
      return "/repo"
    end
    queue.cache["/repo"] = ENTRY
    opened, marked = nil, {}
    queue.mark_replied = function(dir, pr)
      marked[#marked + 1] = { "replied", dir, pr.number }
    end
    queue.mute = function(dir, pr)
      marked[#marked + 1] = { "muted", dir, pr.number }
    end
    queue_buffer.setup({
      open = function(pr, dir, list, verdict)
        opened = { pr.number, dir, list, verdict.reason }
      end,
    })
  end)

  after_each(function()
    queue.key, queue.mark_replied, queue.mute = saved.key, saved.mark_replied, saved.mute
    queue.cache["/repo"] = nil
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
      if vim.startswith(vim.api.nvim_buf_get_name(buf), "nitpick://queue") then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
    end
  end)

  local function press(buf, row, keys)
    vim.api.nvim_win_set_buf(0, buf)
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    vim.cmd("normal " .. vim.api.nvim_replace_termcodes(keys, true, false, true))
  end

  it("is one read-only buffer per repo", function()
    local buf = queue_buffer.buffer("/repo/wt")
    assert.equals(buf, queue_buffer.buffer("/repo/other"))
    assert.equals("nitpick://queue/repo", vim.api.nvim_buf_get_name(buf))
    assert.is_false(vim.bo[buf].modifiable)
  end)

  it("hands the PR under the cursor to setup's open, and nothing off a PR's row", function()
    local buf = queue_buffer.buffer("/repo/wt")
    press(buf, 1, "<CR>")
    assert.is_nil(opened)
    press(buf, 6, "<CR>")
    assert.same({ 9371, "/repo/wt", "items", "r9371" }, opened)
  end)

  it("marks and mutes the review queue's PRs, never my own", function()
    local buf = queue_buffer.buffer("/repo/wt")
    press(buf, 3, "<M-c>")
    press(buf, 4, "<M-x>")
    press(buf, 10, "<M-c>")
    assert.same({ { "replied", "/repo/wt", 8505 }, { "muted", "/repo/wt", 42 } }, marked)
  end)

  it("redraws when the queue changes", function()
    local buf = queue_buffer.buffer("/repo/wt")
    queue.cache["/repo"] = vim.tbl_extend("force", ENTRY, { items = { item(1, 2) } })
    vim.api.nvim_exec_autocmds("User", { pattern = "NitpickQueueChanged" })
    assert.equals("  #1  PR 1  @pat  r1", vim.api.nvim_buf_get_lines(buf, 2, 3, false)[1])
  end)
end)
