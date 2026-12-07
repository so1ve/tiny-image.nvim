# tiny-image.nvim

Kitty Graphics Protocol image viewer for Neovim.

`tiny-image.nvim` renders native PNG files directly from Lua using Kitty Unicode
Placeholders (`U+10EEEE`) and uses a small Rust helper (`tiny-image-cli`, embedding
`image` and `resvg`) for JPEG, WebP, GIF, BMP, TIFF, ICO, SVG, and pixel diffs.
Loading messages, errors, info lines, and images are drawn through extmarks so
buffers stay unmodified.

## Why

Existing Neovim image plugins intercept every buffer matching `*.png,...`, which
breaks virtual URI buffers (`codediff://`, `fugitive://`, `gitsigns://`), mutate
buffer lines for UI state (`W10` readonly warnings and `[+]` buffers), cache by
path alone, and shell out to `magick` even for PNG files. `tiny-image.nvim` skips
unknown URI schemes, resolves Git revision buffers through `git show`, keys local
caches by `(path, mtime, size)`, and reads PNG dimensions directly in Lua.

## Requirements

- Neovim 0.11+
- Terminal supporting the Kitty Graphics Protocol (Ghostty, Kitty, Herdr with
  `kitty_graphics = true`, or WezTerm)
- `tiny-image-cli` for non-PNG formats (downloaded automatically from GitHub
  Releases or built locally with Cargo)

Optional external tools: `pdftoppm` or `magick` (PDF/AVIF/HEIC), `typst` /
`tectonic` / `pdflatex` / `mmdc` (document math and Mermaid), and `swayimg` /
`imv` / `xdg-open` (external viewer).

## Installation

### `vim.pack`

```lua
vim.pack.add({
  "https://github.com/so1ve/tiny-image.nvim",
})

require("tiny-image").setup()
```

### `lazy.nvim`

```lua
{
  "so1ve/tiny-image.nvim",
  -- build = "cd cli && cargo build --release",
  opts = {},
}
```

When using `snacks.nvim`, disable `snacks.image` so it does not compete for
`BufReadCmd`. `tiny-image.nvim` hooks into `snacks.picker` image previews
automatically:

```lua
require("snacks").setup({
  image = { enabled = false },
})
```

## CLI

`tiny-image-cli` is resolved in this order:

1. `cli.path`
2. `tiny-image-cli` in `PATH`
3. `<plugin-root>/cli/target/release/tiny-image-cli`
4. `<stdpath("data")>/tiny-image/bin/tiny-image-cli-<tag>`

Install or update it from Neovim:

- `:TinyImageDownload` — download a prebuilt binary (`linux`/`macos` x86_64/aarch64, `windows` x86_64) with SHA-256 verification. Uses the matching `v*.*.*` tag when pinned to a release, or the rolling `nightly` CI release on `main`.
- `:TinyImageBuild` — run `cargo build --release` in `cli/`.

## Usage

Binary formats in `formats` open directly as read-only image buffers. Formats in
`text_formats` (default `{ "svg" }`) open as normal editable buffers so you can
edit source code; use `:TinyImagePreview` to toggle a side-by-side preview that
updates live as you type (200 ms debounce) and on `:w`.

```lua
vim.keymap.set("n", "<leader>ip", function()
  require("tiny-image").preview()
end, { desc = "Toggle image preview" })
```

### Commands

| Command | Action |
| --- | --- |
| `:TinyImagePreview [path]` | Toggle live split preview for current buffer, or preview `path` |
| `:TinyImageHover` | Preview image, math, or Mermaid block at cursor in a float |
| `:TinyImageToggle` | Toggle inline document rendering for current buffer |
| `:TinyImageOpen [path]` | Open current image or `path` in external viewer |
| `:TinyImageDiff` | Compare two side-by-side images (pixel diff + A/B switch) |
| `:TinyImageBuild` | Build `tiny-image-cli` locally with Cargo |
| `:TinyImageDownload` | Download prebuilt `tiny-image-cli` |
| `:TinyImageClearCache` | Clear conversion cache |
| `:checkhealth tiny-image` | Check terminal support and tools |

### Buffer Keymaps

| Key | Action |
| --- | --- |
| `+` / `=` | Zoom in |
| `-` | Zoom out |
| `0` | Fit to window |
| `1` | 1:1 pixel size |
| `i` | Toggle metadata bar |
| `o` | Open in external viewer |
| `r` | Reload (bypass cache) |
| `D` | Side-by-side image diff |

## Configuration

Defaults:

```lua
require("tiny-image").setup({
  formats = { "png", "jpg", "jpeg", "gif", "bmp", "webp", "tiff", "tif", "ico", "heic", "avif", "svg", "pdf", "icns" },
  text_formats = { "svg" },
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
  integrations = {
    codediff = true,
    fugitive = true,
    gitsigns = true,
    snacks_picker = true,
  },
  doc = {
    enabled = true,
    inline = true,
    float = true,
    remote = true,
    max_width = 80,
    max_height = 30,
    conceal_math = true,
    img_dirs = { "img", "images", "assets", "static", "public", "media", "attachments" },
  },
})
```

## License

[MIT](./LICENSE).
