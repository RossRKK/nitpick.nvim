-- The review queue as a read-only markdown buffer: the PRs that need my review
-- and my own PRs, each list headed with its counts by tier, then its PRs by
-- tier, most pressing first, each PR a few lines laid out the same way. Your
-- team's PRs are only counted. Redrawn whenever the queue changes. <CR> opens
-- a PR (setup's open), gx opens it in the browser, <M-c> marks it replied to
-- and <M-x> mutes it.

local queue = require("nitpick.queue")

local M = {}

local URI_PREFIX = "nitpick://queue"

---@alias nitpick.queue.List "items"|"mine"
---@alias nitpick.Chunk { [1]: string, [2]: string? } text and its highlight group

---@class nitpick.QueueRow a row the layout drew part of a PR on
---@field pr nitpick.queue.PR
---@field verdict nitpick.queue.Verdict
---@field list nitpick.queue.List

---@class nitpick.QueueLayout
---@field lines string[]
---@field highlights { [1]: integer, [2]: integer, [3]: integer, [4]: string }[] row (1-based), start and end byte, group
---@field rows table<integer, nitpick.QueueRow> row (1-based) -> the PR drawn there

local LISTS = {
  -- Your team's PRs only counted in the title: listed, they push what is on you down out of sight.
  {
    list = "items",
    title = "Review queue",
    empty = "nothing needs your review",
    tiers = queue.TIERS,
    by_author = true,
    hidden = { [queue.TIER.YOUR_TEAM] = true },
  },
  { list = "mine", title = "My PRs", empty = "you have no open PRs here", tiers = queue.MINE_TIERS, by_author = false, hidden = {} },
}


---@type fun(pr: nitpick.queue.PR, dir: string, list: nitpick.queue.List, verdict: nitpick.queue.Verdict)
local function default_open(pr)
  vim.ui.open(pr.url)
end

---@type fun(pr: nitpick.queue.PR): nitpick.Chunk[][]
local function no_details()
  return {}
end

-- Setup's hooks: what <CR> does with a PR, and the lines drawn under each PR.
local open, details = default_open, no_details

local states = {} ---@type table<integer, { dir: string, rows: table<integer, nitpick.QueueRow> }>

local ns = vim.api.nvim_create_namespace("nitpick_queue")
-- Over render-markdown's heading colour, which would draw every PR's number alike.
local TEXT_PRIORITY = 10000

-- PR number colours: Claude Code's session colours, then Tailwind's 600 shades of
-- the hues between them, so neighbouring entries in a list rarely share one.
M.PALETTE = {
  "#dc2626", -- red
  "#6a9bcc", -- blue
  "#16a34a", -- green
  "#ca8a04", -- yellow
  "#827dbd", -- purple
  "#0891b2", -- cyan
  "#c46686", -- pink
  "#d97757", -- orange
  "#65a30d", -- lime
  "#059669", -- emerald
  "#0d9488", -- teal
  "#0284c7", -- sky
  "#4f46e5", -- indigo
  "#7c3aed", -- violet
  "#c026d3", -- fuchsia
  "#e11d48", -- rose
}

local KEYS = { "<CR>", "gx", "<M-c>", "<M-x>" }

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
    if row.list == "items" then
      queue.mark_replied(d, row.pr)
    end
  end, "Mark the PR under the cursor as replied to (its author's turn)")
  map("<M-x>", function(row, d)
    if row.list == "items" then
      queue.mute(d, row.pr)
    end
  end, "Mute the PR under the cursor until requested by name again")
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
    row({ { "Fetching the review queue\u{2026}", "Comment" } })
    return { lines = lines, highlights = highlights, rows = rows }
  end
  if entry.err then
    row({ { "Couldn't fetch the review queue: " .. entry.err, "DiagnosticError" } })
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
      if spec.list == "items" and entry.repo then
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
        row({ { "### " }, { " #" .. it.pr.number .. " ", M.number_hl(it.pr.number) }, { " " .. it.pr.title } })
        local about = {}
        if spec.by_author then
          about = { { "@" .. it.pr.author, "Identifier" }, { " \u{b7} ", "Comment" } }
        end
        about[#about + 1] = { it.verdict.reason, "Comment" }
        row(about)
        for _, detail in ipairs(details_of(it.pr)) do
          row(detail)
        end
        for r = first, #lines do
          rows[r] = { pr = it.pr, verdict = it.verdict, list = spec.list }
        end
      end
    end
  end
  return { lines = lines, highlights = highlights, rows = rows }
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

--- The highlight group PR `number` is drawn in: a hash of its number, not the
--- number itself, so neighbouring PRs don't simply step through the colours.
---@param number integer
---@return string
function M.number_hl(number)
  local hash = tonumber(vim.fn.sha256(tostring(number)):sub(1, 8), 16)
  return "NitpickQueuePr" .. (hash % #M.PALETTE + 1)
end

--- A banner group per palette colour, bold white on it as Claude Code draws a
--- session's, leaving one a colourscheme or user set alone.
local function define_highlights()
  for i, colour in ipairs(M.PALETTE) do
    vim.api.nvim_set_hl(0, "NitpickQueuePr" .. i, { fg = "#ffffff", bg = colour, bold = true, default = true })
  end
end

--- How long ago `ms` milliseconds is, roughly.
---@param ms integer
---@return string
function M.ago(ms)
  local min = math.floor(ms / 60000)
  return min < 1 and "just now" or ("%dm ago"):format(min)
end

--- Set the hooks and keep every queue buffer drawn as the queue changes.
---@param opts { open: (fun(pr: nitpick.queue.PR, dir: string, list: nitpick.queue.List, verdict: nitpick.queue.Verdict))?, details: (fun(pr: nitpick.queue.PR): nitpick.Chunk[][])? }
---   open     what <CR> does with a PR; defaults to opening it in the browser
---   details  lines drawn under each PR's title and reason, such as its diff size
function M.setup(opts)
  open = opts.open or default_open
  details = opts.details or no_details
  define_highlights()
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = vim.api.nvim_create_augroup("nitpick_queue_highlights", { clear = true }),
    callback = define_highlights,
  })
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
