local Config = require("tiny-image.config")
local uv = vim.uv

local M = {}

local function ensure_cache_dir()
  local dir = Config.options.cache
  vim.fn.mkdir(dir, "p")
  return dir
end

local function ext_of(path)
  local clean = path:gsub("[?#].*$", "")
  local ext = clean:match("%.([^./\\]+)$")
  return ext and ext:lower() or ""
end

local function parse_codediff(uri)
  local git_root, rev, filepath = uri:match("^codediff:///(.-)///([a-fA-F0-9]+%^?)/(.+)$")
  if not git_root then
    git_root, rev, filepath = uri:match("^codediff:///(.-)///([A-Za-z][A-Za-z0-9_~^%-]*)/(.+)$")
  end
  if not git_root then
    git_root, rev, filepath = uri:match("^codediff:///(.-)///(:[0-9]:?)/(.+)$")
  end
  if not (git_root and rev and filepath) then
    return nil
  end
  return {
    kind = "codediff",
    scheme = "codediff",
    uri = uri,
    git_root = git_root,
    rev = rev,
    filepath = filepath,
    ext = ext_of(filepath),
    label = string.format("%s (%s)", vim.fs.basename(filepath), rev),
  }
end

local function parse_fugitive_like(uri, scheme)
  local prefix = "^" .. scheme .. ":///(.-)//([^/]*)/(.+)$"
  local git_dir, rev, filepath = uri:match(prefix)
  if not (git_dir and filepath) then
    return nil
  end
  if rev == "" then
    rev = ":0"
  elseif rev:match("^%d+$") and #rev == 1 then
    rev = ":" .. rev
  end
  return {
    kind = scheme,
    scheme = scheme,
    uri = uri,
    git_dir = git_dir,
    rev = rev,
    filepath = filepath,
    ext = ext_of(filepath),
    label = string.format("%s (%s)", vim.fs.basename(filepath), rev),
  }
end

function M.classify(ref)
  if type(ref) ~= "string" or ref == "" then
    return { kind = "unknown", uri = ref or "" }
  end

  local scheme = ref:match("^([%a][%w+.-]*)://")
  if not scheme then
    local path = vim.fs.normalize(vim.fn.fnamemodify(ref, ":p"))
    return {
      kind = "local",
      path = path,
      ext = ext_of(path),
      label = vim.fs.basename(path),
    }
  end

  local lower = scheme:lower()
  if lower == "file" then
    local path = vim.fs.normalize(vim.uri_to_fname(ref))
    return {
      kind = "local",
      scheme = "file",
      path = path,
      ext = ext_of(path),
      label = vim.fs.basename(path),
    }
  end

  if Config.options.sources and type(Config.options.sources[lower]) == "function" then
    return {
      kind = "custom",
      scheme = lower,
      uri = ref,
      ext = ext_of(ref),
      label = vim.fs.basename(ref),
    }
  end

  if lower == "codediff" then
    return parse_codediff(ref) or { kind = "unknown", scheme = lower, uri = ref }
  end

  if lower == "fugitive" or lower == "gitsigns" then
    return parse_fugitive_like(ref, lower) or { kind = "unknown", scheme = lower, uri = ref }
  end

  if lower == "http" or lower == "https" then
    return {
      kind = "http",
      scheme = lower,
      uri = ref,
      ext = ext_of(ref),
      label = vim.fs.basename(ref:gsub("[?#].*$", "")),
    }
  end

  return {
    kind = "unknown",
    scheme = lower,
    uri = ref,
  }
end

function M.is_virtual(ref)
  local info = M.classify(ref)
  return info.kind ~= "local"
end

local function write_atomic(dest, data)
  local tmp = string.format("%s.%d.%d.tmp", dest, vim.fn.getpid(), math.random(100000, 999999))
  local fd, err = uv.fs_open(tmp, "w", 384)
  if not fd then
    return false, err
  end
  local ok, werr = uv.fs_write(fd, data, 0)
  uv.fs_close(fd)
  if not ok then
    pcall(uv.fs_unlink, tmp)
    return false, werr
  end
  local rok, rerr = uv.fs_rename(tmp, dest)
  if not rok then
    pcall(uv.fs_unlink, tmp)
    return false, rerr
  end
  return true
end

local function git_base_args(info)
  if info.git_root then
    return { "git", "-C", info.git_root }
  end
  return { "git", "--git-dir=" .. info.git_dir }
end

local function git_spec(rev, filepath)
  if rev:match("^:%d:$") then
    return rev .. filepath
  end
  return rev .. ":" .. filepath
end

local function is_immutable_sha(rev)
  return rev:match("^[a-fA-F0-9]+$") ~= nil and #rev >= 40
end

