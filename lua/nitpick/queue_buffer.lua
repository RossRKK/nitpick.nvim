-- The inbox and outbox as a read-only markdown buffer.

local pr_colour = require("nitpick.pr_colour")
local queue = require("nitpick.queue")

local M = {}

local URI_PREFIX = "nitpick://queue"

---@alias nitpick.queue.List "inbox"|"outbox"
---@alias nitpick.Chunk { [1]: string, [2]: string? } text and its highlight group

---@class nitpick.QueueRow a row the layout drew part of a PR on
---@field pr nitpick.queue.PR
---@field verdict nitpick.queue.Verdict
---@field list nitpick.queue.List
---@field watched nitpick.queue.Watched? the outbox, with a resolver

---@class nitpick.QueueLayout
---@field lines string[]
---@field highlights { [1]: integer, [2]: integer, [3]: integer, [4]: string }[] row (1-based), start and end byte, group
---@field rows table<integer, nitpick.QueueRow> row (1-based) -> the PR drawn there

local LISTS = {
  -- Your team's PRs only counted in the title: listed, they push what is on you down out of sight.
  {
    list = "inbox",
    title = "Inbox",
    empty = "nothing needs your review",
    tiers = queue.INBOX_TIERS,
    by_author = true,
    hidden = { [queue.INBOX_TIER.YOUR_TEAM] = true },
  },
  { list = "outbox", title = "Outbox", empty = "you have no open PRs here", tiers = queue.OUTBOX_TIERS, by_author = false, hidden = {} },
}


-- Each state in the colour of the outbox tier it puts the PR in.
local TIER = queue.OUTBOX_TIER
local ISSUE_COUNTS = {
  {
    label = "queued",
    hl = queue.OUTBOX_TIERS[TIER.QUEUED].hl,
    state = "detected",
    when = function(watched)
      return not watched.held
    end,
  },
  {
    label = "held",
    hl = queue.OUTBOX_TIERS[TIER.WAITING].hl,
    state = "detected",
    when = function(watched)
      return watched.held
    end,
  },
  { label = "resolving", hl = queue.OUTBOX_TIERS[TIER.QUEUED].hl, state = "resolving" },
  { label = "auto-fixed", hl = queue.OUTBOX_TIERS[TIER.TO_MERGE].hl, state = "fixed" },
  { label = "no action", hl = queue.OUTBOX_TIERS[TIER.WAITING].hl, state = "no_action", text = "reason" },
  { label = "reported", hl = queue.OUTBOX_TIERS[TIER.TO_FIX].hl, state = "reported", text = "report" },
  { label = "resolver failed", hl = queue.OUTBOX_TIERS[TIER.TO_FINISH].hl, state = "failed", text = "error" },
}

---@type fun(pr: nitpick.queue.PR, dir: string, list: nitpick.queue.List, verdict: nitpick.queue.Verdict)
local function default_open(pr)
  vim.ui.open(pr.url)
end

---@type fun(pr: nitpick.queue.PR): nitpick.Chunk[][]
local function no_details()
  return {}
end

-- Setup's hooks (see M.setup).
local open, details = default_open, no_details
local hand_off ---@type fun(pr: nitpick.resolver.PR, reports: nitpick.resolver.Report[])?
local float_width -- defined below its caller

local states = {} ---@type table<integer, { dir: string, rows: table<integer, nitpick.QueueRow> }>

local ns = vim.api.nvim_create_namespace("nitpick_queue")
-- Over render-markdown's heading colour, which would draw over each PR's banner.
local TEXT_PRIORITY = 10000

local KEYS = { "<CR>", "gx", "<M-c>", "<M-x>", "<M-r>", "<M-a>" }

--- The buffer showing `dir`'s queue, made and drawn on first ask; nil outside a repo.
---@param dir string
---@return integer?
function M.buffer(dir)
  local key = queue.key(dir)
  if not key then
    return nil
  end
  local name = URI_PREFIX .. key
  for buf, _ in pairs(states) do
    if vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_name(buf) == name then
      return buf
    end
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, name)
  vim.bo[buf].filetype = "markdown"
  M.attach(buf, dir)
  return buf
