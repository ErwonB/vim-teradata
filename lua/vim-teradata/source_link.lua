-- Links result grids to the SQL statement that produced them:
--   * winbar on every result window (colour badge, SQL summary, time, rows)
--   * extmark range on the source statement (follows edits, detects changes)
--   * sign + eol badge on the statement, highlight while its grid is focused
--   * gd / K in grids, gA in SQL buffers
local config = require('vim-teradata.config')
local util   = require('vim-teradata.util')
local grid   = require('vim-teradata.grid_state')

local M = {}

local ns_range  = vim.api.nvim_create_namespace('vim-teradata-link-range')
local ns_badge  = vim.api.nvim_create_namespace('vim-teradata-link-badge')
local ns_active = vim.api.nvim_create_namespace('vim-teradata-link-active')

local WINBAR = "%{%v:lua.require'vim-teradata.source_link'.winbar()%}"
local PALETTE = { 'DiagnosticInfo', 'DiagnosticOk', 'DiagnosticWarn', 'DiagnosticHint', 'Function', 'Constant' }

--- query id -> link
--- { id, bufnr, mark, badge, superseded, snapshot, n, color, status, rows, tick, cached }
--- status: 'running' | 'ok' | 'error' | 'canceled'
--- cached: 'ok' | 'stale' | 'gone' (valid for `tick`, the source changedtick)
local links = {}
local counter = 0
local active = nil        -- { bufnr, mark } focus highlight
local preview_win = nil
local timers = {}         -- source bufnr -> uv timer (badge refresh debounce)
local global_ready = false

-- ---------------------------------------------------------------------------
-- helpers
-- ---------------------------------------------------------------------------

local function opts()
    return (config.options and config.options.source_link)
        or (config.defaults and config.defaults.source_link) or {}
end

function M.enabled() return opts().enabled ~= false end

function M.winbar_active() return M.enabled() and opts().winbar ~= false end

local function notify(msg, level)
    vim.notify(msg, level or vim.log.levels.INFO, { title = 'Teradata' })
end

local function set_hl()
    for i, target in ipairs(PALETTE) do
        vim.api.nvim_set_hl(0, 'TeradataLink' .. i, { link = target, default = true })
    end
    vim.api.nvim_set_hl(0, 'TeradataLinkActive', { link = 'CursorLine', default = true })
    vim.api.nvim_set_hl(0, 'TeradataLinkStale', { link = 'DiffChange', default = true })
    vim.api.nvim_set_hl(0, 'TeradataLinkMuted', { link = 'Comment', default = true })
end

local function normalize(s)
    s = s:gsub('%s+', ' '):gsub('^ ', ''):gsub(' $', '')
    return (s:gsub('%s*;$', ''))
end

local function before(r1, c1, r2, c2)
    return r1 < r2 or (r1 == r2 and c1 < c2)
end

local function overlaps(a, b)
    return before(a[1], a[2], b[3], b[4]) and before(b[1], b[2], a[3], a[4])
end

local function fmt_int(n)
    local s = tostring(n):reverse():gsub('(%d%d%d)', '%1,'):reverse()
    return (s:gsub('^,', ''))
end

local function rows_text(rows, shown)
    if not rows then return nil end
    if shown and shown < rows then
        return ('%s of %s rows'):format(fmt_int(shown), fmt_int(rows))
    end
    return fmt_int(rows) .. (rows == 1 and ' row' or ' rows')
end

local function esc(s) return (s:gsub('%%', '%%%%')) end

local function truncate(s, w)
    if vim.fn.strdisplaywidth(s) <= w then return s end
    return vim.fn.strcharpart(s, 0, math.max(1, w - 1)) .. '…'
end

local function history_sql_path(id)
    return util.get_history_path('queries_dir_name') .. '/' .. id .. '.sql'
end

local function history_csv_path(id)
    return util.get_history_path('resultsets_dir_name') .. '/' .. id .. '.csv'
end

local function win_for_buf(b)
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_buf(w) == b then return w end
    end
end

local function is_result_buf(b)
    return vim.api.nvim_buf_is_valid(b) and grid.get(b, 'query_id') ~= nil
end

