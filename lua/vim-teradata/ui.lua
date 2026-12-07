local config = require('vim-teradata.config')
local util = require('vim-teradata.util')
local bookmark = require('vim-teradata.bookmark')
local explain = require('vim-teradata.explain')
local grid = require('vim-teradata.grid_state')
local debounce = require('vim-teradata.debounce')

local M = {}

--- Helper to run a periodic timer associated with a buffer.
local function start_buf_timer(bufnr, interval_ms, fn)
    local timer = assert(vim.uv.new_timer())
    local function stop()
        if not timer:is_closing() then
            timer:stop()
            timer:close()
        end
    end
    timer:start(interval_ms, interval_ms, vim.schedule_wrap(function()
        if not vim.api.nvim_buf_is_valid(bufnr) then return stop() end
        fn()
    end))
    vim.api.nvim_create_autocmd({ 'BufWipeout', 'BufDelete', 'BufHidden' }, {
        group = vim.api.nvim_create_augroup('VimTeradata', { clear = false }),
        buffer = bufnr,
        once = true,
        callback = stop,
    })
end

local function has_running_jobs()
    for _, j in ipairs(util.jobs_all()) do
        if j.status == 'running' then return true end
    end
    return false
end

--- Opens a named scratch split. If one with that name is already visible it is
--- replaced in its own window (no stacked splits); the buffer is always fresh, so
--- callers can safely (re)bind keymaps/autocmds that close over their local state.
---@param name string
---@param height integer|nil
---@return integer bufnr
function M.open_scratch(name, height)
    local pat = '^' .. vim.fn.escape(name, '\\.*~[]$^') .. '$'
    local existing = vim.fn.bufnr(pat)
    local win = existing ~= -1 and vim.fn.bufwinid(existing) or -1

    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = 'nofile'
    vim.bo[buf].bufhidden = 'wipe'
    vim.bo[buf].swapfile = false

    if win ~= -1 then
        vim.api.nvim_set_current_win(win)
    else
        vim.cmd(('belowright %dsplit'):format(height or 10))
    end
    vim.api.nvim_win_set_buf(0, buf)
    if existing ~= -1 and vim.api.nvim_buf_is_valid(existing) then
        vim.api.nvim_buf_delete(existing, { force = true })
    end
    pcall(vim.api.nvim_buf_set_name, buf, name)
    return buf
end

--- Binds "re-run the latest query" in a result buffer.
--- When the buffer holds the result of the LATEST query the fresh grid replaces
--- it in this very window; for any older result the new grid opens in its own
--- split, so browsing history is never destructive.
--- @param bufnr integer
--- @param result_id string id of the query that produced this buffer
local function bind_rerun_map(bufnr, result_id)
    local key = (config.options.rerun_keymaps or {}).result
    if not key or key == '' then return end
    vim.keymap.set('n', key, function()
        if require('vim-teradata.edit').is_editing(bufnr) then
            return vim.notify('Save or cancel your edits before re-running.',
                vim.log.levels.WARN, { title = 'Teradata' })
        end
        local bteq = require('vim-teradata.bteq')
        local reuse_win = nil
        if bteq.is_latest_query(result_id) then
            reuse_win = vim.api.nvim_get_current_win()
        end
        bteq.rerun_latest({ reuse_win = reuse_win })
    end, {
        buffer = bufnr,
        silent = true,
        nowait = true,
        desc = 'Teradata: re-run latest query',
    })
end

