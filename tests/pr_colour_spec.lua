-- A PR's colour: picked by a hash of its number, its number drawn as a banner.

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

  it("pads a PR's number as its banner", function()
    assert.same({ " #8505 ", pr_colour.hl(8505) }, pr_colour.banner(8505))
  end)
end)
