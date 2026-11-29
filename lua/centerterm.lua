local M = {}
M.auto_center = true
M.center_width = 120
M.main_id = vim.api.nvim_get_current_win()
M.left_id = nil
M.right_id = nil
M.centering = false
M.centered = false
M.last_columns = nil
M.content_widths = nil


local function is_padding_win(win)
    if win == M.left_id or win == M.right_id then
        return true
    else
        return false
    end
end


local function is_quickfix_win(win)
    if not vim.api.nvim_win_is_valid(win) then
        return false
    end
    local buf = vim.api.nvim_win_get_buf(win)
    return vim.bo[buf].buftype == "quickfix"
end


local function is_floating_win(win)
    local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
    return ok and cfg ~= nil and cfg.relative ~= ""
end


local function is_content_win(win)
    if is_floating_win(win) then
        return false
    end
    return not is_padding_win(win) and not is_quickfix_win(win)
end


local function padding_windows_valid()
    return M.left_id and vim.api.nvim_win_is_valid(M.left_id)
        and M.right_id and vim.api.nvim_win_is_valid(M.right_id)
end


local function count_content_wins()
    local count = 0
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if is_content_win(win) then
            count = count + 1
        end
    end
    return count
end


-- return the first win id that is a content (non-padding, non-quickfix) window
local function get_first_content_win()
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if is_content_win(win) then
            return win
        end
    end
    return nil
end


-- content windows sorted left-to-right, each entry:
-- { win = id, width = width, col = leftmost screen column, row = topmost screen line }
local function get_sorted_content_wins()
    local wins = {}
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if is_content_win(win) then
            local info = vim.fn.getwininfo(win)[1]
            if info then
                table.insert(wins, {
                    win = win,
                    width = vim.api.nvim_win_get_width(win),
                    col = info.wincol,
                    row = info.winrow,
                })
            end
        end
    end
    table.sort(wins, function(a, b)
        return a.col < b.col
    end)
    return wins
end


-- true when all windows sit in one horizontal row (pure vertical splits)
local function is_flat_row(wins)
    for i = 2, #wins do
        if wins[i].row ~= wins[1].row then
            return false
        end
    end
    return true
end


-- Resize windows to targets until they all match (each nvim_win_set_width
-- exchange passes the freed/taken space to a neighboring window, so set
-- windows repeatedly until stable). wins[n] gets no explicit target and
-- absorbs the remainder. Returns true when all targets are met.
local function apply_widths(wins, targets)
    local goal = {}
    for i = 1, #wins - 1 do
        goal[wins[i].win] = targets[i]
    end
    if vim.tbl_isempty(goal) then
        return true
    end
    local limit = 3 * #wins + 4
    for _ = 1, limit do
        local deviant, max_d = nil, 0
        for win, target in pairs(goal) do
            if not vim.api.nvim_win_is_valid(win) then
                return false
            end
            local d = math.abs(vim.api.nvim_win_get_width(win) - target)
            if d > max_d then
                deviant, max_d = win, d
            end
        end
        if not deviant then
            return true
        end
        if not pcall(vim.api.nvim_win_set_width, deviant, goal[deviant]) then
            return false
        end
    end
    return false
end


-- Proportionally scale snap_widths to exactly fill avail columns.
-- Returns nil when the layout can't accommodate the scaling.
local function scaled_targets(snap_widths, avail)
    local n = #snap_widths
    if n == 0 then
        return nil
    end
    local snap_sum = 0
    for _, w in ipairs(snap_widths) do
        snap_sum = snap_sum + w
    end
    if snap_sum <= 0 then
        return nil
    end
    local targets = {}
    local used = 0
    for i = 1, n - 1 do
        local t = math.floor(snap_widths[i] * avail / snap_sum)
        if t < 1 then
            t = 1
        end
        targets[i] = t
        used = used + t
    end
    targets[n] = avail - used
    if targets[n] < 1 then
        return nil
    end
    return targets
end


-- Restore a snapshot of content widths, scaled to fill avail columns.
-- Used after pad (re)creation, which skews the edge content windows.
local function fit_content_to_snapshot(wins, snap, avail)
    local n = #wins
    if n < 2 or not is_flat_row(wins) then
        return
    end
    local snap_list = {}
    for i = 1, n do
        -- fall back to the current width for windows that had no snapshot
        snap_list[i] = snap[wins[i].win] or wins[i].width
    end
    local targets = scaled_targets(snap_list, avail)
    if targets then
        apply_widths(wins, targets)
    end
end


function M.set_current_as_main()
    M.main_id = vim.api.nvim_get_current_win()
end