local function resolve_git(info, opts, cb)
  local base = git_base_args(info)
  local spec = git_spec(info.rev, info.filepath)

  local function extract_with_key(object_key)
    local cache_dir = ensure_cache_dir()
    local ext = info.ext ~= "" and ("." .. info.ext) or ""
    local digest = vim.fn.sha256(object_key):sub(1, 20)
    local dest = vim.fs.joinpath(cache_dir, "git-" .. digest .. ext)

    local existing = not opts.force and uv.fs_stat(dest) or nil
    if existing and existing.size > 0 then
      cb({
        kind = info.kind,
        path = dest,
        cache_key = "git:" .. object_key,
        stat = existing,
        ext = info.ext,
        label = info.label,
        source_uri = info.uri,
      })
      return
    end

    local cmd = vim.list_extend(vim.deepcopy(base), { "show", spec })
    vim.system(cmd, { text = false }, function(res)
      vim.schedule(function()
        if res.code ~= 0 then
          local stderr = vim.trim(res.stderr or "")
          if
            stderr:find("does not exist", 1, true)
            or stderr:find("exists on disk, but not in", 1, true)
            or stderr:find("invalid object name", 1, true)
            or stderr:find("Path '", 1, true)
          then
            cb({
              kind = info.kind,
              missing = true,
              reason = "not_in_revision",
              label = info.label,
              source_uri = info.uri,
              err = string.format("Not present in %s", info.rev),
            })
            return
          end
          cb({
            kind = info.kind,
            err = stderr ~= "" and stderr or ("git show failed with exit code " .. tostring(res.code)),
            label = info.label,
            source_uri = info.uri,
          })
          return
        end

        local ok, werr = write_atomic(dest, res.stdout or "")
        if not ok then
          cb({
            kind = info.kind,
            err = "Failed to write git cache file: " .. tostring(werr),
            label = info.label,
            source_uri = info.uri,
          })
          return
        end

        local stat = uv.fs_stat(dest)
        cb({
          kind = info.kind,
          path = dest,
          cache_key = "git:" .. object_key,
          stat = stat,
          ext = info.ext,
          label = info.label,
          source_uri = info.uri,
        })
      end)
    end)
  end

  if is_immutable_sha(info.rev) then
    extract_with_key((info.git_root or info.git_dir) .. "::" .. spec)
    return
  end

  local rev_cmd = vim.list_extend(vim.deepcopy(base), { "rev-parse", "--verify", spec })
  vim.system(rev_cmd, { text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        cb({
          kind = info.kind,
          missing = true,
          reason = "not_in_revision",
          label = info.label,
          source_uri = info.uri,
          err = string.format("Not present in %s", info.rev),
        })
        return
      end
      local oid = vim.trim(res.stdout or "")
      extract_with_key((info.git_root or info.git_dir) .. "::" .. oid .. "::" .. info.filepath)
    end)
  end)
end

local function resolve_http(info, opts, cb)
  if not opts.allow_http then
    cb({ ignored = true, kind = "http", source_uri = info.uri })
    return
  end

  local cache_dir = ensure_cache_dir()
  local ext = info.ext ~= "" and ("." .. info.ext) or ".img"
  local digest = vim.fn.sha256(info.uri):sub(1, 20)
  local dest = vim.fs.joinpath(cache_dir, "url-" .. digest .. ext)

  local existing = not opts.force and uv.fs_stat(dest) or nil
  if existing and existing.size > 0 then
    cb({
      kind = "http",
      path = dest,
      cache_key = "http:" .. info.uri .. ":" .. existing.size,
      stat = existing,
      ext = info.ext,
      label = info.label,
      source_uri = info.uri,
    })
    return
  end

  local tmp = string.format("%s.%d.%d.tmp", dest, vim.fn.getpid(), math.random(100000, 999999))
  local cmd
  if vim.fn.executable("curl") == 1 then
    cmd = { "curl", "-fsSL", "--max-time", "15", "-o", tmp, info.uri }
  elseif vim.fn.executable("wget") == 1 then
    cmd = { "wget", "-q", "-T", "15", "-O", tmp, info.uri }
  else
    cb({ kind = "http", err = "Neither curl nor wget is available", label = info.label, source_uri = info.uri })
    return
  end

  vim.system(cmd, { text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        pcall(uv.fs_unlink, tmp)
        local stderr = vim.trim(res.stderr or "")
        cb({
          kind = "http",
          err = stderr ~= "" and stderr or ("Download failed (" .. tostring(res.code) .. ")"),
          label = info.label,
          source_uri = info.uri,
        })
        return
      end

      local ok, rerr = uv.fs_rename(tmp, dest)
      if not ok then
        pcall(uv.fs_unlink, tmp)
        cb({
          kind = "http",
          err = "Failed to store downloaded image: " .. tostring(rerr),
          label = info.label,
          source_uri = info.uri,
        })
        return
      end

      local stat = uv.fs_stat(dest)
      cb({
        kind = "http",
        path = dest,
        cache_key = "http:" .. info.uri .. ":" .. (stat and stat.size or 0),
        stat = stat,
        ext = info.ext,
        label = info.label,
        source_uri = info.uri,
      })
    end)
  end)
end

function M.resolve(ref, opts, cb)
  if type(opts) == "function" then
    cb = opts
    opts = {}
  end
  opts = opts or {}

  local info = M.classify(ref)

  if info.kind == "local" then
    local stat = uv.fs_stat(info.path)
    if not stat or stat.type ~= "file" then
      cb({
        kind = "local",
        missing = true,
        path = info.path,
        label = info.label,
        err = "File not found: " .. vim.fn.fnamemodify(info.path, ":~"),
      })
      return
    end
    local cache_key = string.format(
      "local:%s:%d:%d:%d",
      info.path,
      stat.mtime.sec,
      stat.mtime.nsec,
      stat.size
    )
    cb({
      kind = "local",
      path = info.path,
      cache_key = cache_key,
      stat = stat,
      ext = info.ext,
      label = info.label,
    })
    return
  end

  if info.kind == "codediff" or info.kind == "fugitive" or info.kind == "gitsigns" then
    resolve_git(info, opts, cb)
    return
  end

  if info.kind == "http" then
    resolve_http(info, opts, cb)
    return
  end

  if info.kind == "custom" then
    local handler = Config.options.sources[info.scheme]
    handler(ref, function(result)
      vim.schedule(function()
        cb(result or { ignored = true, kind = "custom", source_uri = ref })
      end)
    end)
    return
  end

  cb({ ignored = true, kind = "unknown", scheme = info.scheme, source_uri = ref })
end

return M