--- Post-processes and displays a query result file in a custom interactive buffer.
--- @param file_path string Path to the result file.
--- @param query_id string|nil Optional query ID for buffer naming.
--- @param opts table|nil { reuse_win = integer } replace the result buffer
---             already shown in that window instead of opening a new split.
function M.display_output(file_path, query_id, opts)
    opts = opts or {}
    local header, data, lines = util.parse_result_file(file_path, opts)
    if #lines == 0 then
        vim.notify('Query returned no lines.', vim.log.levels.INFO, { title = 'Teradata' })
        return
    end
    local tpt_view = opts.source == 'tpt'

    local buffer_name = (tpt_view and 'Teradata Export' or 'Teradata Result')
        .. (query_id and ' - ' .. query_id or '')
    local reuse_win = opts and opts.reuse_win or nil
    if reuse_win and vim.api.nvim_win_is_valid(reuse_win) then
        -- Same query as the one already on screen: swap the grid in place instead
        -- of stacking another split. The outgoing buffer is bufhidden=wipe, so it
        -- and its edit state are discarded by :enew.
        vim.api.nvim_set_current_win(reuse_win)
        vim.cmd.enew()
        pcall(vim.api.nvim_buf_set_name, 0, buffer_name)
    else
        vim.cmd.set('splitbelow')
        vim.cmd.split(buffer_name)
    end
    vim.bo.buftype = 'nofile'
    vim.bo.bufhidden = 'wipe'
    vim.bo.swapfile = false
    vim.opt_local.wrap = false
    local bufnr = vim.api.nvim_get_current_buf()

    -- History files are named <id>.csv, so the id is recoverable even when
    -- display_output is called without one (e.g. from the history browser).
    local result_id = vim.fn.fnamemodify(file_path, ':t:r')
    grid.set(bufnr, 'query_id', result_id)
    bind_rerun_map(bufnr, result_id)
    require('vim-teradata.source_link').attach_result(bufnr, result_id)

    grid.set(bufnr, 'all_data', vim.deepcopy(data))
    grid.set(bufnr, 'all_header', vim.deepcopy(header))
    grid.set(bufnr, 'displayed_data', vim.deepcopy(data))
    grid.set(bufnr, 'displayed_header', vim.deepcopy(header))
    grid.set(bufnr, 'removed_columns', {})
    grid.set(bufnr, 'sort_spec', {})

    do
        local row_ids, col_ids = {}, {}
        for i = 1, #data do row_ids[i] = i end
        for i = 1, #header do col_ids[i] = i end
        grid.set(bufnr, 'displayed_ids', row_ids)
        grid.set(bufnr, 'displayed_col_ids', col_ids)
    end

    local query_path = util.get_history_path('queries_dir_name') ..
        '/' .. vim.fn.fnamemodify(file_path, ":t:r") .. '.sql'
    local original_query = table.concat(vim.fn.readfile(query_path), "\n")

    vim.api.nvim_buf_create_user_command(bufnr, 'TDCalc', function(cmd_opts)
        local cur_vcol = vim.fn.virtcol('.')
        local vc1, vc2 = cur_vcol, cur_vcol
        if cmd_opts.range == 2
            and cmd_opts.line1 == vim.fn.line("'<")
            and cmd_opts.line2 == vim.fn.line("'>") then
            local vm = vim.fn.visualmode()
            if vm == 'v' or vm == '\22' then
                local mc1, mc2 = vim.fn.virtcol("'<"), vim.fn.virtcol("'>")
                if mc1 > 0 and mc2 > 0 and mc2 < 2147483647 then
                    vc1, vc2 = mc1, mc2
                end
            end
        end
        require('vim-teradata.virtual').calc_selection(bufnr, cmd_opts.line1, cmd_opts.line2, vc1, vc2)
    end, { range = true, desc = 'Teradata: quick calc on selection or range' })

    vim.api.nvim_buf_create_user_command(bufnr, 'TDCol', function(cmd_opts)
        local virt = require('vim-teradata.virtual')
        if cmd_opts.bang then
            virt.remove_column(bufnr, cmd_opts.args)
        elseif cmd_opts.args == '' then
            virt.prompt_add_column(bufnr)
        else
            virt.add_column(bufnr, cmd_opts.args, nil)
        end
    end, {
        bang = true,
        nargs = '*',
        complete = function(arg_lead, cmd_line)
            local is_bang = cmd_line:match('^%s*TDCol!') ~= nil
            return require('vim-teradata.virtual').complete(bufnr, arg_lead, is_bang)
        end,
        desc = 'Teradata: add or remove (!) a virtual column',
    })

    vim.api.nvim_buf_create_user_command(bufnr, 'TDColEdit', function(cmd_opts)
        require('vim-teradata.virtual').edit_column(bufnr, cmd_opts.args, nil)
    end, {
        nargs = '?',
        complete = function(arg_lead)
            return require('vim-teradata.virtual').complete(bufnr, arg_lead, true)
        end,
        desc = 'Teradata: edit a virtual column expression',
    })

    vim.api.nvim_buf_create_user_command(bufnr, 'TDCols', function()
        require('vim-teradata.virtual').show_columns(bufnr)
    end, { nargs = 0, desc = 'Teradata: list virtual columns' })

    vim.api.nvim_buf_create_user_command(bufnr, 'TDColPush', function()
        require('vim-teradata.virtual').push_columns(bufnr)
    end, { nargs = 0, desc = 'Teradata: push virtual columns to Teradata' })

    vim.api.nvim_buf_create_user_command(bufnr, 'TDMaterialize', function(cmd_opts)
        local virt = require('vim-teradata.virtual')
        if cmd_opts.bang then
            virt.unmaterialize(bufnr)
        else
            virt.materialize(bufnr, cmd_opts.args)
        end
    end, { bang = true, nargs = '?', desc = 'Teradata: materialize or drop (!) volatile table' })

    vim.api.nvim_buf_create_user_command(bufnr, 'TDVQuery', function()
        require('vim-teradata.virtual').vquery(bufnr)
    end, { nargs = 0, desc = 'Teradata: query materialized volatile table in session buffer' })

    vim.api.nvim_buf_create_user_command(bufnr, 'TDEditTarget', function(cmd_opts)
        require('vim-teradata.virtual').set_edit_target(bufnr, cmd_opts.args)
    end, {
        nargs = '?',
        complete = function() return { 'table', 'volatile' } end,
        desc = 'Teradata: set or toggle edit target (table | volatile)',
    })

    if original_query then
        explain.process_results(bufnr, original_query, lines)
        local lower = original_query:lower():gsub("^%s*", "")
        if lower:match("^explain") or lower:match("^show") then
            grid.set(bufnr, 'is_explain_or_show', true)
            if lower:match("^explain") then
                local help_line = " <Folds: za / zR / zM>   High-cost steps in red"
                vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "", help_line })
            end
            vim.bo[bufnr].modifiable = false
            return
        end
    end

    local vcfg = config.ensure().virtual or {}
    grid.set(bufnr, 'virtual_footer_mode', vcfg.footer_default or 'off')
    grid.set(bufnr, 'original_query', original_query)
    local qc_init = require('vim-teradata.bteq').query_context(result_id)
    if qc_init then
        grid.set(bufnr, 'rows_found', qc_init.rows_found)
        grid.set(bufnr, 'retlimit_applied', qc_init.retlimit_applied)
    end

    local export_key = (config.ensure().export or {}).keymap
    local export_bound = false
    if not tpt_view and opts.editable ~= false and config.options.export.enabled
        and type(export_key) == 'string' and export_key ~= '' then
        export_bound = true
        vim.keymap.set('n', export_key, function()
            if require('vim-teradata.edit').is_editing(bufnr) then
                return vim.notify('Save or cancel your edits before exporting.',
                    vim.log.levels.WARN, { title = 'Teradata' })
            end
            require('vim-teradata.export').run(result_id)
        end, { buffer = bufnr, silent = true, nowait = true, desc = 'Teradata: full export via TPT' })
    end
    local hint_suffix
    if export_bound then
        local qc = require('vim-teradata.bteq').query_context(result_id)
        if qc and qc.rows_found and qc.rows_found > #data then
            hint_suffix = ('  <%s> Full export'):format(export_key)
        end
    end

    local function get_column_from_cursor()
        local col = vim.fn.virtcol('.') - 1
        local widths = grid.get(bufnr, 'column_widths')
        if not widths then return nil end
        local current_pos = 0
        local visual_separator = ' | '
        for i, width in ipairs(widths) do
            if col >= current_pos and col < current_pos + width then
                return i
            end
            current_pos = current_pos + width + #visual_separator
        end
        return nil
    end

    local function update_winbar()
        if not vim.api.nvim_buf_is_valid(bufnr) then return end
        local win = vim.fn.bufwinid(bufnr)
        if win == -1 or not vim.api.nvim_win_is_valid(win) then return end
        local sl = require('vim-teradata.source_link')
        local rendered_header = grid.get(bufnr, 'rendered_header')
            or grid.get(bufnr, 'displayed_header') or {}
        local displayed_data  = grid.get(bufnr, 'displayed_data') or {}
        if #rendered_header == 0 then
            grid.set(bufnr, 'winbar_cursor', nil)
            if not sl.winbar_active() then
                vim.wo[win].winbar = ''
            else
                pcall(vim.cmd.redrawstatus)
            end
            return
        end
        local col_idx  = get_column_from_cursor()
        local col_part = col_idx
            and string.format('Col %d/%d: %s', col_idx, #rendered_header, (rendered_header[col_idx] or ''):gsub('%%', '%%%%'))
            or string.format('%d cols', #rendered_header)
        local lnum     = vim.api.nvim_win_get_cursor(win)[1]
        local row_idx  = lnum - 2
        local row_info = (row_idx >= 1 and row_idx <= #displayed_data)
            and string.format('Row %d/%d', row_idx, #displayed_data)
            or string.format('%d rows', #displayed_data)
        if sl.winbar_active() then
            grid.set(bufnr, 'winbar_cursor', string.format(
                '%%#Title#%s%%* %%#TeradataLinkMuted#(%s)%%*',
                col_part, row_info
            ))
            pcall(vim.cmd.redrawstatus)
        else
            vim.wo[win].winbar = string.format(
                '%%#Title# %s %%#Comment# (%s)',
                col_part, row_info
            )
        end
    end

    local function jump_to_column(target_col)
        local widths = grid.get(bufnr, 'column_widths')
        if not widths or #widths == 0 then return end
        target_col = math.max(1, math.min(#widths, target_col))
        local virt_col = 1
        local sep_len = 3 -- #' | '
        for i = 1, target_col - 1 do
            virt_col = virt_col + widths[i] + sep_len
        end
        vim.cmd('normal! ' .. virt_col .. '|')
        update_winbar()
    end

    local function step_column(delta)
        local widths = grid.get(bufnr, 'column_widths')
        if not widths or #widths == 0 then return end
        local cur = get_column_from_cursor() or 1
        local count = vim.v.count1
        jump_to_column(cur + delta * count)
    end

    local function populate_buffer()
        vim.bo[bufnr].modifiable = true
        local displayed_header  = grid.get(bufnr, 'displayed_header') or {}
        local displayed_data    = grid.get(bufnr, 'displayed_data') or {}
        local displayed_col_ids = grid.get(bufnr, 'displayed_col_ids') or {}
        local sort_spec         = grid.get(bufnr, 'sort_spec') or {}

        if #displayed_header == 0 then
            grid.set(bufnr, 'rendered_header', {})
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "All columns removed. Press <BS> to restore." })
            vim.bo[bufnr].modifiable = false
            update_winbar()
            return
        end

        local sort_by_col_id = {}
        for level, spec in ipairs(sort_spec) do
            sort_by_col_id[spec.col_id] = { level = level, ascending = spec.ascending }
        end

        local rendered_header = {}
        for i = 1, #displayed_header do
            local base_h = displayed_header[i] or ''
            local col_id = displayed_col_ids[i]
            local s_info = col_id and sort_by_col_id[col_id]
            if s_info then
                local arrow = s_info.ascending and '▲' or '▼'
                rendered_header[i] = string.format('%s %s%d', base_h, arrow, s_info.level)
            else
                rendered_header[i] = base_h
            end
        end
        grid.set(bufnr, 'rendered_header', rendered_header)

        local col_widths = {}
        for i = 1, #rendered_header do
            local max_width = vim.fn.strdisplaywidth(rendered_header[i] or '')
            for _, row in ipairs(displayed_data) do
                if row[i] then
                    local cell_width = vim.fn.strdisplaywidth(row[i])
                    if cell_width > max_width then
                        max_width = cell_width
                    end
                end
            end
            table.insert(col_widths, max_width)
        end
        grid.set(bufnr, 'column_widths', col_widths)

        local buffer_lines = {}
        local visual_separator = ' | '

        local header_parts = {}
        for i, h in ipairs(rendered_header) do
            table.insert(header_parts, util.formatString(h or '', col_widths[i]))
        end
        table.insert(buffer_lines, table.concat(header_parts, visual_separator))

        local separator_parts = {}
        for _, w in ipairs(col_widths) do
            table.insert(separator_parts, string.rep('-', w))
        end
        table.insert(buffer_lines, table.concat(separator_parts, '-+-'))

        for _, row in ipairs(displayed_data) do
            local row_parts = {}
            for i, cell in ipairs(row) do
                table.insert(row_parts, util.formatString(cell or '', col_widths[i]))
            end
            table.insert(buffer_lines, table.concat(row_parts, visual_separator))
        end

        local ns_id = vim.api.nvim_create_namespace("HelperBuffer")
        local vkeys = ((config.options.virtual or {}).keymaps or {})
        local totals_hint = (type(vkeys.footer_next) == 'string' and vkeys.footer_next ~= '')
            and ('  <%s> Totals'):format(vkeys.footer_next) or ''
        local col_hint = (type(vkeys.add_column) == 'string' and vkeys.add_column ~= '')
            and ('  <%s> ƒ Column'):format(vkeys.add_column) or ''
        local vt = grid.get(bufnr, 'virtual_materialized')
        local vt_hint = (vt and vt.name) and ('  [VT: %s]'):format(vt.name) or ''
        local extmark = '<Tab/S-Tab> Next/Prev Col  <Enter> Filter  <-> Remove Col  <BS> Restore Col  <u> Unfilter  <Up/Down> Sort  <r> Unsort' ..
            totals_hint .. col_hint .. (hint_suffix or '') .. vt_hint
        table.insert(buffer_lines, '')
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, buffer_lines)
        vim.api.nvim_buf_clear_namespace(bufnr, ns_id, 0, -1)
        local mark = { virt_text = { { extmark, "Comment" } }, virt_text_pos = "eol" }
        if tpt_view then
            local shown = #(grid.get(bufnr, 'all_data') or {})
            local total = opts.rows_total or shown
            mark.virt_lines = { { { ('TPT export — first %s of %s rows, read-only. Filters/sort apply to these rows only. Full file: %s')
                :format(shown, total, file_path), 'WarningMsg' } } }
        end
        vim.api.nvim_buf_set_extmark(bufnr, ns_id, #buffer_lines - 1, 0, mark)

        pcall(function() require('vim-teradata.edit').decorate(bufnr) end)
        pcall(function() require('vim-teradata.virtual').render_footer(bufnr) end)
        update_winbar()

        vim.bo[bufnr].modifiable = false
    end

    local function compare_cells(val_a, val_b, ascending)
        val_a = val_a or ""
        val_b = val_b or ""
        if val_a == val_b then return nil end

        local num_a = tonumber(val_a)
        local num_b = tonumber(val_b)
        if num_a and num_b and num_a ~= num_b then
            if ascending then
                return num_a < num_b
            else
                return num_a > num_b
            end
        end

        if ascending then
            return val_a < val_b
        else
            return val_a > val_b
        end
    end

    local function apply_sort()
        local displayed_data = grid.get(bufnr, 'displayed_data') or {}
        local displayed_ids  = grid.get(bufnr, 'displayed_ids') or {}
        local col_ids        = grid.get(bufnr, 'displayed_col_ids') or {}
        local sort_spec      = grid.get(bufnr, 'sort_spec') or {}

        local col_id_to_idx = {}
        for idx, cid in ipairs(col_ids) do
            col_id_to_idx[cid] = idx
        end

        local perm = {}
        for i = 1, #displayed_data do perm[i] = i end
        table.sort(perm, function(ia, ib)
            if ia == ib then return false end
            for _, spec in ipairs(sort_spec) do
                local col_idx = col_id_to_idx[spec.col_id]
                if col_idx then
                    local cmp = compare_cells(
                        displayed_data[ia][col_idx],
                        displayed_data[ib][col_idx],
                        spec.ascending
                    )
                    if cmp ~= nil then return cmp end
                end
            end
            local id_a = displayed_ids[ia] or ia
            local id_b = displayed_ids[ib] or ib
            return id_a < id_b
        end)

        local sorted_data, sorted_ids = {}, {}
        for i, p in ipairs(perm) do
            sorted_data[i] = displayed_data[p]
            sorted_ids[i]  = displayed_ids[p]
        end
        grid.set(bufnr, 'displayed_data', sorted_data)
        grid.set(bufnr, 'displayed_ids', sorted_ids)
    end

    local function bind_grid_maps()
        vim.keymap.set('n', '<cr>', function()
            local lnum = vim.fn.line('.')
            if lnum <= 2 then return end
            local col_idx = get_column_from_cursor()
            if not col_idx then return end
            local displayed_data = grid.get(bufnr, 'displayed_data') or {}
            local row_idx = lnum - 2
            if not displayed_data[row_idx] then return end
            local filter_value = displayed_data[row_idx][col_idx]
            local displayed_ids = grid.get(bufnr, 'displayed_ids') or {}
            local new_displayed_data, new_displayed_ids = {}, {}
            for i, row in ipairs(displayed_data) do
                if row[col_idx] and row[col_idx] == filter_value then
                    table.insert(new_displayed_data, row)
                    table.insert(new_displayed_ids, displayed_ids[i])
                end
            end
            grid.set(bufnr, 'displayed_data', new_displayed_data)
            grid.set(bufnr, 'displayed_ids', new_displayed_ids)
            populate_buffer()
        end, { buffer = bufnr, silent = true, nowait = true, desc = 'Teradata: filter by cell value' })

        vim.keymap.set('n', '-', function()
            local col_idx_to_remove = get_column_from_cursor()
            if not col_idx_to_remove then return end
            local displayed_header    = grid.get(bufnr, 'displayed_header') or {}
            local displayed_data      = grid.get(bufnr, 'displayed_data') or {}
            local removed_columns     = grid.get(bufnr, 'removed_columns') or {}
            local col_ids             = grid.get(bufnr, 'displayed_col_ids') or {}
            local sort_spec           = grid.get(bufnr, 'sort_spec') or {}

            local removed_col_id      = table.remove(col_ids, col_idx_to_remove)
            local removed_header      = table.remove(displayed_header, col_idx_to_remove)
            local removed_column_data = {}
            for _, row in ipairs(displayed_data) do
                table.insert(removed_column_data, table.remove(row, col_idx_to_remove))
            end
            table.insert(removed_columns, {
                index = col_idx_to_remove,
                col_id = removed_col_id,
                header = removed_header,
                data = removed_column_data
            })

            local new_sort_spec, removed_from_sort = {}, false
            for _, spec in ipairs(sort_spec) do
                if spec.col_id == removed_col_id then
                    removed_from_sort = true
                else
                    table.insert(new_sort_spec, spec)
                end
            end

            grid.set(bufnr, 'displayed_header', displayed_header)
            grid.set(bufnr, 'displayed_data', displayed_data)
            grid.set(bufnr, 'displayed_col_ids', col_ids)
            grid.set(bufnr, 'removed_columns', removed_columns)
            if removed_from_sort then
                grid.set(bufnr, 'sort_spec', new_sort_spec)
                apply_sort()
            end
            populate_buffer()
        end, { buffer = bufnr, silent = true, nowait = true, desc = 'Teradata: remove column' })

        vim.keymap.set('n', '<bs>', function()
            local removed_columns = grid.get(bufnr, 'removed_columns') or {}
            if #removed_columns == 0 then
                return vim.notify("No columns to restore.", vim.log.levels.WARN)
            end
            local col_to_restore   = table.remove(removed_columns)
            local displayed_header = grid.get(bufnr, 'displayed_header') or {}
            local displayed_data   = grid.get(bufnr, 'displayed_data') or {}
            local displayed_ids    = grid.get(bufnr, 'displayed_ids') or {}
            local all_data         = grid.get(bufnr, 'all_data') or {}
            local vvals            = grid.get(bufnr, 'virtual_values') or {}
            local col_ids          = grid.get(bufnr, 'displayed_col_ids') or {}

            table.insert(displayed_header, col_to_restore.index, col_to_restore.header)
            for i, row in ipairs(displayed_data) do
                local row_id = displayed_ids[i]
                local cid    = col_to_restore.col_id
                local cell   = (row_id and all_data[row_id] and all_data[row_id][cid])
                    or (row_id and vvals[cid] and vvals[cid][row_id])
                    or col_to_restore.data[i] or ''
                table.insert(row, col_to_restore.index, cell)
            end
            table.insert(col_ids, col_to_restore.index, col_to_restore.col_id)
            grid.set(bufnr, 'displayed_header', displayed_header)
            grid.set(bufnr, 'displayed_data', displayed_data)
            grid.set(bufnr, 'displayed_col_ids', col_ids)
            grid.set(bufnr, 'removed_columns', removed_columns)
            populate_buffer()
        end, { buffer = bufnr, silent = true, nowait = true, desc = 'Teradata: restore column' })

        vim.keymap.set('n', 'u', function()
            local all_data = grid.get(bufnr, 'all_data') or {}
            local displayed_data = grid.get(bufnr, 'displayed_data') or {}
            local col_ids = grid.get(bufnr, 'displayed_col_ids') or {}
            if #displayed_data == #all_data then
                vim.notify("No filters to reset.", vim.log.levels.INFO)
                return
            end
            local ids, new_data = {}, {}
            for i = 1, #all_data do
                ids[i] = i
                local row = {}
                for j, cid in ipairs(col_ids) do
                    row[j] = (all_data[i] and all_data[i][cid]) or ''
                end
                new_data[i] = row
            end
            grid.set(bufnr, 'displayed_data', new_data)
            grid.set(bufnr, 'displayed_ids', ids)
            pcall(function() require('vim-teradata.virtual').reapply(bufnr) end)
            local sort_spec = grid.get(bufnr, 'sort_spec') or {}
            if #sort_spec > 0 then
                apply_sort()
            end
            populate_buffer()
            vim.notify("Filters reset.", vim.log.levels.INFO)
        end, { buffer = bufnr, silent = true, nowait = true, desc = 'Teradata: reset filters' })

        local function sort_column(ascending)
            local col_idx = get_column_from_cursor()
            if not col_idx then return end

            local col_ids = grid.get(bufnr, 'displayed_col_ids') or {}
            local col_id  = col_ids[col_idx]
            if not col_id then return end

            local sort_spec = grid.get(bufnr, 'sort_spec') or {}
            local found = false
            for _, spec in ipairs(sort_spec) do
                if spec.col_id == col_id then
                    spec.ascending = ascending
                    found = true
                    break
                end
            end
            if not found then
                table.insert(sort_spec, { col_id = col_id, ascending = ascending })
            end
            grid.set(bufnr, 'sort_spec', sort_spec)

            apply_sort()
            populate_buffer()

            local all_header = grid.get(bufnr, 'all_header') or {}
            local vcols      = grid.get(bufnr, 'virtual_columns') or {}
            local vcol_names = {}
            for _, vc in ipairs(vcols) do vcol_names[vc.id] = vc.name end
            local parts = {}
            for level, spec in ipairs(sort_spec) do
                local name  = all_header[spec.col_id] or vcol_names[spec.col_id] or ('col' .. spec.col_id)
                local arrow = spec.ascending and '▲' or '▼'
                table.insert(parts, string.format('%s %s%d', name, arrow, level))
            end
            vim.notify("Sorted by: " .. table.concat(parts, ", "), vim.log.levels.INFO)
        end

        vim.keymap.set('n', '<Up>', function()
            sort_column(true)
        end, { buffer = bufnr, silent = true, nowait = true, desc = 'Teradata: sort column ascending' })

        vim.keymap.set('n', '<Down>', function()
            sort_column(false)
        end, { buffer = bufnr, silent = true, nowait = true, desc = 'Teradata: sort column descending' })

        vim.keymap.set('n', 'r', function()
            local sort_spec = grid.get(bufnr, 'sort_spec') or {}
            if #sort_spec == 0 then
                vim.notify("No sort to reset.", vim.log.levels.INFO)
                return
            end
            grid.set(bufnr, 'sort_spec', {})
            apply_sort()
            populate_buffer()
            vim.notify("Sort reset.", vim.log.levels.INFO)
        end, { buffer = bufnr, silent = true, nowait = true, desc = 'Teradata: reset sort' })

        local vkeys = ((config.options.virtual or {}).keymaps or {})
        if type(vkeys.footer_next) == 'string' and vkeys.footer_next ~= '' then
            vim.keymap.set('n', vkeys.footer_next, function()
                require('vim-teradata.virtual').cycle_footer(bufnr, 1)
            end, { buffer = bufnr, silent = true, nowait = true, desc = 'Teradata: next totals footer mode' })
        end
        if type(vkeys.footer_prev) == 'string' and vkeys.footer_prev ~= '' then
            vim.keymap.set('n', vkeys.footer_prev, function()
                require('vim-teradata.virtual').cycle_footer(bufnr, -1)
            end, { buffer = bufnr, silent = true, nowait = true, desc = 'Teradata: previous totals footer mode' })
        end
        if type(vkeys.footer_db) == 'string' and vkeys.footer_db ~= '' then
            vim.keymap.set('n', vkeys.footer_db, function()
                require('vim-teradata.virtual').footer_pushdown(bufnr)
            end, { buffer = bufnr, silent = true, nowait = true, desc = 'Teradata: compute exact totals footer in Teradata' })
        end
        if type(vkeys.add_column) == 'string' and vkeys.add_column ~= '' then
            vim.keymap.set('n', vkeys.add_column, function()
                require('vim-teradata.virtual').prompt_add_column(bufnr)
            end, { buffer = bufnr, silent = true, nowait = true, desc = 'Teradata: add virtual column' })
        end
        if type(vkeys.quick_calc) == 'string' and vkeys.quick_calc ~= '' then
            vim.keymap.set('x', vkeys.quick_calc, function()
                local m = vim.fn.mode()
                local cur_vcol = vim.fn.virtcol('.')
                local v_l1, v_l2 = vim.fn.line('v'), vim.fn.line('.')
                local v_c1, v_c2 = vim.fn.virtcol('v'), cur_vcol
                vim.api.nvim_feedkeys(
                    vim.api.nvim_replace_termcodes('<Esc>', true, false, true),
                    'nx', false
                )
                local p1, p2 = vim.fn.getpos("'<"), vim.fn.getpos("'>")
                local vm = (m == 'v' or m == 'V' or m == '\22') and m or vim.fn.visualmode()
                local l1 = (p1[2] and p1[2] > 0) and p1[2] or v_l1
                local l2 = (p2[2] and p2[2] > 0) and p2[2] or v_l2
                local vc1, vc2
                if vm == 'V' then
                    vc1, vc2 = cur_vcol, cur_vcol
                else
                    local m_c1, m_c2 = vim.fn.virtcol("'<"), vim.fn.virtcol("'>")
                    vc1 = (m_c1 and m_c1 > 0) and m_c1 or v_c1
                    vc2 = (m_c2 and m_c2 > 0) and m_c2 or v_c2
                end
                require('vim-teradata.virtual').calc_selection(bufnr, l1, l2, vc1, vc2)
            end, { buffer = bufnr, silent = true, nowait = true, desc = 'Teradata: quick calc on selection' })
        end
    end
    bind_grid_maps()

    local nav_opts = { buffer = bufnr, silent = true, nowait = true }
    vim.keymap.set('n', '<Tab>', function() step_column(1) end,
        vim.tbl_extend('force', nav_opts, { desc = 'Teradata: next column' }))
    vim.keymap.set('n', '<S-Tab>', function() step_column(-1) end,
        vim.tbl_extend('force', nav_opts, { desc = 'Teradata: previous column' }))
    vim.keymap.set('n', '<Right>', function() step_column(1) end,
        vim.tbl_extend('force', nav_opts, { desc = 'Teradata: next column' }))
    vim.keymap.set('n', '<Left>', function() step_column(-1) end,
        vim.tbl_extend('force', nav_opts, { desc = 'Teradata: previous column' }))
    vim.keymap.set('n', 'g0', function() jump_to_column(1) end,
        vim.tbl_extend('force', nav_opts, { desc = 'Teradata: first column' }))
    vim.keymap.set('n', 'g$', function()
        local widths = grid.get(bufnr, 'column_widths') or {}
        jump_to_column(#widths)
    end, vim.tbl_extend('force', nav_opts, { desc = 'Teradata: last column' }))

    local aug = vim.api.nvim_create_augroup('VimTeradata', { clear = false })
    vim.api.nvim_create_autocmd({ 'CursorMoved', 'BufWinEnter' }, {
        group = aug,
        buffer = bufnr,
        callback = update_winbar,
    })
    vim.api.nvim_create_autocmd('BufLeave', {
        group = aug,
        buffer = bufnr,
        callback = function()
            local win = vim.api.nvim_get_current_win()
            vim.schedule(function()
                if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) ~= bufnr then
                    vim.wo[win].winbar = ''
                end
            end)
        end,
    })

    grid.set(bufnr, 'populate_fn', populate_buffer)
    populate_buffer()

    if config.options.edit_enabled and original_query and opts.editable ~= false then
        require('vim-teradata.edit').attach(bufnr, original_query, {
            data             = vim.deepcopy(data),
            populate         = populate_buffer,
            rebind_grid_maps = bind_grid_maps,
            hint_suffix      = hint_suffix,
        })
    end

    pcall(function()
        require('vim-teradata.virtual').restore_persisted_columns(bufnr, original_query)
    end)
end

--- Displays an error message from a BTEQ execution.
--- @param msg string The error message.
function M.display_error(msg)
    if type(msg) ~= 'string' or msg:match('^%s*$') then
        msg = 'BTEQ reported an error but no message was captured. Check :TDJ for the job status.'
    end
    vim.notify(msg, vim.log.levels.ERROR, { title = 'Teradata Error' })
end

--- Centered modal confirmation. Only `y` (or the keys in `keys`) confirms;
--- n / q / <Esc> / leaving the window cancel; <CR> does nothing.
--- @param o { title: string, lines: table[], on_confirm: fun()|nil, footer: string|nil, keys: table<string, fun()>|nil, on_cancel: fun()|nil }
--- @return integer win
function M.confirm_box(o)
    local texts, width = {}, 0
    for i, l in ipairs(o.lines or {}) do
        texts[i] = l[1] or ''
        width = math.max(width, vim.fn.strdisplaywidth(texts[i]))
    end
    local footer = o.footer or ' [y] Export   [n / q / Esc] Cancel '
    local title = o.title or ''
    width = math.max(width + 2, vim.fn.strdisplaywidth(footer), vim.fn.strdisplaywidth(title))
    width = math.min(width, math.max(10, vim.o.columns - 4))
    local height = math.max(1, math.min(#texts, math.max(1, vim.o.lines - 6)))

    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = 'wipe'
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, texts)
    local ns = vim.api.nvim_create_namespace('vim-teradata-confirm')
    for i, l in ipairs(o.lines or {}) do
        vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 0, {
            end_row = i - 1, end_col = #texts[i], hl_group = l[2] or 'Normal',
        })
    end
    vim.bo[buf].modifiable = false

    local win = vim.api.nvim_open_win(buf, true, {
        relative = 'editor',
        style = 'minimal',
        border = 'rounded',
        width = width,
        height = height,
        row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
        col = math.max(0, math.floor((vim.o.columns - width) / 2)),
        title = title,
        title_pos = 'center',
        footer = footer,
        footer_pos = 'center',
    })

    local done = false
    local function close()
        if vim.api.nvim_win_is_valid(win) then pcall(vim.api.nvim_win_close, win, true) end
    end
    local function finish(fn)
        if done then return end
        done = true
        close()
        if fn then fn() end
    end

    local keys = vim.deepcopy(o.keys or {})
    if not o.keys then keys.y = o.on_confirm end
    local mo = { buffer = buf, silent = true, nowait = true }
    for key, fn in pairs(keys) do
        vim.keymap.set('n', key, function() finish(fn) end, mo)
    end
    for _, key in ipairs({ 'n', 'q', '<Esc>' }) do
        vim.keymap.set('n', key, function() finish(o.on_cancel) end, mo)
    end
    vim.keymap.set('n', '<CR>', '<Nop>', mo)
    vim.api.nvim_create_autocmd({ 'WinLeave', 'BufLeave' }, {
        buffer = buf,
        once = true,
        callback = function() vim.schedule(function() finish(o.on_cancel) end) end,
    })
    return win
end

function M.display_help()
    local help_text = {
        'Global commands:',
        '  :TDH          Show query history',
        '  :TDR          Search query history by content (supports all pickers)',
        '  :TDU          Manage connection profiles / users',
        '  :TDS          Manage settings',
        '  :TDB          Manage bookmarks',
        '  :TDJ          Job manager',
        '  :TDExport [id]   Export the full result via TPT',
        '  :TDSessions   List open persistent BTEQ sessions',
        '  :TDSync       Refresh metadata cache for autocomplete',
        '  :TDHelp       Display this help',
        '',
        'Buffer commands (in Teradata SQL buffers):',
        '  :nTD          Syntax-check current + next n-1 statement(s)',
        '  :nTDO         Run current + next n-1 statement(s)',
        '  :TDE          Syntax-check visual selection',
        '  :TDV          Run visual selection',
        '  :nTDM         Run n statements in 1 multistatement BTEQ job',
        '  :TDMV         Run visual selection as 1 multistatement BTEQ job',
        '  :TDSession    Open a persistent BTEQ session for this buffer',
        '  :TDSession!   Close it (also: restart, status)',
        '  :TDBAdd       Add bookmark from selection / range',
        '  :nTDF         Format current statement(s) (experimental)',
        '  :TDFF         Format whole buffer (experimental)',
        '  :TDCodeAction Teradata code actions',
        '',
        'Keymaps:',
        string.format('  %-13s Re-run latest query (%s in result buffer)',
            (config.options.rerun_keymaps or {}).sql or 'g.',
            (config.options.rerun_keymaps or {}).result or '.'),
        string.format('  %-13s Go to the result of the statement under the cursor',
            ((config.options.source_link or {}).keymaps or {}).goto_result or 'gA'),
        '  <C-x><C-o>    Omni completion',
        '  <C-x><C-u>    Interactive completion picker',
        '',
        'Result buffer:',
        '  <Tab/S-Tab>   Next / previous column (supports [count], also <Left/Right>, g0, g$)',
        '  <Up/Down>     Sort column asc/desc (cumulative multi-column sort)',
        '  <r>           Reset sort order',
        '  <CR>          Filter by cell value (or edit cell in edit mode)',
        '  <u>           Reset filters',
        '  <-> / <BS>    Remove / restore column',
        '  <E>           Toggle edit mode',
        '  <X>           Set cell to NULL',
        '  <S>           Save pending edits',
        '  <C>           Cancel edits',
        string.format('  %-13s Jump to the SQL that produced this result (:TDSource)',
            ((config.options.source_link or {}).keymaps or {}).goto_source or 'gd'),
        string.format('  %-13s Show the submitted SQL in a float',
            ((config.options.source_link or {}).keymaps or {}).preview or 'K'),
        '  gS/gs         Cycle totals footer',
        '  gD            Compute exact totals footer in Teradata',
        '  <leader>=     Quick calc on selection',
        '  =             Add virtual computed column (:TDCol, :TDCol!, :TDColEdit, :TDCols, :TDColPush)',
        '  :TDMaterialize Materialize result in session volatile table (:TDVQuery, :TDEditTarget)',
        string.format('  <%s>           Full export via TPT (confirmation box)',
            (config.options.export or {}).keymap or 'F'),
    }

    local bufnr = M.open_scratch('Teradata Help', 25)
    vim.bo[bufnr].modifiable = true
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, help_text)
    vim.bo[bufnr].modifiable = false
end

--- Opens a query and its corresponding result file.
--- @param file_id string The numeric ID of the query.
function M.open_query_result_pair(file_id)
    local query_file  = util.get_history_path('queries_dir_name') .. '/' .. file_id .. '.sql'
    local result_file = util.get_history_path('resultsets_dir_name') .. '/' .. file_id .. '.csv'
    if vim.fn.filereadable(result_file) == 0 then
        vim.notify('No result file found for query ' .. file_id, vim.log.levels.WARN)
        return
    end
    vim.cmd.split(vim.fn.fnameescape(query_file))
    M.display_output(vim.fn.fnameescape(result_file))
end

function M.show_queries()
    local queries_dir = util.get_history_path('queries_dir_name')
    local files = vim.fn.glob(queries_dir .. '/*.sql', false, true)
    local query_ids = {}
    for _, file in ipairs(files) do
        local id = vim.fn.fnamemodify(file, ':t:r')
        table.insert(query_ids, id)
    end
    table.sort(query_ids, function(a, b) return a > b end)

    local line_map = {}
    local preview_winid = nil

    local function close_preview_win()
        if preview_winid and vim.api.nvim_win_is_valid(preview_winid) then
            vim.api.nvim_win_close(preview_winid, true)
        end
        preview_winid = nil
    end

    local list_bufnr = M.open_scratch('Teradata Queries', 10)

    local function populate_buffer()
        local lines = {}
        line_map = {}
        local current_line = 1
        for _, id in ipairs(query_ids) do
            table.insert(lines, id)
            line_map[current_line] = id
            current_line = current_line + 1
        end
        if #lines == 0 then
            table.insert(lines, 'No queries found.')
        end
        local ns_id = vim.api.nvim_create_namespace("HelperBuffer")
        local extmark = '<Enter> Open Query/Result'
        vim.bo[list_bufnr].modifiable = true
        table.insert(lines, '')
        vim.api.nvim_buf_set_lines(list_bufnr, 0, -1, false, lines)
        vim.api.nvim_buf_clear_namespace(list_bufnr, ns_id, 0, -1)
        vim.api.nvim_buf_set_extmark(
            list_bufnr,
            ns_id,
            #lines - 1,
            0,
            { virt_text = { { extmark, "Comment" } }, virt_text_pos = "eol" }
        )
        vim.bo[list_bufnr].modifiable = false
    end

    populate_buffer()

    vim.keymap.set('n', '<cr>', function()
        close_preview_win()
        local lnum = vim.fn.line('.')
        local id = line_map[lnum]
        if id then
            M.open_query_result_pair(id)
            vim.api.nvim_buf_delete(list_bufnr, { force = true })
        end
    end, { buffer = list_bufnr, silent = true, desc = 'Teradata: open query and result' })

    local show_preview = function()
        if not vim.api.nvim_buf_is_valid(list_bufnr) then return end
        if vim.api.nvim_get_current_buf() ~= list_bufnr then return end
        close_preview_win()
        local lnum = vim.fn.line('.')
        local id = line_map[lnum]
        if not id then return end
        local query_file = util.get_history_path('queries_dir_name') .. '/' .. id .. '.sql'
        local content = vim.fn.readfile(query_file)
        if content then
            local buf = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, content)
            local width, height = 80, 10
            local cursor = vim.api.nvim_win_get_cursor(0)
            preview_winid = vim.api.nvim_open_win(buf, false, {
                relative = 'win',
                width = width,
                height = height,
                row = cursor[1] - 1,
                col = cursor[2] + 10,
                style = 'minimal',
                border = 'rounded',
            })
        end
    end

    local deb = debounce.new(300, show_preview)

    vim.api.nvim_create_autocmd('CursorMoved', {
        group = vim.api.nvim_create_augroup('VimTeradata', { clear = false }),
        buffer = list_bufnr,
        callback = function()
            close_preview_win()
            deb.call()
        end,
    })
    vim.api.nvim_create_autocmd({ 'BufLeave', 'BufWipeout', 'BufDelete' }, {
        group = vim.api.nvim_create_augroup('VimTeradata', { clear = false }),
        buffer = list_bufnr,
        callback = function()
            close_preview_win()
            deb.close()
        end,
    })
end

-----------------------------------------------------------------------
-- Users
-----------------------------------------------------------------------
function M.show_users()
    local list_bufnr = M.open_scratch('Teradata Users', 10)

    local function populate_buffer()
        local ns_id = vim.api.nvim_create_namespace("HelperBuffer")
        local lines = {}
        local extmark

        if next(config.options.users) then
            local user_col_width    = #("user")
            local tdpid_col_width   = #("tdpid")
            local logmech_col_width = #("logon mechanism")
            for _, u in ipairs(config.options.users) do
                user_col_width    = math.max(user_col_width, #(u.user) + 1)
                tdpid_col_width   = math.max(tdpid_col_width, #(u.tdpid))
                logmech_col_width = math.max(logmech_col_width, #(u.log_mech))
            end

            table.insert(lines, string.format(
                "%-" .. user_col_width .. "s | %-" .. tdpid_col_width .. "s | %-" .. logmech_col_width .. "s",
                "user", "tdpid", "logon mechanism"
            ))
            table.insert(lines,
                string.rep("-", user_col_width) .. "+"
                .. string.rep("-", tdpid_col_width + 2) .. "+"
                .. string.rep("-", logmech_col_width + 2))

            for i, u in ipairs(config.options.users) do
                local prefix = (i == config.options.current_user_index) and '*' or ' '
                table.insert(lines, string.format(
                    "%s%-" .. (user_col_width - 1) .. "s | %-" .. tdpid_col_width .. "s | %-" .. logmech_col_width .. "s",
                    prefix, u.user, u.tdpid, u.log_mech
                ))
            end
        end

        if #lines == 0 then
            extmark = 'No users configured. Press "a" to add one.'
        else
            extmark = '<a> Add  <d> Delete  <Enter> Current'
        end

        vim.bo[list_bufnr].modifiable = true
        table.insert(lines, '')
        vim.api.nvim_buf_set_lines(list_bufnr, 0, -1, false, lines)
        vim.api.nvim_buf_clear_namespace(list_bufnr, ns_id, 0, -1)
        vim.api.nvim_buf_set_extmark(
            list_bufnr,
            ns_id,
            #lines - 1,
            0,
            {
                virt_text = { { extmark, "Comment" } },
                virt_text_pos = "eol",
                priority = 100,
            }
        )
        vim.bo[list_bufnr].modifiable = false
    end

    populate_buffer()

    vim.keymap.set('n', '<cr>', function()
        local index = vim.fn.line('.') - 2
        if index > #config.options.users or index <= 0 then
            return
        end
        config.options.current_user_index = index
        util.save_config()
        local okd, diag = pcall(require, 'vim-teradata.diagnostics')
        if okd and diag.invalidate_all then diag.invalidate_all() end
        vim.notify('Selected user: ' .. config.options.users[index].user, vim.log.levels.INFO)
        -- the catalog follows the user's tdpid; tell them if that machine was never synced
        util.warn_if_no_catalog()
        populate_buffer()
    end, { buffer = list_bufnr, silent = true, desc = 'Teradata: select active user' })

    vim.keymap.set('n', 'd', function()
        local index = vim.fn.line('.') - 2
        if index > #config.options.users or index <= 0 then
            return
        end
        vim.ui.select({ 'Yes', 'No' }, { prompt = 'Delete this user?' }, function(choice)
            if choice == 'Yes' then
                table.remove(config.options.users, index)
                if config.options.current_user_index == index then
                    config.options.current_user_index = #config.options.users > 0 and 1 or nil
                elseif config.options.current_user_index and config.options.current_user_index > index then
                    config.options.current_user_index = config.options.current_user_index - 1
                end
                util.save_config()
                local okd, diag = pcall(require, 'vim-teradata.diagnostics')
                if okd and diag.invalidate_all then diag.invalidate_all() end
                populate_buffer()
            end
        end)
    end, { buffer = list_bufnr, silent = true, desc = 'Teradata: delete user' })

    vim.keymap.set('n', 'a', function()
        local ok, msg = util.check_executables({ 'tdwallet' })
        if not ok then
            return vim.notify(msg, vim.log.levels.ERROR)
        end

        vim.ui.input({ prompt = 'Enter log_mech (default TD2): ', default = 'TD2' }, function(log_mech)
            if not log_mech or log_mech == '' then return end
            vim.ui.input({ prompt = 'Enter tdpid: ' }, function(tdpid)
                if not tdpid or tdpid == '' then return end

                local wallet_output = vim.fn.system('tdwallet list')
                local wallet_users = vim.split(wallet_output, '\n', { trimempty = true })
                wallet_users = vim.tbl_filter(function(u)
                    return u ~= '' and not u:match('list is empty')
                end, wallet_users)

                if #wallet_users == 0 then
                    return vim.notify('No wallet items available.', vim.log.levels.WARN)
                end

                local picker = require('vim-teradata.picker').get()
                local pick_fn = picker.pick_one or require('vim-teradata.picker.native').pick_one
                pick_fn(wallet_users, function(user)
                    if not user then return end
                    local candidate = { log_mech = log_mech, user = user, tdpid = tdpid }
                    local vok, verr = config.validate_user(candidate)
                    if not vok then
                        return vim.notify('Invalid user: ' .. tostring(verr), vim.log.levels.ERROR)
                    end
                    table.insert(config.options.users, candidate)
                    if not config.options.current_user_index then
                        config.options.current_user_index = #config.options.users
                    end
                    util.save_config()
                    populate_buffer()
                end, { prompt = 'Select Wallet User: ' })
            end)
        end)
    end, { buffer = list_bufnr, silent = true, desc = 'Teradata: add user' })
end

-----------------------------------------------------------------------
-- Bookmarks
-----------------------------------------------------------------------
function M.show_bookmarks()
    local original_bufnr = vim.api.nvim_get_current_buf()
    local line_map = {}
    local preview_winid = nil

    local function close_preview_win()
        if preview_winid and vim.api.nvim_win_is_valid(preview_winid) then
            vim.api.nvim_win_close(preview_winid, true)
        end
        preview_winid = nil
    end

    local list_bufnr = M.open_scratch('Teradata Bookmarks', 10)

    local function populate_buffer()
        local bookmarks = bookmark.get_all()
        local lines = {}
        line_map = {}
        local current_line = 1

        table.insert(lines, '--- Global Bookmarks ---')
        current_line = current_line + 1
        if #bookmarks.global == 0 then
            table.insert(lines, '(empty)')
            current_line = current_line + 1
        else
            for _, name in ipairs(bookmarks.global) do
                table.insert(lines, name)
                line_map[current_line] = { name = name, type = 'global' }
                current_line = current_line + 1
            end
        end

        table.insert(lines, '')
        current_line = current_line + 1

        table.insert(lines, '--- User Bookmarks ---')
        current_line = current_line + 1
        if #bookmarks.user == 0 then
            table.insert(lines, '(empty)')
            current_line = current_line + 1
        else
            for _, name in ipairs(bookmarks.user) do
                table.insert(lines, name)
                line_map[current_line] = { name = name, type = 'user' }
                current_line = current_line + 1
            end
        end

        local ns_id = vim.api.nvim_create_namespace("HelperBuffer")
        local extmark = '<d> Delete  <Enter> Insert (use TDBAdd to add a bookmark)'
        vim.bo[list_bufnr].modifiable = true
        table.insert(lines, '')
        vim.api.nvim_buf_set_lines(list_bufnr, 0, -1, false, lines)
        vim.api.nvim_buf_clear_namespace(list_bufnr, ns_id, 0, -1)
        vim.api.nvim_buf_set_extmark(
            list_bufnr, ns_id, #lines - 1, 0,
            { virt_text = { { extmark, "Comment" } }, virt_text_pos = "eol" }
        )
        vim.bo[list_bufnr].modifiable = false
    end

    populate_buffer()

    vim.keymap.set('n', '<cr>', function()
        close_preview_win()
        local lnum = vim.fn.line('.')
        local info = line_map[lnum]
        if info then
            bookmark.insert_into_buffer(info.name, info.type, original_bufnr)
            vim.api.nvim_buf_delete(list_bufnr, { force = true })
        end
    end, { buffer = list_bufnr, silent = true, desc = 'Teradata: insert bookmark' })

    vim.keymap.set('n', 'd', function()
        close_preview_win()
        local lnum = vim.fn.line('.')
        local info = line_map[lnum]
        if info then
            vim.ui.select({ 'Yes', 'No' }, { prompt = 'Delete bookmark "' .. info.name .. '"?' }, function(choice)
                if choice == 'Yes' then
                    bookmark.delete(info.name, info.type)
                    populate_buffer()
                end
            end)
        end
    end, { buffer = list_bufnr, silent = true, desc = 'Teradata: delete bookmark' })

    local show_preview = function()
        if not vim.api.nvim_buf_is_valid(list_bufnr) then return end
        if vim.api.nvim_get_current_buf() ~= list_bufnr then return end
        close_preview_win()
        local lnum = vim.fn.line('.')
        local info = line_map[lnum]
        if not info then return end
        local content = bookmark.get_content(info.name, info.type)
        if content then
            local buf = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, content)
            local width, height = 80, 10
            local cursor = vim.api.nvim_win_get_cursor(0)
            preview_winid = vim.api.nvim_open_win(buf, false, {
                relative = 'win',
                width = width,
                height = height,
                row = cursor[1] - 1,
                col = cursor[2] + 10,
                style = 'minimal',
                border = 'rounded',
            })
        end
    end

    local deb = debounce.new(300, show_preview)

    vim.api.nvim_create_autocmd('CursorMoved', {
        group = vim.api.nvim_create_augroup('VimTeradata', { clear = false }),
        buffer = list_bufnr,
        callback = function()
            close_preview_win()
            deb.call()
        end,
    })
    vim.api.nvim_create_autocmd({ 'BufLeave', 'BufWipeout', 'BufDelete' }, {
        group = vim.api.nvim_create_augroup('VimTeradata', { clear = false }),
        buffer = list_bufnr,
        callback = function()
            close_preview_win()
            deb.close()
        end,
    })
end

-----------------------------------------------------------------------
-- Jobs Manager
-----------------------------------------------------------------------
local function format_jobs_table(jobs)
    -- '(S)': the job ran (or is queued) in a persistent BTEQ session
    local function user_cell(j)
        return tostring(j.user or '') .. (j.session and ' (S)' or '')
    end
    local w = { id = 18, op = 8, st = 9, usr = 8, rows = 6, msg = 20 }
    for _, j in ipairs(jobs) do
        w.id   = math.max(w.id, #tostring(j.id))
        w.op   = math.max(w.op, #tostring(j.operation))
        w.st   = math.max(w.st, #tostring(j.status))
        w.usr  = math.max(w.usr, #user_cell(j))
        w.rows = math.max(w.rows, #tostring(j.rows or '-'))
        w.msg  = math.max(w.msg, math.min(80, #tostring(j.message or '')))
    end

    local header = string.format(
        "%-" .. w.id .. "s | %-" .. w.op .. "s | %-" .. w.st .. "s | %-" .. w.usr .. "s | %" .. w.rows .. "s | %s",
        "job id", "operation", "status", "user", "rows", "message"
    )
    local sep = string.rep("-", #header)

    local lines, line_ids = { header, sep }, {}
    for _, j in ipairs(jobs) do
        local msg = tostring(j.message or '')
        if #msg > w.msg then msg = msg:sub(1, w.msg - 1) .. "…" end
        table.insert(lines, string.format(
            "%-" .. w.id .. "s | %-" .. w.op .. "s | %-" .. w.st .. "s | %-" .. w.usr .. "s | %" .. w.rows .. "s | %s",
            tostring(j.id),
            tostring(j.operation),
            tostring(j.status),
            user_cell(j),
            tostring(j.rows or '-'),
            msg
        ))
        table.insert(line_ids, j.id)
    end
    return lines, line_ids
end

function M.refresh_jobs_if_open()
    local bufnr = vim.fn.bufnr('^Teradata Jobs$')
    if bufnr == -1 or not vim.api.nvim_buf_is_loaded(bufnr) then return end
    local win = nil
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(w) == bufnr then
            win = w; break
        end
    end
    if not win then return end
    local jobs = util.jobs_all()
    local lines, _ = format_jobs_table(jobs)
    vim.bo[bufnr].modifiable = true
    local ns = vim.api.nvim_create_namespace("HelperBuffer")
    local ext = '<Enter> Open  <x> Cancel  <d> Remove'
    table.insert(lines, '')
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
    vim.api.nvim_buf_set_extmark(bufnr, ns, #lines - 1, 0, { virt_text = { { ext, "Comment" } }, virt_text_pos = "eol" })
    vim.bo[bufnr].modifiable = false
end

function M.show_jobs()
    local list_bufnr = M.open_scratch('Teradata Jobs', 12)

    local line_to_id = {}

    local function populate()
        if not vim.api.nvim_buf_is_valid(list_bufnr) then return end
        local jobs = util.jobs_all()
        local lines, ids = format_jobs_table(jobs)
        line_to_id = {}
        for i, id in ipairs(ids) do
            line_to_id[i + 2] = id -- header + sep
        end
        local ns = vim.api.nvim_create_namespace("HelperBuffer")
        local ext = '<Enter> Open  <x> Cancel  <d> Remove'
        vim.bo[list_bufnr].modifiable = true
        table.insert(lines, '')
        vim.api.nvim_buf_set_lines(list_bufnr, 0, -1, false, lines)
        vim.api.nvim_buf_clear_namespace(list_bufnr, ns, 0, -1)
        vim.api.nvim_buf_set_extmark(list_bufnr, ns, #lines - 1, 0, { virt_text = { { ext, "Comment" } }, virt_text_pos = "eol" })
        vim.bo[list_bufnr].modifiable = false
    end

    populate()

    -- <CR> open
    vim.keymap.set('n', '<cr>', function()
        local l = vim.fn.line('.')
        local id = line_to_id[l]
        if not id then return end
        local job = util.jobs_get(id)
        if not job then return end
        if job.operation == 'export' then
            if job.status == 'running' then
                return vim.notify('Export still running.', vim.log.levels.INFO, { title = 'Teradata' })
            end
            if job.status ~= 'ok' or not job.result_path or vim.fn.filereadable(job.result_path) == 0 then
                return vim.notify('Export file not available for job ' .. job.id, vim.log.levels.WARN)
            end
            local head = tonumber((config.ensure().export or {}).head_lines) or config.options.retlimit or 100
            return M.display_output(job.result_path, job.source_id, {
                max_lines = head + 1,
                editable = false,
                source = 'tpt',
                rows_total = job.rows_total or job.rows,
                has_header = job.has_header,
            })
        end
        if job.operation == 'output' then
            if job.result_path and vim.fn.filereadable(job.result_path) == 1 then
                M.display_output(job.result_path, job.id)
            else
                vim.notify('Result not available for job ' .. job.id, vim.log.levels.WARN)
            end
        end
    end, { buffer = list_bufnr, silent = true, desc = 'Teradata: open job result' })

    -- x cancel
    vim.keymap.set('n', 'x', function()
        local l = vim.fn.line('.')
        local id = line_to_id[l]
        if not id then return end
        local job = util.jobs_get(id)
        if not job then return end
        if job.status ~= 'running' then
            return vim.notify('Job is not running.', vim.log.levels.INFO)
        end
        local ok = util.jobs_cancel(id)
        if ok then
            vim.notify('Canceled job ' .. id, vim.log.levels.INFO)
        else
            vim.notify('Unable to cancel job ' .. id, vim.log.levels.WARN)
        end
        populate()
    end, { buffer = list_bufnr, silent = true, desc = 'Teradata: cancel running job' })

    -- d remove
    vim.keymap.set('n', 'd', function()
        local l = vim.fn.line('.')
        local id = line_to_id[l]
        if not id then return end
        local job = util.jobs_get(id)
        if not job then return end
        if job.status == 'running' then
            return vim.notify('Job is running. Cancel it first (x).', vim.log.levels.WARN)
        end
        if job.operation == 'export' then
            local size = job.result_path and vim.fn.getfsize(job.result_path) or -1
            local label = size >= 0 and (' (' .. util.human_bytes(size) .. ')') or ''
            vim.ui.select({ 'Yes', 'No' }, { prompt = 'Delete export file' .. label .. '?' }, function(choice)
                if choice ~= 'Yes' then return end
                util.remove_files(job.result_path or '')
                util.jobs_remove(id)
                vim.notify('Removed job ' .. id, vim.log.levels.INFO)
                populate()
            end)
            return
        end
        util.remove_files(job.query_path or '')
        util.remove_files(job.result_path or '')
        util.jobs_remove(id)
        vim.notify('Removed job ' .. id, vim.log.levels.INFO)
        populate()
    end, { buffer = list_bufnr, silent = true, desc = 'Teradata: remove job' })

    start_buf_timer(list_bufnr, 1000, function()
        if has_running_jobs() then populate() end
    end)
end

-----------------------------------------------------------------------
-- Configuration / Settings UI
-----------------------------------------------------------------------
function M.show_settings()
    local line_map = {}
    local list_bufnr = M.open_scratch('Teradata Settings', 12)

    local function populate_buffer()
        local lines = {}
        line_map = {}
        local current_line = 1

        -- 1. Simple Integers / Strings
        table.insert(lines, '--- General Options ---')
        current_line = current_line + 1

        local retlimit = config.options.retlimit or 100
        table.insert(lines, string.format("retlimit  : %d", retlimit))
        line_map[current_line] = { type = 'retlimit' }
        current_line = current_line + 1

        local filter_db = config.options.filter_db or ""
        table.insert(lines, string.format("filter_db : %s", filter_db))
        line_map[current_line] = { type = 'filter_db' }
        current_line = current_line + 1

        table.insert(lines, '')
        current_line = current_line + 1

        -- 2. Replacements Table
        table.insert(lines, '--- Replacements ---')
        current_line = current_line + 1

        -- Sort keys for stable display
        local keys = {}
        for k, _ in pairs(config.options.replacements or {}) do
            table.insert(keys, k)
        end
        table.sort(keys)

        if #keys == 0 then
            table.insert(lines, '(no replacements defined)')
            line_map[current_line] = { type = 'empty_replacements' }
            current_line = current_line + 1
        else
            for _, k in ipairs(keys) do
                local v = config.options.replacements[k]
                table.insert(lines, string.format("%s = %s", k, v))
                line_map[current_line] = { type = 'replacement', key = k, value = v }
                current_line = current_line + 1
            end
        end

        local ns_id = vim.api.nvim_create_namespace("HelperBuffer")
        local extmark = '<Enter> Edit  <a> Add Replacement  <d> Delete Replacement'

        vim.bo[list_bufnr].modifiable = true
        table.insert(lines, '')
        vim.api.nvim_buf_set_lines(list_bufnr, 0, -1, false, lines)
        vim.api.nvim_buf_clear_namespace(list_bufnr, ns_id, 0, -1)
        vim.api.nvim_buf_set_extmark(
            list_bufnr,
            ns_id,
            #lines - 1,
            0,
            { virt_text = { { extmark, "Comment" } }, virt_text_pos = "eol" }
        )
        vim.bo[list_bufnr].modifiable = false
    end

    populate_buffer()

    -- ACTION: Add new replacement
    vim.keymap.set('n', 'a', function()
        vim.ui.input({ prompt = 'New Replacement Key (e.g. ${DB_NAME}): ' }, function(key)
            if not key or key == '' then return end
            vim.ui.input({ prompt = 'Value for ' .. key .. ': ' }, function(val)
                if not val then return end
                if not config.options.replacements then config.options.replacements = {} end
                config.options.replacements[key] = val
                util.save_config()
                populate_buffer()
                vim.notify("Added " .. key, vim.log.levels.INFO)
            end)
        end)
    end, { buffer = list_bufnr, silent = true, desc = 'Teradata: add replacement' })

    -- ACTION: Delete replacement
    vim.keymap.set('n', 'd', function()
        local lnum = vim.fn.line('.')
        local item = line_map[lnum]
        if item and item.type == 'replacement' then
            vim.ui.select({ 'Yes', 'No' }, { prompt = 'Delete replacement "' .. item.key .. '"?' }, function(choice)
                if choice == 'Yes' then
                    config.options.replacements[item.key] = nil
                    util.save_config()
                    populate_buffer()
                end
            end)
        else
            vim.notify("Cursor is not on a replacement.", vim.log.levels.WARN)
        end
    end, { buffer = list_bufnr, silent = true, desc = 'Teradata: delete replacement' })

    -- ACTION: Edit existing value
    vim.keymap.set('n', '<cr>', function()
        local lnum = vim.fn.line('.')
        local item = line_map[lnum]

        if not item then return end

        if item.type == 'retlimit' then
            local current = config.options.retlimit or 100
            vim.ui.input({ prompt = 'Set Result Row Limit: ', default = tostring(current) }, function(input)
                if not input then return end
                local num = tonumber(input)
                if num then
                    config.options.retlimit = num
                    util.save_config()
                    populate_buffer()
                else
                    vim.notify("Invalid number", vim.log.levels.ERROR)
                end
            end)
        elseif item.type == 'filter_db' then
            local current = config.options.filter_db or ""
            vim.ui.input({ prompt = 'Set Filter DB: ', default = current }, function(input)
                if input then
                    config.options.filter_db = input
                    util.save_config()
                    populate_buffer()
                end
            end)
        elseif item.type == 'replacement' then
            vim.ui.input({ prompt = 'Edit Value for ' .. item.key .. ': ', default = item.value }, function(input)
                if input then
                    config.options.replacements[item.key] = input
                    util.save_config()
                    populate_buffer()
                end
            end)
        end
    end, { buffer = list_bufnr, silent = true, desc = 'Teradata: edit setting' })
end

return M
