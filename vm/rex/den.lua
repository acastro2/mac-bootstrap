-- vm/rex/den.lua — den's Rex config for the Linux VM.
-- Loaded from ~/.config/rex/init.lua via pcall(require, "den").
-- Every Rex API call is guarded so older Rex servers (pre-1.0, without
-- rex.set / rex.match) still load this file without error.

if type(rex) ~= "table" then
  return {}
end

-- ── Resume rules ──────────────────────────────────────────────────────
-- Detect OpenCode sessions started with -s/--session <id> (and an optional
-- directory under ~). A plain `opencode` (new empty chat) is not matched.
if type(rex.set) == "function"
  and type(rex.match) == "table"
  and rex.match.id ~= nil
  and type(rex.match.under) == "function"
then
  rex.set("resume.trust.opencode-session", {
    command = { "opencode", { "-s", "--session" }, rex.match.id },
    detect = true,
  })

  rex.set("resume.trust.opencode-session-dir", {
    command = { "opencode", { "-s", "--session" }, rex.match.id, rex.match.under("~") },
    detect = true,
  })
end

-- ── Palette actions ───────────────────────────────────────────────────
local function basename(path)
  local clean = path:gsub("/+$", "")
  return clean:match("([^/]+)$") or clean
end

local function list_projects()
  if type(rex.exec) ~= "function" then
    error("rex.exec is not available on this Rex server", 0)
  end
  local home = os.getenv("HOME") or ""
  local dev = home .. "/Developer"
  local r, err = rex.exec(
    { "find", dev, "-maxdepth", "4", "-name", ".git", "-type", "d", "-prune" },
    { timeout = 10 }
  )
  if r == nil then
    error(err or "find failed", 0)
  end
  if not r.ok and (r.stdout == nil or r.stdout == "") then
    local msg = (r.stderr ~= nil and r.stderr ~= "") and r.stderr or ("no repos found under " .. dev)
    error(msg, 0)
  end

  local dirs = {}
  for line in (r.stdout or ""):gmatch("[^\r\n]+") do
    local repo = line:gsub("/%.git$", "")
    if repo ~= "" and repo ~= line then
      dirs[#dirs + 1] = repo
    end
  end
  table.sort(dirs)

  local prefix = dev .. "/"
  local items = {}
  for _, repo in ipairs(dirs) do
    local label = repo
    if repo:sub(1, #prefix) == prefix then
      label = repo:sub(#prefix + 1)
    end
    items[#items + 1] = {
      id = repo,
      title = label,
      icon = "folder",
    }
  end
  if #items == 0 then
    error("no git repos found under " .. dev, 0)
  end
  return items
end

local function pick_project(title)
  if type(rex.ui) ~= "table" or type(rex.ui.pick) ~= "function" then
    error("rex.ui.pick is not available on this Rex server", 0)
  end
  local items = list_projects()
  local dir, why, detail = rex.ui.pick({
    title = title,
    placeholder = "Filter git repos under ~/Developer",
    items = items,
  })
  if dir == nil then
    if why == "cancelled" then
      return nil
    end
    local msg = "project picker: " .. tostring(why or "failed")
    if detail ~= nil and detail ~= "" then
      msg = msg .. " (" .. tostring(detail) .. ")"
    end
    error(msg, 0)
  end
  return dir
end

local function open_shell_window(label, options)
  if type(rex.session) ~= "table"
    or type(rex.layout) ~= "table"
    or type(rex.layout.block) ~= "function"
  then
    error("rex.session.new_window is not available on this Rex server", 0)
  end
  local w, err = rex.session.new_window({
    window_label = label,
    layout = rex.layout.block({
      flavor = "com.superlogical.terminal.shell",
      options = options,
    }),
  })
  if err ~= nil then
    error(err, 0)
  end
  return w
end

if type(rex.action) == "function" then
  rex.action({
    name = "den_open_project",
    title = "Den: Open Project",
    description = "Pick a git repo under ~/Developer and open a shell window there.",
    category = "den",
    keywords = "den project repo developer folder window",
    run = function()
      local dir = pick_project("Open Project")
      if dir == nil then
        return
      end
      return open_shell_window(basename(dir), { cwd = dir })
    end,
  })

  rex.action({
    name = "den_open_opencode",
    title = "Den: Open OpenCode in Project",
    description = "Pick a git repo under ~/Developer and open a window running OpenCode.",
    category = "den",
    keywords = "den opencode agent project repo",
    run = function()
      local dir = pick_project("Open OpenCode")
      if dir == nil then
        return
      end
      return open_shell_window(basename(dir), {
        cwd = dir,
        command = { "opencode" },
      })
    end,
  })

  rex.action({
    name = "den_open_claude",
    title = "Den: Open Claude in Project",
    description = "Pick a git repo under ~/Developer and open a window running Claude Code.",
    category = "den",
    keywords = "den claude agent project repo",
    run = function()
      local dir = pick_project("Open Claude")
      if dir == nil then
        return
      end
      return open_shell_window(basename(dir), {
        cwd = dir,
        command = { "claude" },
      })
    end,
  })

  rex.action({
    name = "den_status",
    title = "Den: Status",
    description = "Open a shell window and run den so the dashboard stays readable.",
    category = "den",
    keywords = "den status dashboard health",
    run = function()
      return open_shell_window("den", {
        initial_input = "den\r",
      })
    end,
  })
end

return {}
