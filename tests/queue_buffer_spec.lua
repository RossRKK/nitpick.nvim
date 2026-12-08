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

describe("queue_buffer's push and watch", function()
  local target = { owner = "o", repo = "r", number = 12, head_oid = "H", base_ref = "feat-1", dir = "/repo" }
  local function watch_mark(id, status, issue)
    return { id = id, status = status, issue = issue }
  end
  local lint = { kind = "check", pr = target, id = "check:lint", name = "lint" }
  local bot = { kind = "check", pr = target, id = "check:bot", name = "bot" }
  local thread_issue = { kind = "thread", pr = target, id = "thread:T", path = "a.lua", line = 3, comments = {} }
  local restack = { kind = "restack", pr = target, id = "restack", base_oid = "B" }
  local WATCHED = {
    target = target,
    marks = {
      watch_mark("restack", { state = "resolving", head_oid = "H" }, restack),
      watch_mark("check:lint", { state = "reported", head_oid = "H", report = "Not a lint fix:\nit changes behaviour." }, lint),
      watch_mark("thread:T", { state = "failed", head_oid = "H", error = "agent crashed" }, thread_issue),
      watch_mark("conflict", { state = "detected", head_oid = "H" }, { kind = "conflict", pr = target, id = "conflict" }),
      watch_mark("check:old", { state = "fixed", head_oid = "G", sha = "F" }),
      watch_mark("check:bot", { state = "no_action", head_oid = "H", reason = "The review bot is down." }, bot),
    },
  }
  local entry = vim.tbl_extend("force", ENTRY, {
    outbox = { vim.tbl_extend("force", item(12, 1, "me"), { watched = WATCHED }) },
  })

  it("counts what became of a PR's issues on a row under its reason", function()
    local layout = queue_buffer.layout(entry, 0, size)
    local at = vim.fn.index(layout.lines, "### #12 PR 12") + 1
    assert.same({ "r12", "1 queued \u{b7} 1 resolving \u{b7} 1 auto-fixed \u{b7} 1 no action \u{b7} 1 reported \u{b7} 1 resolver failed", "+12" }, {
      layout.lines[at + 1],
      layout.lines[at + 2],
      layout.lines[at + 3],
    })
    assert.equals(12, layout.rows[at + 2].pr.number)
    local hls = vim.tbl_map(function(h)
      return h[4]
    end, vim.tbl_filter(function(h)
      return h[1] == at + 2
    end, layout.highlights))
    assert.same({ "Special", "Comment", "Special", "Comment", "Added", "Comment", "Comment", "Comment", "DiagnosticError", "Comment", "DiagnosticWarn" }, hls)
  end)

  it("counts a held PR's waiting issues as held, not queued", function()
    local held = vim.tbl_extend("force", WATCHED, { held = true })
    local chunks = queue_buffer.issue_counts(held)
    assert.same({ "1 held", "Comment" }, chunks[1])
    assert.same({ "1 resolving", "Special" }, chunks[3])
  end)

  it("adds no row for a PR nothing was found on", function()
    assert.same({}, queue_buffer.issue_counts(nil))
    assert.same({}, queue_buffer.issue_counts({ target = target, marks = {} }))
  end)

  it("lays out a PR's reports and the resolver's errors, each under what it was about", function()
    assert.same({
      "## check lint \u{b7} reported",
      "",
      "Not a lint fix:",
      "it changes behaviour.",
      "",
      "## thread on a.lua:3 \u{b7} resolver failed",
      "",
      "agent crashed",
      "",
      "## check bot \u{b7} no action",
      "",
      "The review bot is down.",
    }, queue_buffer.report_lines(WATCHED))
  end)

  describe("keys", function()
    local saved_key, saved_size, handed

    before_each(function()
      saved_size = { vim.o.columns, vim.o.lines }
      saved_key = queue.key
      queue.key = function(_)
        return "/repo"
      end
      queue.cache["/repo"] = entry
      handed = {}
      queue_buffer.setup({
        details = size,
        hand_off = function(pr, reports)
          handed[#handed + 1] = { pr = pr, reports = reports }
        end,
      })
    end)

    after_each(function()
      vim.o.columns, vim.o.lines = saved_size[1], saved_size[2]
      queue.key = saved_key
      queue.cache["/repo"] = nil
      -- Floats first: with one current, deleting the buffer under it silently does nothing.
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(win).relative ~= "" then
          vim.api.nvim_win_close(win, true)
        end
      end
      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.startswith(vim.api.nvim_buf_get_name(buf), "nitpick://queue") then
          vim.api.nvim_buf_delete(buf, { force = true })
        end
      end
      vim.cmd("only")
    end)

    local function press_on_pr(keys)
      local buf = queue_buffer.buffer("/repo/wt")
      vim.api.nvim_win_set_buf(0, buf)
      local row = vim.fn.index(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "### #12 PR 12") + 1
      vim.api.nvim_win_set_cursor(0, { row, 0 })
      vim.cmd("normal " .. vim.api.nvim_replace_termcodes(keys, true, false, true))
    end

    local function press(keys)
      vim.cmd("normal " .. vim.api.nvim_replace_termcodes(keys, true, false, true))
    end

    it("reads a PR's reports in a float over the queue, titled with the PR", function()
      local queue_win = vim.api.nvim_get_current_win()
      press_on_pr("<M-r>")
      local float = vim.api.nvim_get_current_win()
      assert.are_not.equal(queue_win, float)
      local config = vim.api.nvim_win_get_config(float)
      assert.equals("editor", config.relative)
      assert.equals(" #12 PR 12 ", config.title[1][1])
      assert.is_true(vim.wo[float].wrap)
      assert.same(queue_buffer.report_lines(WATCHED), vim.api.nvim_buf_get_lines(0, 0, -1, false))
      assert.equals("markdown", vim.bo.filetype)
    end)

    --- The float `<M-r>` opens on PR 12 with one report of `report`, in a 100x40 editor.
    local function float_with(report)
      vim.o.columns, vim.o.lines = 100, 40
      queue.cache["/repo"] = vim.tbl_extend("force", ENTRY, {
        outbox = {
          vim.tbl_extend("force", item(12, 1, "me"), {
            watched = {
              target = target,
              marks = { watch_mark("check:lint", { state = "reported", head_oid = "H", report = report }, lint) },
            },
          }),
        },
      })
      press_on_pr("<M-r>")
      return vim.api.nvim_get_current_win()
    end

    it("sizes the float to show every row of wrapped reports", function()
      local float = float_with(("word "):rep(60) .. "\n" .. ("more "):rep(60))
      assert.equals(80, vim.api.nvim_win_get_width(float), "80% of the editor's columns")
      local rows = vim.api.nvim_win_text_height(float, {}).all
      assert.is_true(rows > #vim.api.nvim_buf_get_lines(0, 0, -1, false), "the report wraps")
      assert.equals(rows, vim.api.nvim_win_get_height(float))
    end)

    it("caps the float at 80% of the editor's lines, the rest scrolled to", function()
      local float = float_with(("line\n"):rep(100))
      assert.equals(32, vim.api.nvim_win_get_height(float))
    end)

    it("closes the float on q", function()
      press_on_pr("<M-r>")
      local float = vim.api.nvim_get_current_win()
      press("q")
      assert.is_false(vim.api.nvim_win_is_valid(float))
    end)

    it("hands the float's PR's reports off from it, closing it", function()
      press_on_pr("<M-r>")
      local float = vim.api.nvim_get_current_win()
      press("<M-a>")
      assert.is_false(vim.api.nvim_win_is_valid(float))
      assert.same({ { pr = target, reports = { { issue = lint, report = "Not a lint fix:\nit changes behaviour." } } } }, handed)
    end)

    it("hands a PR's reports, and only those, to setup's hand_off", function()
      press_on_pr("<M-a>")
      assert.same({ { pr = target, reports = { { issue = lint, report = "Not a lint fix:\nit changes behaviour." } } } }, handed)
    end)

    it("says an inbox PR has no reports to hand off, whatever setup has", function()
      queue_buffer.setup({ details = size })
      local said
      local notify = vim.notify
      vim.notify = function(msg)
        said = msg
      end
      local buf = queue_buffer.buffer("/repo/wt")
      vim.api.nvim_win_set_buf(0, buf)
      vim.api.nvim_win_set_cursor(0, { vim.fn.index(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "### #8505 PR 8505") + 1, 0 })
      vim.cmd("normal " .. vim.api.nvim_replace_termcodes("<M-a>", true, false, true))
      vim.notify = notify
      assert.equals("nitpick: no reports on #8505 to hand off", said)
    end)

    it("hands nothing off for a PR with no reports", function()
      queue.cache["/repo"] = vim.tbl_extend("force", ENTRY, {
        outbox = { vim.tbl_extend("force", item(12, 1, "me"), { watched = { target = target, marks = {} } }) },
      })
      press_on_pr("<M-a>")
      assert.same({}, handed)
    end)
  end)
end)
