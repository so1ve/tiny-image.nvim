local Cli = require("tiny-image.cli")
local Config = require("tiny-image.config")
local Terminal = require("tiny-image.terminal")

local M = {}

local function check_any(bins, ok_msg, warn_msg)
  for _, bin in ipairs(bins) do
    if vim.fn.executable(bin) == 1 then
      vim.health.ok(string.format("%s (`%s`)", ok_msg, bin))
      return true
    end
  end
  vim.health.warn(warn_msg)
  return false
end

function M.check()
  vim.health.start("tiny-image.nvim")

  local done = false
  Terminal.detect(function()
    done = true
  end)
  vim.wait(600, function()
    return done
  end, 10)

  local env = Terminal.env()
  if env.supported then
    vim.health.ok(string.format("Terminal `%s` supports Kitty Graphics Protocol", env.name))
  else
    vim.health.error(
      string.format("Terminal `%s` does not advertise Kitty Graphics Protocol support", env.name),
      { "Use Ghostty, Kitty, WezTerm, or Herdr with `kitty_graphics = true`", "Or set `terminal = { force = true }`" }
    )
  end

  if env.placeholders then
    vim.health.ok("Unicode Placeholders enabled (zero-flicker extmark rendering)")
  elseif env.supported then
    vim.health.warn("Unicode Placeholders unavailable; direct placement fallback will be used")
  end

  local sz = Terminal.size()
  vim.health.info(
    string.format(
      "Terminal size: %dx%d px (%dx%d cells, cell=%.1fx%.1f px, scale=%.2f)",
      sz.width,
      sz.height,
      sz.columns,
      sz.rows,
      sz.cell_width,
      sz.cell_height,
      sz.scale
    )
  )

  vim.health.ok("Native PNG rendering requires no external converters")

  local cli_bin = Cli.find()
  if cli_bin then
    local res = vim.system({ cli_bin, "version" }, { text = true }):wait()
    local ver = res.code == 0 and vim.trim(res.stdout or "") or "unknown"
    vim.health.ok(
      string.format("Built-in Rust CLI ready: `%s` (v%s) — handles JPEG/WebP/GIF/BMP/TIFF/ICO/SVG/diff", cli_bin, ver)
    )
  else
    vim.health.warn(
      "Built-in CLI (`tiny-image-cli`) not installed yet",
      { "Run `:TinyImageDownload` for a prebuilt binary, or `:TinyImageBuild` to compile locally with Cargo" }
    )
  end

  check_any(
    { "magick", "convert", "ffmpeg" },
    "Raster image conversion available (JPG/GIF/BMP/TIFF/AVIF/HEIC)",
    "No general raster converter found (`magick`, `convert`, or `ffmpeg`). Only native PNG files will render."
  )
  check_any(
    { "dwebp", "magick", "convert", "ffmpeg" },
    "WebP conversion available",
    "No WebP converter found (`dwebp`, `magick`, or `ffmpeg`)."
  )
  check_any(
    { "resvg", "rsvg-convert", "magick", "convert" },
    "SVG conversion available",
    "No SVG converter found (`resvg`, `rsvg-convert`, or `magick`)."
  )
  check_any(
    { "pdftoppm", "magick", "convert" },
    "PDF conversion available",
    "No PDF converter found (`pdftoppm` or `magick`)."
  )
  check_any({ "typst" }, "Typst math rendering available", "`typst` not found (optional, for Typst math blocks).")
  check_any(
    { "tectonic", "pdflatex" },
    "LaTeX math rendering available",
    "`tectonic` / `pdflatex` not found (optional, for LaTeX math blocks)."
  )
  check_any({ "mmdc" }, "Mermaid rendering available", "`mmdc` not found (optional, for Mermaid code blocks).")

  local viewer = Config.resolve_viewer()
  if viewer then
    vim.health.ok(string.format("External viewer: `%s`", table.concat(viewer, " ")))
  else
    vim.health.warn("No external image viewer found in `viewer` list")
  end

  vim.health.info("Cache directory: " .. Config.options.cache)
end

return M