--- @return integer|nil srow, integer|nil scol, integer|nil erow, integer|nil ecol
local function get_range(link)
    if not link or not vim.api.nvim_buf_is_valid(link.bufnr) then return nil end
    local ok, m = pcall(vim.api.nvim_buf_get_extmark_by_id, link.bufnr, ns_range, link.mark, { details = true })
    if not ok or not m or #m == 0 then return nil end
    local d = m[3] or {}
    if d.invalid then return nil end
    return m[1], m[2], d.end_row or m[1], d.end_col or m[2]
end

local function range_text(link)
    local sr, sc, er, ec = get_range(link)
    if not sr then return nil end
    local ok, lines = pcall(vim.api.nvim_buf_get_text, link.bufnr, sr, sc, er, ec, {})
    if not ok then return nil end
    return table.concat(lines, '\n')
end

-- ---------------------------------------------------------------------------
-- state
-- ---------------------------------------------------------------------------

--- 'ok' (source unchanged), 'stale' (edited since the run), 'gone' (buffer
--- wiped or statement deleted), nil (no link: history or derived grid).
function M.state(id)
    local link = links[tostring(id)]
    if not link then return nil end
    if not vim.api.nvim_buf_is_valid(link.bufnr) then return 'gone' end
    local tick = vim.api.nvim_buf_get_changedtick(link.bufnr)
    if link.tick ~= tick then
        link.tick = tick
        local txt = range_text(link)
        if not txt then
            link.cached = 'gone'
        else
            link.cached = (normalize(txt) == link.snapshot) and 'ok' or 'stale'
        end
    end
    return link.cached
end

-- ---------------------------------------------------------------------------
-- badges (sign + eol virt_text on the first line of the statement)
-- ---------------------------------------------------------------------------

local function del_badge(link)
    if link.badge and vim.api.nvim_buf_is_valid(link.bufnr) then
        pcall(vim.api.nvim_buf_del_extmark, link.bufnr, ns_badge, link.badge)
    end
    link.badge = nil
end

