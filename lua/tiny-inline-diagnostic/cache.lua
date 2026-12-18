local M = {}

local diagnostics_cache = {}
local by_lnum_cache = {}
-- positions_cache[bufnr][diag] = edit-tracked position of the diagnostic
local positions_cache = {}
-- Column of a diagnostic's extmark when the diagnostic was first indexed. nvim
-- clamps the extmark into the line (e.g. at the end of the line), so columns
-- are shifted by how far the extmark moved since, not taken from it directly
local base_col = setmetatable({}, { __mode = "k" })
-- changedtick the line index was built at, for buffers whose index uses
-- extmark-tracked positions (see index_by_lnum)
local index_tick = {}
-- ns_store[bufnr][namespace] = that namespace's diagnostic list. The lists
-- coming from DiagnosticChanged payloads are live references into nvim's own
-- diagnostic cache: they must never be mutated.
local ns_store = {}

---Positions of the extmarks nvim (0.12+) keeps in the namespace's location_ns
---so diagnostics follow text edits (diag._extmark_id); diag.lnum/col stay what
---the server sent until it republishes. This is internal data: read defensively.
---@param bufnr number
---@param namespace number
---@return table<number, {[1]: number, [2]: number}|false>|nil {row, col} by extmark id, false if invalidated
local function tracked_rows(bufnr, namespace)
  local ok, ns = pcall(vim.diagnostic.get_namespace, namespace)
  local user_data = ok and type(ns) == "table" and ns.user_data
  local location_ns = type(user_data) == "table" and user_data.location_ns
  if type(location_ns) ~= "number" then
    return nil
  end
  local marks_ok, marks =
    pcall(vim.api.nvim_buf_get_extmarks, bufnr, location_ns, 0, -1, { details = true })
  if not marks_ok then
    return nil
  end
  local rows = {}
  for _, mark in ipairs(marks) do
    rows[mark[1]] = not (mark[4] and mark[4].invalid) and { mark[2], mark[3] }
  end
  return rows
end

