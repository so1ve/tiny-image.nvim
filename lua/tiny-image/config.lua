local M = {}

M.defaults = {
  formats = {
    "png",
    "jpg",
    "jpeg",
    "gif",
    "bmp",
    "webp",
    "tiff",
    "tif",
    "ico",
    "heic",
    "avif",
    "svg",
    "pdf",
    "icns",
  },
  -- Text-editable image formats (e.g. SVG) are not hijacked on BufReadCmd;
  -- use :TinyImagePreview (or your own keymap) to preview them while editing.
  text_formats = {
    "svg",
  },
  cache = vim.fs.joinpath(vim.fn.stdpath("cache"), "tiny-image"),
  max_convert_size = "1920x1080>",
  max_lru_bytes = 200 * 1024 * 1024,
  max_concurrent_jobs = 4,
  cli = {
    enabled = true,
    path = nil,
    cargo = nil,
    repo = "so1ve/tiny-image.nvim",
    version = nil,
    auto_download = true,
    auto_build = false,
  },
  viewer = { "swayimg", "imv", "loupe", "xdg-open", "open" },
  terminal = {
    force = false,
    placeholders = nil,
    remote = nil,
  },
  wo = {
    wrap = false,
    number = false,
    relativenumber = false,
    cursorcolumn = false,
    signcolumn = "no",
    foldcolumn = "0",
    list = false,
    spell = false,
    statuscolumn = "",
  },
  keys = {
    zoom_in = "+",
    zoom_out = "-",
    zoom_reset = "0",
    zoom_actual = "1",
    info = "i",
    open_external = "o",
    reload = "r",
    diff_compare = "D",
  },
  integrations = {
    codediff = true,
    fugitive = true,
    gitsigns = true,
    snacks_picker = true,
  },
  sources = {},
  doc = {
    enabled = true,
    inline = true,
    float = true,
    remote = true,
    max_width = 80,
    max_height = 30,
    conceal_math = true,
    img_dirs = { "img", "images", "assets", "static", "public", "media", "attachments" },
    filetypes = { "markdown", "html", "typst", "tex", "plaintex", "norg", "org" },
    math = {
      enabled = true,
      typst = {
        template = table.concat({
          "#set page(width: auto, height: auto, margin: (x: 2pt, y: 2pt))",
          "#show math.equation.where(block: false): set text(top-edge: \"bounds\", bottom-edge: \"bounds\")",
          "#set text(size: 12pt, fill: rgb(\"${color}\"))",
          "${content}",
        }, "\n"),
      },
      latex = {
        font_size = "Large",
        packages = { "amsmath", "amssymb", "amsfonts", "amscd", "mathtools" },
        template = table.concat({
          "\\documentclass[preview,border=0pt,varwidth,12pt]{standalone}",
          "\\usepackage{${packages}}",
          "\\begin{document}",
          "{ \\${font_size} \\selectfont",
          "  \\color[HTML]{${color}}",
          "${content}}",
          "\\end{document}",
        }, "\n"),
      },
    },
    mermaid = {
      enabled = true,
    },
    resolve = nil,
  },
}

M.options = vim.deepcopy(M.defaults)

local function build_format_set(formats)
  local set = {}
  for _, fmt in ipairs(formats or {}) do
    if type(fmt) == "string" and fmt ~= "" then
      set[fmt:lower()] = true
    end
  end
  return set
end

M.format_set = build_format_set(M.options.formats)
M.text_format_set = build_format_set(M.options.text_formats)

function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  if opts and opts.formats ~= nil then
    M.options.formats = vim.deepcopy(opts.formats)
  end
  if opts and opts.text_formats ~= nil then
    M.options.text_formats = vim.deepcopy(opts.text_formats)
  end
  if opts and opts.viewer ~= nil then
    M.options.viewer = type(opts.viewer) == "string" and { opts.viewer } or vim.deepcopy(opts.viewer)
  end
  M.format_set = build_format_set(M.options.formats)
  M.text_format_set = build_format_set(M.options.text_formats)
  return M.options
end

function M.supports_format(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local clean = path:gsub("[?#].*$", "")
  local ext = clean:match("%.([^./\\]+)$")
  if not ext then
    return false
  end
  return M.format_set[ext:lower()] == true
end

function M.is_text_format(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  local clean = path:gsub("[?#].*$", "")
  local ext = clean:match("%.([^./\\]+)$")
  if not ext then
    return false
  end
  return M.text_format_set[ext:lower()] == true
end

function M.resolve_viewer()
  for _, candidate in ipairs(M.options.viewer or {}) do
    if type(candidate) == "table" and candidate[1] and vim.fn.executable(candidate[1]) == 1 then
      return candidate
    elseif type(candidate) == "string" and vim.fn.executable(candidate) == 1 then
      return { candidate }
    end
  end
  return nil
end

return M