function M.get_main()
    if M.main_id ~= nil then
        for _, win in ipairs(vim.api.nvim_list_wins()) do
            if win == M.main_id and is_content_win(win) then
                return M.main_id
            end
        end
    end
    M.main_id = get_first_content_win()
    return M.main_id
end


local function set_padding_buffer_options()
    vim.bo[0].buftype = 'nofile'
    vim.bo[0].bufhidden = 'wipe'
    vim.bo[0].swapfile = false
    vim.wo[0].number = false
    vim.wo[0].relativenumber = false
    vim.opt.fillchars:append("vert: ")
    vim.opt.fillchars:append({ eob = ' ' })
end


local function get_win_width(win_id)
    if win_id == nil then
        return 0
    end
    local ok, result = pcall(vim.api.nvim_win_get_width, win_id)
    if ok then
        return result
    end
    return 0
end


local function get_centered_width()
    local total_width = vim.o.columns
    local left_width = get_win_width(M.left_id)
    local right_width = get_win_width(M.right_id)
    return total_width - (left_width + right_width)
end


-- Remember the current content widths (left-to-right) as the proportion
-- baseline for future resizes. Only trusted states are recorded.
local function update_content_snapshot()
    local wins = get_sorted_content_wins()
    if #wins == 0 or not is_flat_row(wins) then
        return
    end
    if padding_windows_valid() and get_centered_width() ~= M.center_width then
        return -- inconsistent centered state; keep the old snapshot
    end
    M.content_widths = {}
    for _, e in ipairs(wins) do
        table.insert(M.content_widths, e.width)
    end
end


-- pick the best available proportion baseline for the content windows
local function proportion_base(wins)
    local n = #wins
    if M.content_widths and #M.content_widths == n then
        return M.content_widths
    end
    local base = {}
    for _, e in ipairs(wins) do
        table.insert(base, e.width)
    end
    return base
end


