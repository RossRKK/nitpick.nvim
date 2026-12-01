-- A PR's colour: one of a fixed palette, picked by a hash of its number, its
-- number drawn as a banner (bold white on the colour, as Claude Code draws a
-- session's) wherever a PR number is shown, so a PR looks the same everywhere.

local M = {}

-- Claude Code's session colours, then Tailwind's 600 shades of the hues between
-- them, so neighbouring entries in a list rarely share one.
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

--- PR `number`'s number as a banner chunk: " #123 " in its colour.
---@param number integer
---@return { [1]: string, [2]: string }
function M.banner(number)
  return { " #" .. number .. " ", M.hl(number) }
end

--- The highlight group PR `number` is drawn in: a hash of its number, not the
--- number itself, so neighbouring PRs don't simply step through the colours.
---@param number integer
---@return string
function M.hl(number)
  local hash = tonumber(vim.fn.sha256(tostring(number)):sub(1, 8), 16)
  return "NitpickPrBanner" .. (hash % #M.PALETTE + 1)
end

--- A banner group per palette colour, leaving one a colourscheme or user set alone.
local function define()
  for i, colour in ipairs(M.PALETTE) do
    vim.api.nvim_set_hl(0, "NitpickPrBanner" .. i, { fg = "#ffffff", bg = colour, bold = true, default = true })
  end
end

-- Defined on first use and again after any colourscheme, whoever draws a banner first.
define()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("nitpick_pr_colour", { clear = true }),
  callback = define,
})

return M
