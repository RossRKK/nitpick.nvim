-- A PR's colour: picked by a hash of its number, its number drawn as a pill.

local assert = require("luassert")
local pr_colour = require("nitpick.pr_colour")

describe("pr_colour", function()
  after_each(function()
    vim.api.nvim_set_hl(0, "NitpickPrBanner2", {})
    vim.api.nvim_exec_autocmds("ColorScheme", {})
  end)

  it("draws each palette colour as a banner, bold white on the colour, leaving one already set alone", function()
    vim.api.nvim_set_hl(0, "NitpickPrBanner2", { fg = "#000001" })
    vim.api.nvim_exec_autocmds("ColorScheme", {})
    local first = vim.api.nvim_get_hl(0, { name = "NitpickPrBanner1" })
    assert.same({ tonumber(pr_colour.PALETTE[1]:sub(2), 16), 0xffffff, true }, { first.bg, first.fg, first.bold })
    assert.equals(1, vim.api.nvim_get_hl(0, { name = "NitpickPrBanner2" }).fg)
  end)

  it("picks a PR's colour by a hash of its number, the same every time, using every colour", function()
    local seen = {}
    for n = 1, 2000 do
      local hl = pr_colour.hl(n)
      assert.equals(hl, pr_colour.hl(n))
      seen[hl] = true
    end
    assert.equals(#pr_colour.PALETTE, vim.tbl_count(seen))
  end)

  it("draws a PR's number as a pill: the number in its banner between caps in the same colour", function()
    local cap = pr_colour.cap_hl(8505)
    assert.same({ { "\u{e0b6}", cap }, { "#8505", pr_colour.hl(8505) }, { "\u{e0b4}", cap } }, pr_colour.pill(8505))
    assert.equals(pr_colour.hl(8505):match("%d+$"), cap:match("%d+$"))
  end)

  it("draws each palette colour's caps in that colour on the background", function()
    local cap = vim.api.nvim_get_hl(0, { name = "NitpickPrCap1" })
    assert.same({ tonumber(pr_colour.PALETTE[1]:sub(2), 16), nil }, { cap.fg, cap.bg })
  end)
end)

describe("the GitHub userscript", function()
  local function userscript(...)
    local done = vim.system({ "node", "tests/userscript.js", ... }, { text = true }):wait()
    assert.equals(0, done.code, done.stderr)
    return vim.json.decode(done.stdout)
  end

  it("gives each PR the colour nitpick does", function()
    local numbers, want = {}, {}
    for n = 1, 2000 do
      numbers[n] = tostring(n)
      want[n] = pr_colour.PALETTE[tonumber(pr_colour.hl(n):match("%d+$"))]
    end
    assert.same(want, userscript("colour", unpack(numbers)))
  end)

  it("finds #123 and a PR URL's number, but not an entity, a leading zero, 7 digits or a word", function()
    local text = "see #9272, owner/repo#12 and https://github.com/o/r/pull/8505 but not &#123; #0123 #1234567 #12ab"
    assert.same({ { 4, 9, 9272 }, { 21, 24, 12 }, { 57, 61, 8505 } }, userscript("matches", text))
  end)

  it("moves each PR number into a pill after the texts, and leaves each text what came before", function()
    assert.same({
      kept = { "Fix " },
      added = { { number = 12, text = "#12" }, " and https://x/pull/", { number = 3, text = "3" }, "." },
    }, userscript("plan", "Fix #12 and https://x/pull/3."))
  end)

  it("draws a number React writes across texts, as #{number} in longer text", function()
    assert.same({
      kept = { "Stack ", "", "" },
      added = { { number = 9132, text = "#9132" }, " · pj/branch" },
    }, userscript("plan", "Stack #", "9132", " · pj/branch"))
  end)

  it("marks an element wholly a PR number anywhere, but splits longer text only where it may", function()
    assert.same({ kind = "mark", number = 9520 }, userscript("drawing", "false", "#9520", "#", "9520"))
    assert.same({ kind = "split" }, userscript("drawing", "true", "Fix #12 bug", "Fix #12 bug"))
    assert.equals(vim.NIL, userscript("drawing", "false", "Fix #12 bug", "Fix #12 bug"))
  end)

  it("knows an element is wholly a PR number, past spaces, but not with other text", function()
    assert.same({ 30000, vim.NIL, vim.NIL }, userscript("whole", " #30000 ", "#12 merged", "/pull/12"))
  end)
end)
