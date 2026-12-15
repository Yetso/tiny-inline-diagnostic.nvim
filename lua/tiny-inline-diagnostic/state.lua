local M = {}

-- Lua patterns matched against the full mode name (see mode(1))
local disabled_mode_patterns = {}

M.enabled = true
M.user_toggle_state = true

---@param opts table
function M.init(opts)
  disabled_mode_patterns = {}
  M.user_toggle_state = true

  if not opts.options.enable_on_select then
    -- Visual (v, V, CTRL-V) and Select (s, S, CTRL-S) modes
    table.insert(disabled_mode_patterns, "^[vVsS\22\19]")
  end

  if not opts.options.enable_on_insert then
    -- Insert and Replace modes, with their submodes (ic, ix, Rv, ...), and
    -- Normal mode entered from them with CTRL-O (niI, niR, niV)
    table.insert(disabled_mode_patterns, "^[iR]")
    table.insert(disabled_mode_patterns, "^ni")
  end
end

---@param mode string
---@return boolean
function M.is_mode_disabled(mode)
  if type(mode) ~= "string" then
    return false
  end
  for _, pattern in ipairs(disabled_mode_patterns) do
    if mode:find(pattern) then
      return true
    end
  end
  return false
end

---Whether entering `mode` should leave the display as it is: Operator-pending
---and Cmdline modes are passed through, and return to the mode they came from
---(e.g. i -> niI -> no -> niI -> i for CTRL-O dw in Insert mode)
---@param mode string
---@return boolean
function M.is_mode_transient(mode)
  return type(mode) == "string" and (mode:find("^no") or mode:find("^c")) ~= nil
end

function M.enable()
  M.enabled = true
end

function M.disable()
  M.enabled = false
end

function M.user_enable()
  M.user_toggle_state = true
end

function M.user_disable()
  M.user_toggle_state = false
end

function M.user_toggle()
  M.user_toggle_state = not M.user_toggle_state
end

return M