local function create_centered_buffer(width)
    local total_width = vim.o.columns
    if total_width < width + 2 then
        return false
    end
    local wins = get_sorted_content_wins()
    if #wins == 0 then
        return false
    end
    -- snapshot content widths so their proportions can be restored after
    -- the padding splits (which redistribute the edge window widths)
    local snap = {}
    for _, e in ipairs(wins) do
        snap[e.win] = e.width
    end
    local leftmost = wins[1].win
    local rightmost = wins[#wins].win
    local left_buffer_width = math.floor((total_width - width) / 2)
    local right_buffer_width = total_width - width - left_buffer_width

    -- right padding: vertical split to the right of the rightmost content window
    vim.api.nvim_set_current_win(rightmost)
    vim.cmd("rightbelow vnew")
    set_padding_buffer_options()
    M.right_id = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_width(M.right_id, right_buffer_width)

    -- left padding: vertical split to the left of the leftmost content window
    vim.api.nvim_set_current_win(leftmost)
    vim.cmd("leftabove vnew")
    set_padding_buffer_options()
    M.left_id = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_width(M.left_id, left_buffer_width)

    -- the pad-creating splits can trigger 'equalalways' redistribution which
    -- clobbers the pad widths set above: re-apply them
    vim.api.nvim_win_set_width(M.right_id, right_buffer_width)
    vim.api.nvim_win_set_width(M.left_id, left_buffer_width)

    -- restore content proportions within the centered area
    fit_content_to_snapshot(get_sorted_content_wins(), snap, width - #wins - 1)
    update_content_snapshot()

    vim.api.nvim_set_current_win(M.get_main())
    return true
end


local function get_modified_buffer_names()
    local modified_buffers = {}
    for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.bo[buf].modified then
            table.insert(modified_buffers, vim.api.nvim_buf_get_name(buf))
        end
    end
    return modified_buffers
end


local function modified_buffers_string()
    return table.concat(get_modified_buffer_names(), "\n")
end


local function try_close_window(win_id, force)
    force = force or false
    if win_id == nil or not vim.api.nvim_win_is_valid(win_id) then
        return
    end
    local _, err = pcall(function()
        -- Using set current followed by cmd because it provides the
        -- desired behavior of closing out nvim if it's the last window;
        -- this enables ability to quit nvim without the `a` in `:[w]qa`
        -- when the window a user is quitting is the last non-padding win.
        vim.api.nvim_set_current_win(win_id)
        if force then
            vim.cmd("q!")
        else
            vim.cmd("q")
        end
    end)
    if err then
        if string.match(err, "No write since last change") then
            vim.api.nvim_err_writeln(
                "E37: No write since last chage:\n"..modified_buffers_string()
            )
        else
            vim.api.nvim_err_writeln(err)
        end
    end
end


function M.try_close_windows(window_ids, force)
    for _, win_id in ipairs(window_ids) do
        try_close_window(win_id, force)
    end
end


function M.toggle_center(width)
    M.centered = padding_windows_valid()

    if M.centered then
        M.try_close_windows({M.left_id, M.right_id})
        M.left_id = nil
        M.right_id = nil
        vim.api.nvim_set_current_win(M.get_main())
        M.centered = false
    else
        M.centered = create_centered_buffer(width)
    end
    update_content_snapshot()
end


function M.center_off()
    M.auto_center = false
    if padding_windows_valid() then
        M.toggle_center(M.center_width)
    end
    M.centered = false
end


function M.center_on()
    M.auto_center = true
    if not padding_windows_valid() then
        M.toggle_center(M.center_width)
    end
    M.centered = true
end


function M.quit_vertical_split_and_close_center()
    local content_count = count_content_wins()
    if content_count == 2 then
        M.auto_center = true
    end
    vim.cmd("q")
    update_content_snapshot()
end


function M.vertical_split_and_close_center(width)
    M.auto_center = false
    if padding_windows_valid() then
        M.toggle_center(width)
    end
    M.centered = false
    vim.cmd("vs")
    update_content_snapshot()
end


-- recenter all content
function M.recenter()
    local was_centering = M.centering
    M.centering = true
    local ok, err = pcall(function()
        -- snapshot content widths so their proportions can be restored
        -- after the padding windows are rebuilt
        local snap = {}
        for _, e in ipairs(get_sorted_content_wins()) do
            snap[e.win] = e.width
        end
        M.try_close_windows({M.left_id, M.right_id})
        M.left_id = nil
        M.right_id = nil
        M.centered = false
        M.toggle_center(M.center_width)
        if padding_windows_valid() then
            local wins = get_sorted_content_wins()
            local n = #wins
            if n > 0 then
                fit_content_to_snapshot(wins, snap, M.center_width - n - 1)
            end
        end
    end)
    M.centering = was_centering
    M.last_columns = vim.o.columns
    if not ok then
        vim.api.nvim_err_writeln(err)
    end
    return ok
end


-- true when the padding windows sit at the outermost edges of the layout
local function pads_at_edges(wins)
    if #wins == 0 or not padding_windows_valid() then
        return false
    end
    local left_pad_col = vim.fn.getwininfo(M.left_id)[1].wincol
    local right_pad = vim.fn.getwininfo(M.right_id)[1]
    for _, e in ipairs(wins) do
        if e.col <= left_pad_col then
            return false
        end
        if e.col + e.width >= right_pad.wincol + right_pad.width then
            return false
        end
    end
    return true
end


-- Re-balance the padding windows after a terminal resize, keeping the
-- content windows' relative proportions intact.
local function rebalance()
    local total_width = vim.o.columns
    if total_width < M.center_width + 2 then
        -- too narrow to center: drop centering until width is exceeded
        M.try_close_windows({M.left_id, M.right_id})
        M.left_id = nil
        M.right_id = nil
        M.centered = false
        return
    end
    local wins = get_sorted_content_wins()
    if #wins == 0 then
        M.try_close_windows({M.left_id, M.right_id})
        M.left_id = nil
        M.right_id = nil
        M.centered = false
        return
    end
    if not pads_at_edges(wins) then
        -- padding windows are no longer on the outside (or were mangled
        -- by an older recenter): rebuild the whole layout instead
        M.recenter()
        return
    end
    local n = #wins
    local content_avail = M.center_width - n - 1
    local left = math.floor((total_width - M.center_width) / 2)
    local right = total_width - M.center_width - left
    local ok_r = pcall(vim.api.nvim_win_set_width, M.right_id, right)
    local ok_l = pcall(vim.api.nvim_win_set_width, M.left_id, left)
    if not (ok_r and ok_l) then
        M.recenter()
        return
    end
    if n > 1 and is_flat_row(wins) then
        local base = proportion_base(wins)
        local base_sum = 0
        for _, w in ipairs(base) do
            base_sum = base_sum + w
        end
        local targets
        if base_sum == content_avail then
            -- baseline matches the centered width: restore exact proportions
            targets = base
        else
            -- content width drifted (e.g. via 'equalalways'): scale back in
            targets = scaled_targets(base, content_avail)
        end
        if targets then
            apply_widths(wins, targets)
        end
    end
    -- make sure content fixups didn't disturb the padding windows
    pcall(vim.api.nvim_win_set_width, M.right_id, right)
    pcall(vim.api.nvim_win_set_width, M.left_id, left)
    M.centered = true
    update_content_snapshot()
end


-- Distribute a terminal resize proportionally across the content splits
-- (neovim natively gives the entire change to the rightmost window).
-- Only applies when not centered and the splits form a flat row.
local function resize_splits_proportionally()
    local wins = get_sorted_content_wins()
    local n = #wins
    if n < 2 then
        return
    end
    if not is_flat_row(wins) then
        return
    end
    -- only handle layouts made up entirely of content splits
    if #vim.api.nvim_list_wins() ~= n then
        return
    end
    local total_width = vim.o.columns
    local base = proportion_base(wins)
    local targets = scaled_targets(base, total_width - (n - 1))
    if targets then
        apply_widths(wins, targets)
        update_content_snapshot()
    end
end


function M.do_on_resize()
    if M.centering then
        return
    end
    local total_width = vim.o.columns
    if M.last_columns == nil then
        M.last_columns = total_width
        return
    end
    local resized = total_width ~= M.last_columns
    if M.auto_center then
        if padding_windows_valid() then
            if resized or M.center_width ~= get_centered_width() then
                M.centering = true
                rebalance()
                M.centering = false
            end
        else
            -- no padding windows: re-create them (around the content group)
            if resized or M.center_width ~= get_centered_width() then
                M.recenter()
            end
        end
    elseif resized and not padding_windows_valid() then
        -- not centered: still distribute the terminal resize across the
        -- content splits so they don't squash against the left edge
        M.centering = true
        resize_splits_proportionally()
        M.centering = false
    else
        -- nothing to fix (e.g. the user re-arranged splits manually):
        -- record the current proportions as the new baseline
        update_content_snapshot()
    end
    M.last_columns = total_width
end


function M.on_win_closed()
    vim.schedule(function()
        if count_content_wins() == 0 then
            pcall(vim.cmd, "qa")
        end
    end)
end


function M.set_default_keybindings()
    local bind_opts = { noremap=true, silent=true }
    -- Toggle center
    vim.keymap.set("n", "<leader>cc",  "<cmd>Center<CR>", bind_opts)
    -- Recenter
    vim.keymap.set("n", "<leader>rr",  "<cmd>Recenter<CR>", bind_opts)
    -- Vertical split with toggle center
    vim.keymap.set("n", "<leader>vs",  "<cmd>Vs<CR>", bind_opts)
    -- Close current split then toggle center
    vim.keymap.set("n", "<leader>vx", "<cmd>Vx<CR>", bind_opts)
end


local function setup_autocmd()
    vim.cmd([[
        augroup Centerterm
            autocmd!
            autocmd WinResized * lua require('centerterm').do_on_resize()
            autocmd VimResized * lua require('centerterm').do_on_resize()
            autocmd WinClosed * lua require('centerterm').on_win_closed()
        augroup END
    ]])
end


local function set_vim_commands()
    vim.cmd(
    "command! Center lua require('centerterm')"..
    ".toggle_center(vim.g.centerterm_width)"
    )
    -- Activate auto-center
    vim.cmd(
    "command! CenterAutoOn lua require('centerterm')"..
    ".auto_center = true"
    )
    -- Activate centering and create padding windows
    vim.cmd(
    "command! CenterOn lua require('centerterm')"..
    ".center_on()"
    )
    -- Deactivate auto-center
    vim.cmd(
    "command! CenterAutoOff lua require('centerterm')"..
    ".auto_center = false"
    )
    -- Deactivate centering and close padding windows
    vim.cmd(
    "command! CenterOff lua require('centerterm')"..
    ".center_off()"
    )
    -- Recenter the main window after closing all others
    vim.cmd(
    "command! Recenter lua require('centerterm')"..
    ".recenter()"
    )
    -- Create new vertical split and toggle Center
    vim.cmd(
    "command! Vs lua require('centerterm')"..
    ".vertical_split_and_close_center(vim.g.centerterm_width)"
    )
    -- Quit current vertical split and toggle Center
    vim.cmd(
    "command! Vx lua require('centerterm')"..
    ".quit_vertical_split_and_close_center()"
    )
    -- Set current window as main
    vim.cmd(
    "command! CenterSet lua require('centerterm')"..
    ".set_current_as_main()"
    )
end


-- Initialize autocmds
function M.setup(opts)
    opts = opts or {}
    if opts.default_keybindings then
        M.set_default_keybindings()
    end
    if opts.center_width then
        M.center_width = opts.center_width
    end
    vim.g.centerterm_width = M.center_width
    -- Define the command to toggle the centered buffer
    set_vim_commands()
    setup_autocmd()
    -- Enable the centered buffer by default
    vim.cmd("autocmd VimEnter * lua require('centerterm').on_vim_enter()")
end


-- runs on VimEnter: record the real UI width and enable centering
function M.on_vim_enter()
    M.last_columns = vim.o.columns
    M.toggle_center(M.center_width)
end

return M
