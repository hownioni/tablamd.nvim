-- Draw grid tables with box-drawing characters, as extmarks over the text (the buffer is
-- never changed). Every character is replaced one for one, so nothing moves. Markup that
-- treesitter conceals inside a row (`**bold**`, `code`, links) would pull the rest of the row
-- left; it is made up for with inline padding before the cell's closing `|`.
local M = {}

local api = vim.api
local core = require("tablamd.core")

M.ns = api.nvim_create_namespace("tablamd.render")

-- [buf] = { { s, e }, ... } 0-based inclusive line ranges of the tables last drawn
local drawn = {}
local pending = {}
local last_row = {}

-- corners by border position: { left, inner, right }
local CORNERS = {
    top = { "┌", "┬", "┐" },
    mid = { "├", "┼", "┤" },
    header = { "╞", "╪", "╡" },
    bottom = { "└", "┴", "┘" },
}

-- list markers, as markview draws them
local BULLETS = { ["-"] = "●", ["+"] = "◈", ["*"] = "◇" }

local function ensure_hl()
    local function link(name, prefer, fallback)
        if vim.tbl_isempty(api.nvim_get_hl(0, { name = name })) then
            local to = vim.fn.hlexists(prefer) == 1 and prefer or fallback
            api.nvim_set_hl(0, name, { link = to, default = true })
        end
    end
    link("TablaMdBorder", "MarkviewTableBorder", "@punctuation.special")
    link("TablaMdHeader", "MarkviewTableHeader", "@markup.heading")
    link("TablaMdBullet", "MarkviewListItemMinus", "@markup.list")
end