end

--- Make `buf` show `dir`'s queue, kept drawn as the queue changes, until detach().
---@param buf integer
---@param dir string
function M.attach(buf, dir)
  if states[buf] then
    return
  end
  states[buf] = { dir = dir, rows = {} }
  local group = vim.api.nvim_create_augroup("nitpick_queue_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = buf,
    callback = function()
      states[buf] = nil
    end,
  })
  -- Each PR is laid out on its own lines: a wrapped one would break the layout.
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    buffer = buf,
    callback = function()
      vim.wo[0][0].wrap = false
    end,
  })
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    vim.wo[win][0].wrap = false
  end
  local function map(lhs, action, desc)
    vim.keymap.set("n", lhs, function()
      local row = states[buf].rows[vim.fn.line(".")]
      if row then
        action(row, states[buf].dir)
      end
    end, { buffer = buf, desc = desc })
  end
  map("<CR>", function(row, d)
    open(row.pr, d, row.list, row.verdict)
  end, "Open the PR under the cursor")
  map("gx", function(row)
    vim.ui.open(row.pr.url)
  end, "Open the PR under the cursor in the browser")
  map("<M-c>", function(row, d)
    if row.list == "inbox" then
      queue.mark_replied(d, row.pr)
    end
  end, "Mark the PR under the cursor as replied to (its author's turn)")
  map("<M-x>", function(row, d)
    if row.list == "inbox" then
      queue.mute(d, row.pr)
    end
  end, "Mute the PR under the cursor until requested by name again")
  map("<M-r>", function(row)
    M.read_reports(row)
  end, "Read the resolver's reports on the PR under the cursor")
  map("<M-a>", function(row)
    M.hand_off_row(row)
  end, "Hand the resolver's reports on the PR under the cursor to an agent")
  M.redraw(buf)
  if not queue.cache[queue.key(dir) or ""] then
    queue.refresh(dir)
  end
end

--- Stop `buf` showing the queue: its keys and redraws go, its text stays for the caller to replace.
---@param buf integer
function M.detach(buf)
  if not states[buf] then
    return
  end
  states[buf] = nil
  pcall(vim.api.nvim_del_augroup_by_name, "nitpick_queue_" .. buf)
  for _, lhs in ipairs(KEYS) do
    pcall(vim.keymap.del, "n", lhs, { buffer = buf })
  end
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
end

--- Whether `buf` shows a queue.
---@param buf integer
---@return boolean
function M.attached(buf)
  return states[buf] ~= nil
end

--- Draw `buf` from its repo's cached queue.
---@param buf integer
function M.redraw(buf)
  local state = states[buf]
  local layout = M.layout(queue.cache[queue.key(state.dir) or ""], vim.uv.now(), details)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, layout.lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(layout.highlights) do
    vim.api.nvim_buf_set_extmark(buf, ns, h[1] - 1, h[2], { end_col = h[3], hl_group = h[4], priority = TEXT_PRIORITY })
  end
  state.rows = layout.rows
end