---Bucket a list by the line its diagnostics are currently at: the tracked
---extmark position when nvim provides one, else lnum. Diagnostics whose range
---was deleted are left out, like the built-in virtual text does. Bucketing
---preserves the global order, so each bucket of a severity-sorted list stays
---sorted (severity asc, _extmark_id desc, #164)
---@param bufnr number
---@param diagnostics table
---@return table<number, table> by_lnum
---@return boolean tracked whether any tracked position was used
---@return table<table, {lnum: number, col: number, end_lnum: number, end_col: number}> positions
---  tracked position by diagnostic, for the diagnostics that have one
local function index_by_lnum(bufnr, diagnostics)
  local by_lnum = {}
  local rows_by_ns = {}
  local tracked = false
  local positions = {}
  for _, diag in ipairs(diagnostics) do
    local lnum = diag.lnum
    if diag._extmark_id and diag.namespace then
      local rows = rows_by_ns[diag.namespace]
      if rows == nil then
        rows = tracked_rows(bufnr, diag.namespace) or false
        rows_by_ns[diag.namespace] = rows
      end
      local mark = rows and rows[diag._extmark_id]
      if rows and mark ~= nil then
        tracked = true
        lnum = mark and mark[1] or nil
        if mark then
          base_col[diag] = base_col[diag] or mark[2]
          local shift = mark[2] - base_col[diag]
          local end_lnum = diag.end_lnum or diag.lnum
          positions[diag] = {
            lnum = mark[1],
            col = diag.col + shift,
            end_lnum = mark[1] + end_lnum - diag.lnum,
            -- end_col is on the last line, which only moves with the start on a single line
            end_col = (diag.end_col or diag.col) + (end_lnum == diag.lnum and shift or 0),
          }
        end
      end
    end
    if lnum then
      local bucket = by_lnum[lnum]
      if bucket then
        bucket[#bucket + 1] = diag
      else
        by_lnum[lnum] = { diag }
      end
    end
  end
  return by_lnum, tracked, positions
end

---@param bufnr number
---@return number|nil
local function changedtick(bufnr)
  return vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_get_changedtick(bufnr) or nil
end

---@param bufnr number
local function build_index(bufnr)
  local by_lnum, tracked, positions = index_by_lnum(bufnr, diagnostics_cache[bufnr])
  by_lnum_cache[bufnr] = by_lnum
  positions_cache[bufnr] = positions
  index_tick[bufnr] = tracked and changedtick(bufnr) or nil
end

---_extmark_id is attached by nvim core in vim.diagnostic.get(); tie-break on
---it because table.sort is unstable and equal severities would render in
---random order otherwise (#164)
local function compare_severity(a, b)
  return a.severity < b.severity
    or (
      a.severity == b.severity
      and a._extmark_id ~= nil
      and b._extmark_id ~= nil
      and a._extmark_id > b._extmark_id
    )
end

---Store a freshly built flat list as the buffer's sorted cache + line index
---@param bufnr number
---@param flat table
local function set_sorted(bufnr, flat)
  table.sort(flat, compare_severity)
  diagnostics_cache[bufnr] = flat
  build_index(bufnr)
end

---@param bufnr number
---@return table
function M.get(bufnr)
  return diagnostics_cache[bufnr] or {}
end

---Per-line buckets of the cached diagnostics, keyed by their current
---(edit-tracked) line. Buckets are cache-owned: callers must not mutate them.
---@param bufnr number
---@return table<number, table> by_lnum
---@return table<table, table> positions edit-tracked positions (see index_by_lnum)
function M.get_by_line(bufnr)
  if index_tick[bufnr] and index_tick[bufnr] ~= changedtick(bufnr) then
    build_index(bufnr)
  end
  return by_lnum_cache[bufnr] or {}, positions_cache[bufnr] or {}
end

---Bucket an arbitrary diagnostic list by current line, like get_by_line()
---@param bufnr number
---@param diagnostics table
---@return table<number, table> by_lnum
---@return table<table, table> positions
function M.index_by_line(bufnr, diagnostics)
  local by_lnum, _, positions = index_by_lnum(bufnr, diagnostics)
  return by_lnum, positions
end

---Replace the whole cache for a buffer with a full diagnostic list
---@param bufnr number
---@param diagnostics table|nil
function M.update(bufnr, diagnostics)
  local store = {}
  if diagnostics == nil or vim.tbl_isempty(diagnostics) then
    diagnostics_cache[bufnr] = {}
    by_lnum_cache[bufnr] = {}
    positions_cache[bufnr] = {}
    index_tick[bufnr] = nil
  else
    local flat = {}
    for i, diag in ipairs(diagnostics) do
      flat[i] = diag
      local ns = diag.namespace or 0
      local bucket = store[ns]
      if bucket then
        bucket[#bucket + 1] = diag
      else
        store[ns] = { diag }
      end
    end
    -- No { unpack(diagnostics) }: LuaJIT caps unpack at ~8000 values.
    set_sorted(bufnr, flat)
  end
  ns_store[bufnr] = store
end

---Update from a DiagnosticChanged payload, replacing only the emitting
---namespace instead of re-fetching (and deep-copying) every diagnostic via
---vim.diagnostic.get(). An empty payload does not identify its namespace
---(reset(ns) and set(ns, {}) are indistinguishable), so it falls back to a
---full resync.
---@param bufnr number
---@param event_diags table|nil args.data.diagnostics of the event
function M.update_from_event(bufnr, event_diags)
  if not event_diags or #event_diags == 0 then
    M.update(bufnr, vim.diagnostic.get(bufnr))
    return
  end

  local store = ns_store[bufnr]
  if not store then
    store = {}
    ns_store[bufnr] = store
  end
  store[event_diags[1].namespace or 0] = event_diags

  local flat = {}
  for _, diags in pairs(store) do
    for _, diag in ipairs(diags) do
      flat[#flat + 1] = diag
    end
  end
  set_sorted(bufnr, flat)
end

---@param bufnr number
function M.clear(bufnr)
  diagnostics_cache[bufnr] = nil
  by_lnum_cache[bufnr] = nil
  positions_cache[bufnr] = nil
  index_tick[bufnr] = nil
  ns_store[bufnr] = nil
end

return M
