-- The inbox and outbox as a markdown buffer: laid out from a queue cache entry,
-- its keys handing the PR under the cursor to setup's hooks and the queue's marks.

local assert = require("luassert")
local queue = require("nitpick.queue")
local queue_buffer = require("nitpick.queue_buffer")

--- A queue item: PR `number` by `author`, in `tier`.
local function item(number, tier, author)
  return {
    pr = { number = number, title = "PR " .. number, author = author or "pat", url = "https://pr/" .. number },
    verdict = { tier = tier, reason = "r" .. number },
  }
end

local ENTRY = {
  at = 0,
  repo = { owner = "o", name = "r" },
  inbox = { item(8505, 1), item(42, 1), item(9371, 2), item(77, 3) },
  outbox = { item(12, 5, "me") },
}

local function size(pr)
  return { { { "+" .. pr.number, "Added" } } }
end

describe("queue_buffer.layout", function()
  it("heads each list with its counts, each tier, then each PR laid out the same way", function()
    local layout = queue_buffer.layout(ENTRY, 3 * 60000, size)
    assert.same({
      "# Inbox \u{b7} 2 back to you \u{b7} 1 needs you \u{b7} 1 your team",
      "o/r \u{b7} fetched 3m ago",
      "",
      "## back to you",
      "",
      "### #8505 PR 8505",
      "@pat \u{b7} r8505",
      "+8505",
      "",
      "### #42 PR 42",
      "@pat \u{b7} r42",
      "+42",
      "",
      "## needs you",
      "",
      "### #9371 PR 9371",
      "@pat \u{b7} r9371",
      "+9371",
      "",
      "# Outbox \u{b7} 1 waiting",
      "",
      "## waiting",
      "",
      "### #12 PR 12",
      "r12",
      "+12",
    }, layout.lines)
  end)

  it("maps every line of a PR to it, and no other line", function()
    local layout = queue_buffer.layout(ENTRY, 0, size)
    local drawn = {}
    for r, row in pairs(layout.rows) do
      drawn[#drawn + 1] = { r, row.pr.number, row.list }
    end
    table.sort(drawn, function(a, b)
      return a[1] < b[1]
    end)
    assert.same({
      { 6, 8505, "inbox" },
      { 7, 8505, "inbox" },
      { 8, 8505, "inbox" },
      { 10, 42, "inbox" },
      { 11, 42, "inbox" },
      { 12, 42, "inbox" },
      { 16, 9371, "inbox" },
      { 17, 9371, "inbox" },
      { 18, 9371, "inbox" },
      { 24, 12, "outbox" },
      { 25, 12, "outbox" },
      { 26, 12, "outbox" },
    }, drawn)
  end)

  it("says a list with only your team's PRs, or none, has nothing for you", function()
    local layout = queue_buffer.layout({ at = 0, inbox = { item(77, 3) }, outbox = {} }, 0, size)
    assert.same({
      "# Inbox \u{b7} 1 your team",
      "",
      "nothing needs your review",
      "",
      "# Outbox",
      "",
      "you have no open PRs here",
    }, layout.lines)
  end)

  it("says when the fetch failed, or nothing has been fetched yet", function()
    local layout = queue_buffer.layout({ at = 0, err = "gh logged out", inbox = {}, outbox = {} }, 0, size)
    assert.equals("Couldn't fetch the inbox and outbox: gh logged out", layout.lines[1])
    assert.same({ "Fetching the inbox and outbox\u{2026}" }, queue_buffer.layout(nil, 0, size).lines)
  end)
end)

describe("queue_buffer's PR banners", function()
  it("draws each PR's number in its heading in its colour, the title left to the heading's colour", function()
    local layout = queue_buffer.layout(ENTRY, 0, size)
    local row = 6 -- "### #8505 PR 8505"
    assert.is_true(vim.tbl_contains(layout.highlights, function(h)
      return vim.deep_equal(h, { row, 4, 9, require("nitpick.pr_colour").hl(8505) })
    end, { predicate = true }))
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
      details = size,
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

  it("is one read-only markdown buffer per repo, never wrapped", function()
    local buf = queue_buffer.buffer("/repo/wt")
    assert.equals(buf, queue_buffer.buffer("/repo/other"))
    assert.equals("nitpick://queue/repo", vim.api.nvim_buf_get_name(buf))
    assert.equals("markdown", vim.bo[buf].filetype)
    assert.is_false(vim.bo[buf].modifiable)
    vim.wo.wrap = true
    vim.api.nvim_win_set_buf(0, buf)
    assert.is_false(vim.wo.wrap)
  end)

  it("hands the PR under the cursor, on any of its lines, to setup's open, and nothing off a PR", function()
    local buf = queue_buffer.buffer("/repo/wt")
    press(buf, 1, "<CR>")
    assert.is_nil(opened)
    press(buf, 17, "<CR>")
    assert.same({ 9371, "/repo/wt", "inbox", "r9371" }, opened)
  end)

  it("marks and mutes the inbox's PRs, never the outbox's", function()
    local buf = queue_buffer.buffer("/repo/wt")
    press(buf, 6, "<M-c>")
    press(buf, 12, "<M-x>")
    press(buf, 24, "<M-c>")
    assert.same({ { "replied", "/repo/wt", 8505 }, { "muted", "/repo/wt", 42 } }, marked)
  end)

  it("redraws when the queue changes", function()
    local buf = queue_buffer.buffer("/repo/wt")
    queue.cache["/repo"] = vim.tbl_extend("force", ENTRY, { inbox = { item(1, 2) } })
    vim.api.nvim_exec_autocmds("User", { pattern = "NitpickQueueChanged" })
    assert.equals("### #1 PR 1", vim.api.nvim_buf_get_lines(buf, 5, 6, false)[1])
  end)

  it("turns another buffer into the queue and back, its filetype its own", function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = "host"
    queue_buffer.attach(buf, "/repo/wt")
    assert.is_true(queue_buffer.attached(buf))
    assert.equals("host", vim.bo[buf].filetype)
    press(buf, 17, "<CR>")
    assert.equals(9371, opened[1])
    queue_buffer.detach(buf)
    assert.is_false(queue_buffer.attached(buf))
    assert.equals("", vim.fn.maparg("<CR>", "n"))
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "mine now" })
    vim.api.nvim_exec_autocmds("User", { pattern = "NitpickQueueChanged" })
    assert.same({ "mine now" }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)