--- Grid tables in `lines` as 0-based inclusive { s, e } ranges.
function M.find_tables(lines)
    local out, i = {}, 1
    while i <= #lines do
        if core.is_border(lines[i]) then
            local j = i
            while j < #lines and core.is_table_line(lines[j + 1]) do
                j = j + 1
            end
            while j > i and not core.is_border(lines[j]) do
                j = j - 1
            end
            if j > i then
                out[#out + 1] = { i - 1, j - 1 }
                i = j + 1
            else
                i = i + 1
            end
        else
            i = i + 1
        end
    end
    return out
end

local function overlay(buf, row, col, ch, hl)
    api.nvim_buf_set_extmark(buf, M.ns, row, col, {
        virt_text = { { ch, hl } },
        virt_text_pos = "overlay",
        hl_mode = "combine",
    })
end

local function draw_border(buf, row, l, pos)
    local header = l:find("=", 1, true) ~= nil
    local kind = pos == "top" and "top" or pos == "bottom" and "bottom" or header and "header" or "mid"
    local hl = header and "TablaMdHeader" or "TablaMdBorder"
    local seps = core.border_seps(l)
    local first, last = seps[1], seps[#seps]
    for col = 0, #l - 1 do
        local c = l:sub(col + 1, col + 1)
        if c == "+" then
            local k = col == first and 1 or col == last and 3 or 2
            overlay(buf, row, col, CORNERS[kind][k], hl)
        elseif c == "-" then
            overlay(buf, row, col, "─", hl)
        elseif c == "=" then
            overlay(buf, row, col, "═", hl)
        end
    end
end

--- Is concealing in effect on `row` (0-based) of the window?
local function conceal_active(win, row)
    local level = vim.wo[win].conceallevel
    if level == 0 then
        return false
    end
    if api.nvim_win_get_cursor(win)[1] - 1 ~= row then
        return true
    end
    local m = api.nvim_get_mode().mode:sub(1, 1)
    local ch = ({ i = "i", R = "i", v = "v", V = "v", ["\22"] = "v", c = "c" })[m] or "n"
    return vim.wo[win].concealcursor:find(ch, 1, true) ~= nil
end

--- Width each row line in [s, e] loses to treesitter conceal: [row] = { { col, width }, ... }.
local function concealed(buf, win, s, e)
    local out = {}
    if not vim.treesitter.highlighter.active[buf] then
        return out
    end
    local ok, parser = pcall(vim.treesitter.get_parser, buf)
    if not ok or not parser then
        return out
    end
    parser:parse({ s, e + 1 })
    local level = vim.wo[win].conceallevel
    local seen = {}
    parser:for_each_tree(function(tstree, ltree)
        local query = vim.treesitter.query.get(ltree:lang(), "highlights")
        if not query then
            return
        end
        for id, node, metadata in query:iter_captures(tstree:root(), buf, s, e + 1) do
            local char = metadata.conceal or (metadata[id] and metadata[id].conceal)
            local sr, sc, er, ec = node:range()
            local key = sr .. ":" .. sc .. ":" .. ec
            if char and sr == er and sr >= s and sr <= e and not seen[key] then
                seen[key] = true
                local text = api.nvim_buf_get_text(buf, sr, sc, er, ec, {})[1]
                local shown = level == 3 and 0 or char ~= "" and api.nvim_strwidth(char) or level == 1 and 1 or 0
                local w = api.nvim_strwidth(text) - shown
                if w > 0 then
                    out[sr] = out[sr] or {}
                    table.insert(out[sr], { sc, w })
                end
            end
        end
    end)
    return out
end

local function draw_table(buf, win, lines, s, e)
    local hidden = win and concealed(buf, win, s, e) or {}
    for row = s, e do
        local l = lines[row + 1]
        if core.is_border(l) then
            draw_border(buf, row, l, row == s and "top" or row == e and "bottom" or "mid")
        else
            local _, seps = core.split_row(l)
            local glyphs = {} -- { col, char, hl }
            for k, col in ipairs(seps) do
                glyphs[#glyphs + 1] = { col, "│", "TablaMdBorder" }
                -- a list marker opening the cell's text on this line
                local m = seps[k + 1] and l:sub(col + 2, seps[k + 1]):match("^%s*()[-+*] ")
                if m then
                    local mc = col + m
                    glyphs[#glyphs + 1] = { mc, BULLETS[l:sub(mc + 1, mc + 1)], "TablaMdBullet" }
                end
            end
            if hidden[row] and conceal_active(win, row) then
                -- overlays are placed by the unconcealed column, so here each glyph's character
                -- is concealed and drawn inline instead; a `|` comes after the width its cell lost
                local pad = {}
                for _, h in ipairs(hidden[row]) do
                    for _, sep in ipairs(seps) do
                        if sep > h[1] then
                            pad[sep] = (pad[sep] or 0) + h[2]
                            break
                        end
                    end
                end
                -- conceallevel 3 hides any replacement character; 1 and 2 show it (as Conceal)
                local hide = vim.wo[win].conceallevel == 3
                for _, g in ipairs(glyphs) do
                    local col, ch, hl = g[1], g[2], g[3]
                    local chunks = { { (" "):rep(pad[col] or 0) } }
                    if hide then
                        chunks[2] = { ch, hl }
                    end
                    api.nvim_buf_set_extmark(buf, M.ns, row, col, {
                        end_col = col + 1,
                        conceal = hide and "" or ch,
                        virt_text = chunks,
                        virt_text_pos = "inline",
                    })
                end
            else
                for _, g in ipairs(glyphs) do
                    overlay(buf, row, g[1], g[2], g[3])
                end
            end
        end
    end
end

local function window_of(buf)
    if api.nvim_get_current_buf() == buf then
        return api.nvim_get_current_win()
    end
    local win = vim.fn.bufwinid(buf)
    return win ~= -1 and win or nil
end

--- Draw every grid table in `buf` (0: current), replacing what was drawn before.
function M.render(buf)
    buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
    ensure_hl()
    api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
    local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
    local win = window_of(buf)
    drawn[buf] = M.find_tables(lines)
    for _, t in ipairs(drawn[buf]) do
        draw_table(buf, win, lines, t[1], t[2])
    end
end

function M.clear(buf)
    buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
    api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
    drawn[buf] = nil
end

--- `b:tablamd_render` if set, else the `render` option.
function M.enabled(buf)
    local b = vim.b[buf].tablamd_render
    if b == nil then
        return require("tablamd").config.render
    end
    return b
end

--- Should `buf` be drawn in `mode` (default: the current one)? Where markview previews the
--- buffer, follow it (its preview modes, and :Markview toggle); otherwise `render_modes`.
function M.should_draw(buf, mode)
    buf = (buf == nil or buf == 0) and api.nvim_get_current_buf() or buf
    mode = mode or api.nvim_get_mode().mode
    if package.loaded["markview"] then
        local state = require("markview.state")
        if state.buf_attached(buf) then
            local s = state.get_buffer_state(buf, false)
            return (s == nil or s.enable ~= false) and require("markview.actions").in_preview_mode(mode)
        end
    end
    return vim.list_contains(require("tablamd").config.render_modes, mode)
end

--- Redraw (or clear) `buf` once the current batch of events is done.
function M.schedule(buf)
    if pending[buf] then
        return
    end
    pending[buf] = true
    vim.schedule(function()
        pending[buf] = nil
        if not api.nvim_buf_is_valid(buf) then
            return
        end
        if M.enabled(buf) and M.should_draw(buf) then
            M.render(buf)
        else
            M.clear(buf)
        end
    end)
end

local function in_drawn(buf, row)
    for _, t in ipairs(drawn[buf] or {}) do
        if row >= t[1] and row <= t[2] then
            return true
        end
    end
    return false
end

--- Autocommands that keep `buf` drawn while rendering is enabled.
function M.attach(buf, group)
    api.nvim_create_autocmd({ "BufWinEnter", "TextChanged", "TextChangedI", "ModeChanged" }, {
        buffer = buf,
        group = group,
        callback = function()
            if M.enabled(buf) or drawn[buf] then
                M.schedule(buf)
            end
        end,
    })
    -- padding depends on whether the cursor line is concealed: redraw when it enters or
    -- leaves a table
    api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
        buffer = buf,
        group = group,
        callback = function()
            if not drawn[buf] then
                return
            end
            local row = api.nvim_win_get_cursor(0)[1] - 1
            local old = last_row[buf]
            last_row[buf] = row
            if row ~= old and vim.wo.conceallevel > 0 and (in_drawn(buf, row) or (old and in_drawn(buf, old))) then
                M.schedule(buf)
            end
        end,
    })
    api.nvim_create_autocmd("OptionSet", {
        pattern = { "conceallevel", "concealcursor" },
        group = group,
        callback = function()
            if drawn[buf] then
                M.schedule(buf)
            end
        end,
    })
    api.nvim_create_autocmd("User", {
        pattern = { "MarkviewEnable", "MarkviewDisable", "MarkviewAttach" },
        group = group,
        callback = function(ev)
            if ev.data and ev.data.buffer == buf and M.enabled(buf) then
                M.schedule(buf)
            end
        end,
    })
    api.nvim_create_autocmd("BufUnload", {
        buffer = buf,
        group = group,
        callback = function()
            drawn[buf], pending[buf], last_row[buf] = nil, nil, nil
        end,
    })
    if M.enabled(buf) then
        M.schedule(buf)
    end
end

--- Turn drawing on or off for the current buffer.
function M.toggle_render()
    local buf = api.nvim_get_current_buf()
    vim.b[buf].tablamd_render = not M.enabled(buf)
    if vim.b[buf].tablamd_render and M.should_draw(buf) then
        M.render(buf)
    else
        M.clear(buf)
    end
end

return M