function M.render_badge(id)
    local link = links[tostring(id)]
    if not link or link.superseded or opts().badges == false then return end
    if not vim.api.nvim_buf_is_valid(link.bufnr) then return end
    local sr = get_range(link)
    if not sr then return del_badge(link) end

    local st = M.state(link.id)
    local hl = 'TeradataLink' .. link.color
    local parts = { '#' .. link.n }
    if link.status == 'running' then
        parts[#parts + 1] = 'running…'
    elseif link.status == 'error' then
        parts[#parts + 1] = 'error'
    elseif link.status == 'canceled' then
        parts[#parts + 1] = 'canceled'
    elseif link.rows then
        parts[#parts + 1] = rows_text(link.rows)
    end
    if st == 'stale' then parts[#parts + 1] = 'edited' end

    local ext = {
        id = link.badge,
        sign_text = '●',
        sign_hl_group = hl,
        priority = 50,
    }
    if opts().badge_eol ~= false then
        ext.virt_text = { { '● ' .. table.concat(parts, ' · '), st == 'stale' and 'TeradataLinkMuted' or hl } }
        ext.virt_text_pos = 'eol'
        ext.hl_mode = 'combine'
    end
    local ok, mark = pcall(vim.api.nvim_buf_set_extmark, link.bufnr, ns_badge, sr, 0, ext)
    if ok then link.badge = mark end
end

local function refresh_buffer(b)
    if not vim.api.nvim_buf_is_valid(b) then return end
    for id, l in pairs(links) do
        if l.bufnr == b and not l.superseded then M.render_badge(id) end
    end
    pcall(vim.cmd.redrawstatus, { bang = true }) -- winbars of linked grids
end

local function schedule_refresh(b)
    local t = timers[b]
    if not t then
        t = assert(vim.uv.new_timer())
        timers[b] = t
    end
    t:stop()
    t:start(opts().debounce_ms or 200, 0, vim.schedule_wrap(function() refresh_buffer(b) end))
end

-- ---------------------------------------------------------------------------
-- global autocmds
-- ---------------------------------------------------------------------------

local function ensure_global()
    if global_ready then return end
    global_ready = true
    set_hl()
    local grp = vim.api.nvim_create_augroup('VimTeradataLink', { clear = true })
    vim.api.nvim_create_autocmd('ColorScheme', { group = grp, callback = set_hl })
    -- winbar is window-local: a window that stops showing a grid must lose it,
    -- a window that starts showing one (e.g. :sbuffer) must get it.
    vim.api.nvim_create_autocmd('BufWinEnter', {
        group = grp,
        callback = function(ev)
            local win = vim.api.nvim_get_current_win()
            if vim.api.nvim_win_get_buf(win) ~= ev.buf then return end
            if is_result_buf(ev.buf) then
                if opts().winbar ~= false then
                    vim.api.nvim_set_option_value('winbar', WINBAR, { scope = 'local', win = win })
                end
            elseif vim.wo[win].winbar == WINBAR then
                vim.api.nvim_set_option_value('winbar', '', { scope = 'local', win = win })
            end
        end,
    })
end

-- ---------------------------------------------------------------------------
-- registration (called from bteq.run_single_query)
-- ---------------------------------------------------------------------------

--- @param id string query id
--- @param source table { bufnr, srow, scol, erow, ecol } 0-based, end exclusive
--- @param o table|nil { snapshot = string } text the query actually ran with
function M.register(id, source, o)
    if not M.enabled() or not source then return end
    local b = source.bufnr
    if not (b and vim.api.nvim_buf_is_valid(b)) then return end
    ensure_global()

    local last = vim.api.nvim_buf_line_count(b) - 1
    local srow = math.max(0, math.min(source.srow, last))
    local erow = math.max(srow, math.min(source.erow, last))
    local eline = vim.api.nvim_buf_get_lines(b, erow, erow + 1, false)[1] or ''
    local ecol = math.max(0, math.min(source.ecol, #eline))
    local scol = math.max(0, source.scol)
    if srow == erow then scol = math.min(scol, ecol) end

    -- Start mark: right_gravity = true (default), so text typed right before
    -- the statement stays outside. End mark: end_right_gravity = true, so text
    -- appended at the end of the statement counts as an edit.
    -- invalidate = true: deleting the whole statement invalidates the link.
    local ok, mark = pcall(vim.api.nvim_buf_set_extmark, b, ns_range, srow, scol, {
        end_row = erow,
        end_col = ecol,
        end_right_gravity = true,
        invalidate = true,
    })
    if not ok then return end

    -- A new run of the same text takes the badge over.
    local new_r = { srow, scol, erow, ecol }
    for _, l in pairs(links) do
        if l.bufnr == b and not l.superseded then
            local sr, sc, er, ec = get_range(l)
            if sr and overlaps(new_r, { sr, sc, er, ec }) then
                del_badge(l)
                l.superseded = true
            end
        end
    end

    counter = counter + 1
    local size = math.min(math.max(1, opts().palette_size or #PALETTE), #PALETTE)
    local link = {
        id = tostring(id),
        bufnr = b,
        mark = mark,
        n = counter,
        color = ((counter - 1) % size) + 1,
        status = 'running',
    }
    links[link.id] = link
    link.snapshot = (o and o.snapshot) or normalize(range_text(link) or '')
    link.tick = nil -- force a state computation
    M.render_badge(link.id)
    M.attach_sql(b)
end

--- Re-run of `prev_id`: anchor the new query on the same statement. The
--- snapshot is inherited because a re-run replays the OLD sql text.
function M.register_from(id, prev_id)
    local prev = links[tostring(prev_id)]
    if not prev then return end
    local sr, sc, er, ec = get_range(prev)
    if not sr then return end
    M.register(id, { bufnr = prev.bufnr, srow = sr, scol = sc, erow = er, ecol = ec },
        { snapshot = prev.snapshot })
end

--- Called when the BTEQ job of `id` finishes (any outcome).
function M.on_finished(id, status, rows)
    local link = links[tostring(id)]
    if not link then return end
    link.status = status
    link.rows = rows
    M.render_badge(link.id)
end

-- ---------------------------------------------------------------------------
-- focus highlight
-- ---------------------------------------------------------------------------

local function hl_range(link, group)
    local sr, sc, er, ec = get_range(link)
    if not sr then return nil end
    local ok, mark = pcall(vim.api.nvim_buf_set_extmark, link.bufnr, ns_active, sr, sc, {
        end_row = er, end_col = ec, hl_group = group, hl_eol = true, priority = 60,
    })
    return ok and mark or nil
end

function M.clear_active()
    if active and vim.api.nvim_buf_is_valid(active.bufnr) then
        pcall(vim.api.nvim_buf_del_extmark, active.bufnr, ns_active, active.mark)
    end
    active = nil
end

function M.highlight(id)
    M.clear_active()
    if opts().highlight_on_focus == false then return end
    local link = links[tostring(id)]
    if not link or not win_for_buf(link.bufnr) then return end
    local st = M.state(link.id)
    if st == 'gone' then return end
    local mark = hl_range(link, st == 'stale' and 'TeradataLinkStale' or 'TeradataLinkActive')
    if mark then active = { bufnr = link.bufnr, mark = mark } end
end

function M.flash(id)
    local link = links[tostring(id)]
    if not link then return end
    local mark = hl_range(link, 'TeradataLinkActive')
    if mark then
        vim.defer_fn(function()
            pcall(vim.api.nvim_buf_del_extmark, link.bufnr, ns_active, mark)
        end, 600)
    end
end

-- ---------------------------------------------------------------------------
-- winbar
-- ---------------------------------------------------------------------------

local function sql_summary(id, link)
    local text
    if link and M.state(id) ~= 'gone' then text = range_text(link) end
    if not text then
        local path = history_sql_path(id)
        if vim.fn.filereadable(path) == 1 then
            text = table.concat(vim.fn.readfile(path, '', 50), '\n')
        end
    end
    if not text then return '' end
    local kept = {}
    for line in (text .. '\n'):gmatch('(.-)\n') do
        local t = line:gsub('^%s+', '')
        if t ~= '' and not t:match('^%-%-') and not t:match('^/%*') and not t:match('^%*') then
            kept[#kept + 1] = t
        end
    end
    return normalize(table.concat(kept, ' '))
end

function M.winbar()
    local win = vim.g.statusline_winid or vim.api.nvim_get_current_win()
    if not vim.api.nvim_win_is_valid(win) then return '' end
    local b = vim.api.nvim_win_get_buf(win)
    local id = grid.get(b, 'query_id')
    if not id then return '' end
    id = tostring(id)
    local link = links[id]
    local st = M.state(id)
    local o = opts()

    local segs = {}
    if link then
        segs[#segs + 1] = ('%%#TeradataLink%d#● #%d%%*'):format(link.color, link.n)
    else
        segs[#segs + 1] = '%#TeradataLinkMuted#○ history%*'
    end

    local sql = '%<' .. esc(truncate(sql_summary(id, link), o.max_sql_width or 60))
    if st == 'stale' then
        sql = sql .. ' %#TeradataLinkMuted#(edited)%*'
    elseif st == 'gone' then
        sql = sql .. ' %#TeradataLinkMuted#(source closed)%*'
    end
    segs[#segs + 1] = sql

    local hh, mm = id:match('^%d%d%d%d%d%d%d%d(%d%d)(%d%d)')
    if hh then segs[#segs + 1] = hh .. ':' .. mm end

    if not grid.get(b, 'is_explain_or_show') then
        local shown = #(grid.get(b, 'all_data') or {})
        local found = grid.get(b, 'rows_found')
        local rt = rows_text(found or shown, found and shown or nil)
        if rt then segs[#segs + 1] = rt end
    end

    local cursor_seg = grid.get(b, 'winbar_cursor')
    if cursor_seg and cursor_seg ~= '' then
        segs[#segs + 1] = cursor_seg
    end

    local km = o.keymaps or {}
    local hints = {}
    if km.goto_source and km.goto_source ~= '' then hints[#hints + 1] = '<' .. km.goto_source .. '> source' end
    if km.preview and km.preview ~= '' then hints[#hints + 1] = '<' .. km.preview .. '> SQL' end
    local right = #hints > 0 and ('%=%#TeradataLinkMuted#' .. esc(table.concat(hints, '  ')) .. '%*') or ''

    return ' ' .. table.concat(segs, '  │  ') .. right
end

-- ---------------------------------------------------------------------------
-- navigation
-- ---------------------------------------------------------------------------

function M.goto_source(id)
    id = tostring(id)
    local link = links[id]
    local sr, sc = get_range(link)
    if sr then
        local w = win_for_buf(link.bufnr)
        if w then
            vim.api.nvim_set_current_win(w)
        else
            vim.cmd('aboveleft split')
            vim.api.nvim_win_set_buf(0, link.bufnr)
        end
        vim.api.nvim_win_set_cursor(0, { sr + 1, sc })
        vim.cmd('normal! zv')
        M.flash(id)
        if M.state(id) == 'stale' then
            notify('This statement was edited after the result was produced.', vim.log.levels.WARN)
        end
        return
    end
    local path = history_sql_path(id)
    if vim.fn.filereadable(path) == 0 then
        return notify('No source SQL found for this result.', vim.log.levels.WARN)
    end
    vim.cmd('aboveleft split ' .. vim.fn.fnameescape(path))
    if link then notify('The source buffer is gone; opened the SQL saved in history.') end
end

local function links_at_cursor(b)
    local cur = vim.api.nvim_win_get_cursor(0)
    local r, c = cur[1] - 1, cur[2]
    local found = {}
    for _, l in pairs(links) do
        if l.bufnr == b then
            local sr, sc, er, ec = get_range(l)
            if sr and (r == sr or (not before(r, c, sr, sc) and not before(er, ec, r, c))) then
                found[#found + 1] = l
            end
        end
    end
    table.sort(found, function(a, z) return a.n > z.n end)
    return found
end

function M.goto_result()
    local cands = links_at_cursor(vim.api.nvim_get_current_buf())
    if #cands == 0 then
        return notify('No result for the statement under the cursor.', vim.log.levels.WARN)
    end
    local bteq = require('vim-teradata.bteq')
    for _, l in ipairs(cands) do
        local w = bteq.find_result_win(l.id)
        if w then return vim.api.nvim_set_current_win(w) end
    end
    for _, l in ipairs(cands) do
        local csv = history_csv_path(l.id)
        if l.status ~= 'running' and vim.fn.filereadable(csv) == 1 and vim.fn.getfsize(csv) > 0 then
            return require('vim-teradata.ui').display_output(csv, l.id)
        end
    end
    if cands[1].status == 'running' then
        notify('The query is still running.')
    else
        notify('The result of this statement is no longer available.', vim.log.levels.WARN)
    end
end

-- ---------------------------------------------------------------------------
-- preview float
-- ---------------------------------------------------------------------------

local function close_preview()
    if preview_win and vim.api.nvim_win_is_valid(preview_win) then
        pcall(vim.api.nvim_win_close, preview_win, true)
    end
    preview_win = nil
    pcall(vim.api.nvim_del_augroup_by_name, 'VimTeradataLinkPreview')
end

function M.preview(id)
    id = tostring(id)
    if preview_win and vim.api.nvim_win_is_valid(preview_win) then
        return vim.api.nvim_set_current_win(preview_win) -- second press focuses, like LSP hover
    end
    local path = history_sql_path(id)
    local lines
    if vim.fn.filereadable(path) == 1 then
        lines = vim.fn.readfile(path)
    else
        local txt = range_text(links[id])
        lines = txt and vim.split(txt, '\n') or nil
    end
    if not lines or #lines == 0 then
        return notify('No SQL found for this result.', vim.log.levels.WARN)
    end

    local o = opts()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.bo[buf].bufhidden = 'wipe'
    pcall(vim.treesitter.start, buf, 'teradata') -- no filetype: avoids ftplugin side effects

    local maxw = 0
    for _, l in ipairs(lines) do maxw = math.max(maxw, vim.fn.strdisplaywidth(l)) end
    local width = math.max(20, math.min(o.preview_max_width or 100, maxw, vim.o.columns - 4))
    local height = math.max(1, math.min(#lines, o.preview_max_height or 15, vim.o.lines - 4))

    local link = links[id]
    local footer = (link and ('#' .. link.n) or 'history')
    if M.state(id) == 'stale' then footer = footer .. ' · source edited since' end

    local src = vim.api.nvim_get_current_buf()
    preview_win = vim.api.nvim_open_win(buf, false, {
        relative = 'cursor', row = 1, col = 0, width = width, height = height,
        style = 'minimal', border = 'rounded',
        title = ' SQL ', title_pos = 'left',
        footer = ' ' .. footer .. ' ', footer_pos = 'right',
    })

    local grp = vim.api.nvim_create_augroup('VimTeradataLinkPreview', { clear = true })
    vim.api.nvim_create_autocmd({ 'CursorMoved', 'BufLeave' }, {
        group = grp, buffer = src,
        callback = function()
            vim.schedule(function()
                if preview_win and vim.api.nvim_get_current_win() ~= preview_win then close_preview() end
            end)
        end,
    })
    vim.api.nvim_create_autocmd('BufLeave', {
        group = grp, buffer = buf,
        callback = function() vim.schedule(close_preview) end,
    })
    for _, key in ipairs({ 'q', '<Esc>' }) do
        vim.keymap.set('n', key, close_preview, { buffer = buf, silent = true, nowait = true })
    end
end

-- ---------------------------------------------------------------------------
-- buffer attachment
-- ---------------------------------------------------------------------------

--- Called by ui.display_output for every result grid; current window shows bufnr.
function M.attach_result(bufnr, id)
    if not M.enabled() then return end
    ensure_global()
    id = tostring(id)
    local o = opts()
    local win = vim.api.nvim_get_current_win()
    if o.winbar ~= false and vim.api.nvim_win_get_buf(win) == bufnr then
        vim.api.nvim_set_option_value('winbar', WINBAR, { scope = 'local', win = win })
    end

    local km = o.keymaps or {}
    local mo = { buffer = bufnr, silent = true, nowait = true }
    if km.goto_source and km.goto_source ~= '' then
        vim.keymap.set('n', km.goto_source, function() M.goto_source(id) end,
            vim.tbl_extend('force', mo, { desc = 'Teradata: jump to the SQL of this result' }))
    end
    if km.preview and km.preview ~= '' then
        vim.keymap.set('n', km.preview, function() M.preview(id) end,
            vim.tbl_extend('force', mo, { desc = 'Teradata: show the SQL of this result' }))
    end
    vim.api.nvim_buf_create_user_command(bufnr, 'TDSource', function() M.goto_source(id) end,
        { desc = 'Teradata: jump to the SQL of this result' })

    vim.api.nvim_create_autocmd({ 'BufEnter', 'WinEnter' }, {
        buffer = bufnr, callback = function() M.highlight(id) end,
    })
    vim.api.nvim_create_autocmd({ 'BufLeave', 'WinLeave', 'BufWipeout' }, {
        buffer = bufnr, callback = function() M.clear_active() end,
    })
    M.highlight(id)
end

--- Called on the first registration from a SQL buffer (idempotent).
function M.attach_sql(b)
    if vim.b[b].teradata_link_attached then return end
    vim.b[b].teradata_link_attached = true
    local key = (opts().keymaps or {}).goto_result
    if key and key ~= '' then
        vim.keymap.set('n', key, M.goto_result,
            { buffer = b, silent = true, desc = 'Teradata: go to the result of this statement' })
    end
    pcall(vim.api.nvim_buf_create_user_command, b, 'TDAnswer', M.goto_result,
        { desc = 'Teradata: go to the result of this statement' })
    vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI' }, {
        buffer = b, callback = function() schedule_refresh(b) end,
    })
    vim.api.nvim_create_autocmd('BufWipeout', {
        buffer = b, once = true,
        callback = function()
            local t = timers[b]
            if t then
                t:stop()
                if not t:is_closing() then t:close() end
                timers[b] = nil
            end
            for _, l in pairs(links) do
                if l.bufnr == b then l.badge = nil end
            end
        end,
    })
end

-- test helpers
M._links = function() return links end
M._range = function(id) return get_range(links[tostring(id)]) end
M._reset = function()
    for _, l in pairs(links) do del_badge(l) end
    links, counter = {}, 0
    M.clear_active()
    close_preview()
end

return M