--- `entry` (a queue cache entry, nil before the first fetch) laid out as the
--- buffer shows it, in markdown, as of `now` (vim.uv.now()): a `#` heading per
--- list, a `##` per tier, a `###` per PR (its number and title) with its author
--- and reason under it, then the lines `details_of` gives for it.
---@param entry nitpick.queue.Entry?
---@param now integer
---@param details_of fun(pr: nitpick.queue.PR): nitpick.Chunk[][]
---@return nitpick.QueueLayout
function M.layout(entry, now, details_of)
  local lines, highlights, rows = {}, {}, {}
  local function row(chunks)
    local text = ""
    for _, chunk in ipairs(chunks) do
      if chunk[2] then
        highlights[#highlights + 1] = { #lines + 1, #text, #text + #chunk[1], chunk[2] }
      end
      text = text .. chunk[1]
    end
    lines[#lines + 1] = text
  end

  if not entry then
    row({ { "Fetching the inbox and outbox\u{2026}", "Comment" } })
    return { lines = lines, highlights = highlights, rows = rows }
  end
  if entry.err then
    row({ { "Couldn't fetch the inbox and outbox: " .. entry.err, "DiagnosticError" } })
  end
  for _, spec in ipairs(LISTS) do
    if entry[spec.list] then
      local items = vim.tbl_filter(function(it)
        return not spec.hidden[it.verdict.tier]
      end, entry[spec.list])
      if #lines > 0 then
        row({})
      end
      row({ { "# " .. M.title(spec, entry) } })
      if spec.list == "inbox" and entry.repo then
        row({ { ("%s/%s \u{b7} fetched %s"):format(entry.repo.owner, entry.repo.name, M.ago(now - entry.at)), "Comment" } })
      end
      if #items == 0 then
        row({})
        row({ { spec.empty, "Comment" } })
      end
      local tier
      for _, it in ipairs(items) do
        if it.verdict.tier ~= tier then
          tier = it.verdict.tier
          row({})
          row({ { "## " .. spec.tiers[tier].label } })
        end
        row({})
        local first = #lines + 1
        row({ { "### " }, { "#" .. it.pr.number, pr_colour.hl(it.pr.number) }, { " " .. it.pr.title } })
        local about = {}
        if spec.by_author then
          about = { { "@" .. it.pr.author, "Identifier" }, { " \u{b7} ", "Comment" } }
        end
        about[#about + 1] = { it.verdict.reason, "Comment" }
        row(about)
        local marks = M.issue_counts(it.watched)
        if #marks > 0 then
          row(marks)
        end
        for _, detail in ipairs(details_of(it.pr)) do
          row(detail)
        end
        for r = first, #lines do
          rows[r] = { pr = it.pr, verdict = it.verdict, list = spec.list, watched = it.watched }
        end
      end
    end
  end
  return { lines = lines, highlights = highlights, rows = rows }
end

--- None for a PR nothing was found on.
---@param watched nitpick.queue.Watched?
---@return nitpick.Chunk[]
function M.issue_counts(watched)
  local chunks = {}
  for _, mark in ipairs(ISSUE_COUNTS) do
    local n = #vim.tbl_filter(function(m)
      return m.status.state == mark.state and (mark.when == nil or mark.when(watched))
    end, watched and watched.marks or {})
    if n > 0 then
      if #chunks > 0 then
        chunks[#chunks + 1] = { " \u{b7} ", "Comment" }
      end
      chunks[#chunks + 1] = { ("%d %s"):format(n, mark.label), mark.hl }
    end
  end
  return chunks
end

--- The resolver's reports on a PR, the issues they are about with them.
---@param watched nitpick.queue.Watched?
---@return nitpick.resolver.Report[]
function M.reports(watched)
  local out = {}
  for _, m in ipairs(watched and watched.marks or {}) do
    if m.status.state == "reported" and m.issue then
      out[#out + 1] = { issue = m.issue, report = m.status.report }
    end
  end
  return out
end

---@param mark nitpick.watch.Mark
---@return string
local function issue_label(mark)
  local issue = mark.issue
  if not issue then
    return mark.id
  elseif issue.kind == "check" then
    return "check " .. issue.name
  elseif issue.kind == "thread" then
    return issue.path and ("thread on %s%s"):format(issue.path, issue.line and (":" .. issue.line) or "") or "thread"
  elseif issue.kind == "comment" then
    return "comment by " .. issue.comments[1].author
  elseif issue.kind == "conflict" then
    return "merge conflicts"
  end
  return "restack onto " .. issue.pr.base_ref
end

--- A PR's reports and the resolver's errors as markdown: a `##` per issue.
---@param watched nitpick.queue.Watched?
---@return string[]
function M.report_lines(watched)
  local lines = {}
  for _, m in ipairs(watched and watched.marks or {}) do
    local count = vim.iter(ISSUE_COUNTS):find(function(c)
      return c.state == m.status.state
    end)
    if count.text then
      if #lines > 0 then
        lines[#lines + 1] = ""
      end
      vim.list_extend(lines, { ("## %s \u{b7} %s"):format(issue_label(m), count.label), "" })
      vim.list_extend(lines, vim.split(m.status[count.text], "\n", { plain = true }))
    end
  end
  return lines
end

--- Open the reports, resolver errors and no-action reasons on the PR on `row` in a float over the editor.
---@param row nitpick.QueueRow
function M.read_reports(row)
  local lines = M.report_lines(row.watched)
  if #lines == 0 then
    vim.notify(("nitpick: no reports on #%d"):format(row.pr.number))
    return
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  local width = float_width(lines)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = 1,
    row = 0,
    col = math.floor((vim.o.columns - width) / 2),
    border = "rounded",
    title = (" #%d %s "):format(row.pr.number, row.pr.title),
    title_pos = "center",
    footer = " q close \u{b7} <M-a> hand off to an agent ",
    footer_pos = "center",
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  -- Only the window knows how its wrapping and its markdown take the text; past 80% it scrolls.
  local height = math.max(1, math.min(vim.api.nvim_win_text_height(win, {}).all, math.floor(vim.o.lines * 0.8)))
  vim.api.nvim_win_set_config(win, {
    relative = "editor",
    height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
  })
  local function close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
  for _, lhs in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", lhs, close, { buffer = buf, desc = "Close the reports" })
  end
  vim.keymap.set("n", "<M-a>", function()
    close()
    M.hand_off_row(row)
  end, { buffer = buf, desc = "Hand these reports to an agent" })
end

--- The reports float's width: its widest line's, from 60 columns up to 80% of the editor.
---@param lines string[]
---@return integer
function float_width(lines)
  local widest = 0
  for _, line in ipairs(lines) do
    widest = math.max(widest, vim.fn.strdisplaywidth(line))
  end
  return math.min(math.max(60, widest), math.floor(vim.o.columns * 0.8))
end

---@param row nitpick.QueueRow
function M.hand_off_row(row)
  local reports = M.reports(row.watched)
  if #reports == 0 then
    vim.notify(("nitpick: no reports on #%d to hand off"):format(row.pr.number))
  elseif not hand_off then
    vim.notify("nitpick: setup({ hand_off }) isn't set", vim.log.levels.WARN)
  else
    hand_off(row.watched.target, reports)
  end
end

--- A list's title: its name, then how many PRs are in each tier.
---@param spec table one of LISTS
---@param entry nitpick.queue.Entry
---@return string
function M.title(spec, entry)
  local parts = { spec.title }
  for tier, n in ipairs(queue.counts_of(entry, spec.list) or {}) do
    if n > 0 then
      parts[#parts + 1] = ("%d %s"):format(n, spec.tiers[tier].label)
    end
  end
  return table.concat(parts, " \u{b7} ")
end

--- How long ago `ms` milliseconds is, roughly.
---@param ms integer
---@return string
function M.ago(ms)
  local min = math.floor(ms / 60000)
  return min < 1 and "just now" or ("%dm ago"):format(min)
end

--- Set the hooks and keep every queue buffer drawn as the queue changes.
---@param opts { open: (fun(pr: nitpick.queue.PR, dir: string, list: nitpick.queue.List, verdict: nitpick.queue.Verdict))?, details: (fun(pr: nitpick.queue.PR): nitpick.Chunk[][])?, hand_off: (fun(pr: nitpick.resolver.PR, reports: nitpick.resolver.Report[]))? }
---   open      what <CR> does with a PR; defaults to opening it in the browser
---   details   lines drawn under each PR's title and reason, such as its diff size
---   hand_off  what <M-a> does with an outbox PR's reports, such as start an agent on them
function M.setup(opts)
  open = opts.open or default_open
  details = opts.details or no_details
  hand_off = opts.hand_off
  vim.api.nvim_create_autocmd("User", {
    group = vim.api.nvim_create_augroup("nitpick_queue_buffer", { clear = true }),
    pattern = "NitpickQueueChanged",
    callback = function()
      for buf, _ in pairs(states) do
        if vim.api.nvim_buf_is_valid(buf) then
          M.redraw(buf)
        end
      end
    end,
  })
end

return M
