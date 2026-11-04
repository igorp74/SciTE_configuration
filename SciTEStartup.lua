--[[
 ====================
  LUA functions for SciTE
 ====================

CHANGE LOG:
-----------------------------
📅 2026-09-30
+ WrapText: hard-wrap selection (or paragraph at caret) to a width
  - keeps blank lines, indentation and comment prefixes (-- // # ; >)
  - UTF-8 aware width, single undo step
  - Strip dialog handler (STRIP_HANDLERS.WrapText); StripExec no longer
    forces SelectAll for handlers listed in STRIP_KEEP_SELECTION

📅 2026-09-28
~ Performance pass:
  - OnChar: pairs table hoisted out of the per-keystroke handler
  - duplicate_lines / duplicate_lines_freq / unique_lines: single-pass counting (was O(n*d))
  - b64enc / b64dec: arithmetic 3-byte/4-char implementation (was bit-string building)
  - align_on_multi: per-line table buffer instead of repeated string concatenation
  - isWordChar: byte lookup table instead of string.char + pattern per character
  - Internal helpers made local (fewer globals, faster lookups)
~ Fixes:
  - get_iso_week_number: late-December dates now return week 1 when appropriate
    (e.g. 2024-12-31 returned 53, is ISO week 1)
  - isWordChar / squeeze: no longer crash on UTF-8 bytes (CharAt is signed)
  - split(): only strips quotes when the value is actually quoted
  - split_words(): no empty lines from zero-length matches
  - transpose_2_line(): escapes single quotes for SQL (O'Brien -> 'O''Brien')
  - stripTrailingSpaces / del_empty_lines wrapped in one undo action
  - OnChar: type-over of an auto-inserted closer; no auto-closing quote inside words (don't)

📅 2026-06-10
~ Various fixes and optimizations (onKey shortcuts)

📅 2026-06-07
+ Function optimization
+ _G.OnKey
+ Fixed SQL Format with sleek on Linux
~ AlignOnMulti - changed parameters declaration for comma
- Pretty Print JSON in Lua. Use only jq related.

📅 2026-04-30
+ Add AlignOnMulti
+ Add FormatTable

📅 2025-05-27
~ Changed time format

📅 2025-03-25
+ get_iso_week_number
+ insert_timestamp (with the new iso-week number)

📅 2025-03-22
+ BASE64 Encode / Decode, Title Case, Insert date (with week number), icons

📅 2023-10-28
+ Split LINE ANALYSIS on 3 new functions (duplicate_lines, duplicate_lines_freq, unique_lines)

--]]

-- Cache hot functions locally to avoid global lookups inside loops
local editor = editor
local string, table, math, os = string, table, math, os
local t_concat, t_sort = table.concat, table.sort
local s_sub, s_find, s_gsub, s_match, s_char, s_byte, s_rep, s_format =
      string.sub, string.find, string.gsub, string.match, string.char, string.byte, string.rep, string.format
local m_floor, m_max = math.floor, math.max

-- 💎💎💎  [HELPER FUNCTIONS START] 💎💎💎

local function is_numeric(x)
    return tonumber(x) ~= nil
end

-- Byte lookup table for [%w_$]; built once
local WORD_BYTES = {}
for b = 0, 255 do
    WORD_BYTES[b] = s_find(s_char(b), "^[%w_$]$") ~= nil
end

-- editor.CharAt returns a *signed* byte (-128..127); normalise to 0..255
local function isWordChar(c)
    return WORD_BYTES[c % 256]
end

-- Trim leading and trailing whitespace
function trim(s)
    return s_match(s, "^%s*(.-)%s*$") or ""
end

-- Split text into lines (handles \n and \r\n)
local function lines(str)
    local t, n = {}, 0
    local i, lstr = 1, #str
    while i <= lstr do
        local x, y = s_find(str, "\r?\n", i)
        if not x then break end
        n = n + 1
        t[n] = s_sub(str, i, x - 1)
        i = y + 1
    end
    if i <= lstr then t[n + 1] = s_sub(str, i) end
    return t
end

-- Split a line on a plain (non-pattern) separator
function parseCSVLine(line, sep)
    local result, n, from = {}, 0, 1
    while true do
        local start, finish = s_find(line, sep, from, true)
        n = n + 1
        if not start then
            result[n] = s_sub(line, from)
            return result
        end
        result[n] = s_sub(line, from, start - 1)
        from = finish + 1
    end
end

-- Run shell command and collect output
local function cmd_output(cmd, param_string)
    local handle = io.popen(s_format("%s %s", cmd, param_string or ""))
    if not handle then return "" end
    local out = handle:read("*a")
    handle:close()
    return out
end

function replaceOrInsert(text)
    if editor.SelectionStart ~= editor.SelectionEnd then
        editor:ReplaceSel(text)
    else
        editor:AddText(text)
    end
end

local function pairsByKeys(t, f)
    local a, n = {}, 0
    for k in pairs(t) do n = n + 1; a[n] = k end
    t_sort(a, f)
    local i = 0
    return function()
        i = i + 1
        local k = a[i]
        if k ~= nil then return k, t[k] end
    end
end

function GetCurrentWord()
    if editor.SelectionStart ~= editor.SelectionEnd then
        return editor:GetSelText()
    end
    local beginPos = editor.CurrentPos
    local endPos   = beginPos
    while beginPos > 0 and isWordChar(editor.CharAt[beginPos - 1]) do
        beginPos = beginPos - 1
    end
    local len = editor.Length
    while endPos < len and isWordChar(editor.CharAt[endPos]) do
        endPos = endPos + 1
    end
    return editor:textrange(beginPos, endPos)
end

function squeeze(char)
    local pos = editor.CurrentPos - 1
    if not char then char = editor.CharAt[pos] end
    local s, e = pos, pos
    while s >= 0 and editor.CharAt[s] == char do s = s - 1 end
    while editor.CharAt[e] == char do e = e + 1 end
    editor:SetSel(s + 1, e)
    editor:ReplaceSel(s_char(char % 256))
end

local function tchelper(first, rest)
    return first:upper() .. rest:lower()
end

-- ISO-8601 week number (Monday-based, week 1 contains the first Thursday)
local function weeks_in_year(y)
    local function p(x) return (x + m_floor(x / 4) - m_floor(x / 100) + m_floor(x / 400)) % 7 end
    return (p(y) == 4 or p(y - 1) == 3) and 53 or 52
end

function get_iso_week_number(year, month, day)
    year, month, day = tonumber(year), tonumber(month), tonumber(day)
    local d    = os.date("*t", os.time{ year = year, month = month, day = day, hour = 12 })
    local wday = (d.wday + 5) % 7 + 1          -- Mon=1 .. Sun=7
    local week = m_floor((d.yday - wday + 10) / 7)
    if week < 1 then
        return weeks_in_year(year - 1)
    elseif week > weeks_in_year(year) then
        return 1
    end
    return week
end

-- Escape a string for use as a Lua pattern
local function escapeForPattern(s)
    return (s_gsub(s, "([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

local function trim_ws(s)                     -- faster than two gsubs
    return s_match(s, "^%s*(.-)%s*$")
end

-- Shared: selection -> lines + whether it ended with a newline
local function sel_lines()
    local sel = editor:GetSelText()
    if #sel == 0 then return nil end
    return lines(sel), s_find(sel, "\n$") ~= nil
end

-- Shared: count occurrences of each line, preserving first-seen order
local function count_lines(buf)
    local count, order, n = {}, {}, 0
    for i = 1, #buf do
        local v = buf[i]
        local c = count[v]
        if c then
            count[v] = c + 1
        else
            count[v] = 1
            n = n + 1
            order[n] = v
        end
    end
    return count, order
end

-- 💎💎💎  [HELPER FUNCTIONS END] 💎💎💎


-- 🚀  [INSERT DATE]
function insert_short_timestamp()
    replaceOrInsert(os.date("%Y-%m-%d %H:%M:%S"))
end

function insert_timestamp()
    replaceOrInsert(os.date("%a, %Y-%m-%d %H:%M:%S"))
end

-- With custom weekday and month names (locale-independent)
local MONTHS   = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }
local WEEKDAYS = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }

function get_timestamp()
    local d = os.date("*t")
    replaceOrInsert(s_format("%04d-%s-%02d | W%02d-%s | %02d:%02d:%02d",
        d.year, MONTHS[d.month], d.day,
        get_iso_week_number(d.year, d.month, d.day), WEEKDAYS[d.wday],
        d.hour, d.min, d.sec))
end

-- 🚀 [MARK CURRENT WORD]
function clearOccurrences()
    scite.SendEditor(SCI_SETINDICATORCURRENT, 0)
    scite.SendEditor(SCI_INDICATORCLEARRANGE, 0, editor.Length)
end

function markOccurrences()
    if editor.SelectionStart == editor.SelectionEnd then return end
    clearOccurrences()
    scite.SendEditor(SCI_INDICSETSTYLE, 0, INDIC_ROUNDBOX)
    scite.SendEditor(SCI_INDICSETFORE, 0, 255)
    local txt = GetCurrentWord()
    if #txt == 0 then return end
    local s, e = editor:findtext(txt, SCFIND_WHOLEWORD, 0)
    while s do
        scite.SendEditor(SCI_INDICATORFILLRANGE, s, e - s)
        s, e = editor:findtext(txt, SCFIND_WHOLEWORD, e)
    end
end

-- 🚀 [SORT SELECTED TEXT]
local function sort_selection(cmp)
    local buf, eol = sel_lines()
    if not buf then return end
    t_sort(buf, cmp)
    editor:ReplaceSel(t_concat(buf, "\n") .. (eol and "\n" or ""))
end

function sort_text()         sort_selection() end
function sort_text_reverse() sort_selection(function(a, b) return a > b end) end

-- 🚀 [REMOVE DUPLICATES]
function remove_duplicates()
    local buf, eol = sel_lines()
    if not buf then return end
    local _, order = count_lines(buf)
    editor:ReplaceSel(t_concat(order, "\n") .. (eol and "\n" or ""))
end

-- 🚀 [ LINE ANALYSIS ]
-- Show only duplicate lines
function duplicate_lines()
    local buf = sel_lines()
    if not buf then return end
    local count, order = count_lines(buf)
    local dup, n = {}, 0
    for i = 1, #order do
        local v = order[i]
        if count[v] > 1 then n = n + 1; dup[n] = v end
    end
    t_sort(dup)
    print('⚖ Duplicates: ' .. n)
    print('--------------------------------')
    print(t_concat(dup, "\n"))
end

-- Show only duplicate lines with frequencies
function duplicate_lines_freq()
    local buf = sel_lines()
    if not buf then return end
    local count = count_lines(buf)
    local out, n = {}, 0
    for key, value in pairsByKeys(count) do
        if value > 1 then
            n = n + 1
            out[n] = key .. "\t\t(" .. value .. ")"
        end
    end
    print('⚖ Duplicates: ' .. n)
    print('--------------------------------')
    print(t_concat(out, "\n"))
end

-- Show purely unique lines (lines that occur exactly once)
function unique_lines()
    local buf = sel_lines()
    if not buf then return end
    local count, order = count_lines(buf)
    local unq, n = {}, 0
    for i = 1, #order do
        local v = order[i]
        if count[v] == 1 then n = n + 1; unq[n] = v end
    end
    t_sort(unq)
    print('👍 Genuinely unique: ' .. n)
    print('-------------------------------')
    print(t_concat(unq, "\n"))
end

-- 🚀 [TRANSPOSE TO LINE]
-- Plain
function tran_2_line()
    editor:ReplaceSel(t_concat(lines(editor:GetSelText()), " "))
end

-- For API description (with CR)
function trans_2_line()
    local sel = editor:GetSelText()
    local out = t_concat(lines(sel), "\\n")
    if s_find(sel, "\n$") then out = out .. "\n" end
    editor:ReplaceSel(out)
end

-- FOR SQL: distinct values, quoted unless numeric
function transpose_2_line()
    local sel = editor:GetSelText()
    local buf = lines(sel)
    local seen, res, n = {}, {}, 0
    for i = 1, #buf do
        local v = buf[i]
        if not seen[v] then
            seen[v] = true
            n = n + 1
            res[n] = is_numeric(v) and v or ("'" .. s_gsub(v, "'", "''") .. "'")
        end
    end
    local out = t_concat(res, ", ")
    if s_find(sel, "\n$") then out = out .. "\n" end
    editor:ReplaceSel(out)
end

-- 🚀 [SPLIT VALUES]
-- Split words (one per line)
function split_words()
    local tbl, n = {}, 0
    for w in editor:GetSelText():gmatch("%S+") do
        n = n + 1
        tbl[n] = w
    end
    if n > 0 then editor:ReplaceSel(t_concat(tbl, "\n") .. "\n") end
end

-- Split CSV for SQL: 'a', 'b', 3  ->  one value per line, quotes removed
function split()
    local parts = parseCSVLine(editor:GetSelText(), ",")
    for i = 1, #parts do
        local v = trim(parts[i])
        parts[i] = s_match(v, "^'(.*)'$") or s_match(v, '^"(.*)"$') or v
    end
    editor:ReplaceSel(t_concat(parts, "\n") .. "\n")
end

-- 🚀 [TABS TO SPACES]
function tabs_to_spaces_obey_tabstop()
    editor:BeginUndoAction()
    for m in editor:match("[\\t][\\t ]*", SCFIND_REGEXP) do
        local c1 = scite.SendEditor(SCI_GETCOLUMN, m.pos)
        local c2 = scite.SendEditor(SCI_GETCOLUMN, m.pos + m.len)
        m:replace(s_rep(' ', c2 - c1))
    end
    editor:EndUndoAction()
end

-- 🚀 [ENCLOSE BRACES AUTOMATICALLY]
local last_start    = 0
local had_selection = false

-- Built once, not on every keystroke
local WRAP_PAIRS = {
    ["("] = ")", ["["] = "]", ["{"] = "}", ["'"] = "'", ['"'] = '"',
}
local CLOSERS = { [")"] = true, ["]"] = true, ["}"] = true, ["'"] = true, ['"'] = true }

-- 1. Hidden shortcuts + remember selection before a key is processed
function _G.OnKey(key, shift, ctrl, alt)
    if ctrl or alt then
        if not shift then
            local comma = (key == 188 or key == 44)
            if ctrl and alt then
                if key == 190 or key == 46 then IncrementNumberLeft(); return true end  -- Ctrl+Alt+.
                if comma then DecrementNumberLeft(); return true end                    -- Ctrl+Alt+,
            elseif ctrl then
                if comma then markOccurrences(); return true end                         -- Ctrl+,
                if key == 74 then join_lines(); return true end                          -- Ctrl+J
            else
                if comma then clearOccurrences(); return true end                        -- Alt+,
            end
        end
        return false
    end

    local s = editor.SelectionStart
    had_selection = s ~= editor.SelectionEnd
    if had_selection then last_start = s end
    return false
end

-- 2. Wrap selection / auto-close / type-over
function _G.OnChar(char)
    local pos = editor.CurrentPos

    -- Type-over: typing a closer right before the same auto-inserted closer
    if not had_selection and CLOSERS[char] and editor.CharAt[pos] == s_byte(char) then
        editor:DeleteRange(pos, 1)
        return true
    end

    local close = WRAP_PAIRS[char]
    if not close then return false end

    -- CASE A: wrap the selection that was replaced by the typed char
    if had_selection then
        had_selection = false
        editor:BeginUndoAction()
        editor:SetSel(last_start, last_start + #char)
        editor:Undo()
        local sel_text = editor:GetSelText()
        editor:ReplaceSel(char .. sel_text .. close)
        editor:SetSel(last_start + #char, last_start + #char + #sel_text)
        editor:EndUndoAction()
        return true
    end

    -- CASE B: don't auto-close a quote typed straight after a word char (don't, it's)
    if (char == "'" or char == '"') and pos > 1 and isWordChar(editor.CharAt[pos - 2]) then
        return false
    end

    editor:InsertText(pos, close)
    return false
end

-- 🚀[JOIN LINES]
function join_lines()
    editor:BeginUndoAction()
    editor:LineEnd()
    editor:Clear()
    editor:AddText(' ')
    squeeze()
    editor:EndUndoAction()
end

-- 🚀[PRINT FILTER RESULTS]
function print_marked_lines()
    local ml, buf, n = 0, {}, 0
    while true do
        ml = editor:MarkerNext(ml, 2)
        if ml == -1 then break end
        n = n + 1
        buf[n] = editor:GetLine(ml)
        ml = ml + 1
    end
    print(t_concat(buf))
end

-- 🚀[PRINT SELECTED PATTERN]
local function print_matches(re)
    local out, n = {}, 0
    for m in editor:match(re, SCFIND_REGEXP) do
        n = n + 1
        out[n] = editor:textrange(m.pos, m.pos + m.len)
    end
    if n > 0 then print(t_concat(out, "\n")) end
end

function print_selected_patterns()  print_matches(editor:GetSelText() .. "\\w+") end
function print_contained_patterns() print_matches("\\w*" .. editor:GetSelText() .. "\\w*") end
function print_contained_lines()    print_matches(".*" .. editor:GetSelText() .. ".*") end
function print_matched_patterns()   print_matches(editor:GetSelText()) end

-- 🚀 [DELETE EMPTY LINES]
-- Greedy %s* swallows a whole run of blank lines, so one pass is enough
function del_empty_lines()
    local txt = editor:GetText()
    if #txt == 0 then return end
    local new, n = s_gsub(txt, "\n%s*\r?\n", "\n")
    if n > 0 then
        editor:BeginUndoAction()
        editor:SetText(new)
        editor:EndUndoAction()
        editor:GotoPos(0)
    end
end

-- 🚀[STRIP TRAILING SPACES]
function stripTrailingSpaces()
    local count = 0
    editor:BeginUndoAction()
    local fs, fe = editor:findtext("[ \\t]+$", SCFIND_REGEXP)
    while fe do
        count = count + 1
        editor:remove(fs, fe)
        fs, fe = editor:findtext("[ \\t]+$", SCFIND_REGEXP, fs)
    end
    editor:EndUndoAction()
    return count
end

-- 🚀[Alter the number to the left of the cursor by delta]
local function alter_number_left(delta)
    local pos        = editor.CurrentPos
    local line_start = editor:PositionFromLine(editor:LineFromPosition(pos))
    local num_str    = s_match(editor:textrange(line_start, pos), "-?%d+%.?%d*$")
    if not num_str then return end

    local num = tonumber(num_str)
    if not num then return end

    local new_num = num + delta
    if m_floor(num) == num and m_floor(delta) == delta then
        new_num = m_floor(new_num)
    end
    local new_str = tostring(new_num)

    local start_replace = pos - #num_str
    editor:SetSel(start_replace, pos)
    editor:ReplaceSel(new_str)
    editor:GotoPos(start_replace + #new_str)
end

function IncrementNumberLeft() alter_number_left(1)  end
function DecrementNumberLeft() alter_number_left(-1) end

-- 🚀[FIGLETS]
function figlet()
    editor:ReplaceSel(cmd_output("figlet -f Roman", editor:GetSelText()))
end

-- 🚀[BASE64] — arithmetic implementation, works on Lua 5.1–5.4
local B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
local B64_ENC, B64_DEC = {}, {}
for i = 1, 64 do
    local c = s_sub(B64, i, i)
    B64_ENC[i - 1] = c
    B64_DEC[s_byte(c)] = i - 1
end

function b64enc()
    local data = editor:GetSelText()
    local out, n, len = {}, 0, #data
    for i = 1, len, 3 do
        local a, b, c = s_byte(data, i, i + 2)
        local v = a * 65536 + (b or 0) * 256 + (c or 0)
        local c1 = m_floor(v / 262144)
        local c2 = m_floor(v / 4096) % 64
        local c3 = m_floor(v / 64) % 64
        local c4 = v % 64
        n = n + 1
        out[n] = B64_ENC[c1] .. B64_ENC[c2]
              .. (b and B64_ENC[c3] or "=")
              .. (c and B64_ENC[c4] or "=")
    end
    editor:ReplaceSel(t_concat(out))
end

function b64dec()
    local data = s_gsub(editor:GetSelText(), "[^%w%+/]", "")   -- drops '=' and whitespace
    local out, n, len = {}, 0, #data
    for i = 1, len, 4 do
        local a, b, c, d = s_byte(data, i, i + 3)
        a, b = B64_DEC[a], B64_DEC[b]
        if not (a and b) then break end
        c, d = c and B64_DEC[c], d and B64_DEC[d]
        local v = a * 262144 + b * 4096 + (c or 0) * 64 + (d or 0)
        n = n + 1
        if d then
            out[n] = s_char(m_floor(v / 65536), m_floor(v / 256) % 256, v % 256)
        elseif c then
            out[n] = s_char(m_floor(v / 65536), m_floor(v / 256) % 256)
        else
            out[n] = s_char(m_floor(v / 65536))
        end
    end
    editor:ReplaceSel(t_concat(out))
end

function title_case()
    editor:ReplaceSel((s_gsub(editor:GetSelText(), "(%a)([%w_']*)", tchelper)))
end


-- 🚀 [WRAP TEXT TO WIDTH]
-- Width: argument, else property wrap.width, else edge.column, else 80.
-- No selection -> wraps the paragraph around the caret.
local WRAP_PREFIXES = { "%-%-+", "//+", "#+", ";+", ">[> ]*" }
local u8 = utf8                                   -- nil on Lua 5.1/5.2
local U8_CHAR = u8 and u8.charpattern or "."

local function ulen(s)
    return (u8 and u8.len(s)) or #s
end

-- Visible width of a prefix (tabs expanded to the editor's tab width)
local function display_width(s)
    local tw, col = editor.TabWidth, 0
    for ch in s:gmatch(U8_CHAR) do
        if ch == "\t" then col = col + tw - (col % tw) else col = col + 1 end
    end
    return col
end

local function eol_string()
    local m = editor.EOLMode
    if m == 0 then return "\r\n" elseif m == 1 then return "\r" end
    return "\n"
end

local function is_blank(s) return not s_find(s, "%S") end

local function line_text(l)
    return (s_gsub(editor:GetLine(l) or "", "[\r\n]+$", ""))
end

-- "   -- some text" -> "   -- ", "some text"
local function split_prefix(line)
    local ws, rest = s_match(line, "^(%s*)(.*)$")
    for i = 1, #WRAP_PREFIXES do
        local mk = s_match(rest, "^(" .. WRAP_PREFIXES[i] .. "%s*)")
        if mk then return ws .. mk, s_sub(rest, #mk + 1) end
    end
    return ws, rest
end

-- Compare prefixes ignoring spacing after a marker ("--x" vs "-- x")
local function norm_prefix(p)
    if s_find(p, "%S") then return (s_gsub(p, "%s+$", "")) end
    return p
end

local function wrap_paragraph(prefix, words, width, out)
    local avail = m_max(width - display_width(prefix), 1)
    local cur, nc, len = {}, 0, 0
    for i = 1, #words do
        local w  = words[i]
        local wl = ulen(w)
        if len > 0 and len + 1 + wl > avail then
            out[#out + 1] = prefix .. t_concat(cur, " ")
            cur, nc, len = {}, 0, 0
        end
        nc = nc + 1
        cur[nc] = w
        len = len + (len > 0 and 1 or 0) + wl
    end
    if nc > 0 then out[#out + 1] = prefix .. t_concat(cur, " ") end
end

function WrapText(arg)
    local width = tonumber(arg) or tonumber(props["wrap.width"])
               or tonumber(props["edge.column"]) or 80
    if width < 1 then width = 80 end

    local selStart, selEnd = editor.SelectionStart, editor.SelectionEnd
    local l1, l2
    if selStart == selEnd then
        local cur = editor:LineFromPosition(selStart)
        if is_blank(line_text(cur)) then return end
        l1, l2 = cur, cur
        while l1 > 0 and not is_blank(line_text(l1 - 1)) do l1 = l1 - 1 end
        while l2 < editor.LineCount - 1 and not is_blank(line_text(l2 + 1)) do l2 = l2 + 1 end
    else
        l1 = editor:LineFromPosition(selStart)
        l2 = editor:LineFromPosition(selEnd)
        -- selection ending at column 0 doesn't include that line
        if l2 > l1 and selEnd == editor:PositionFromLine(l2) then l2 = l2 - 1 end
    end

    local startPos = editor:PositionFromLine(l1)
    local endPos   = editor.LineEndPosition[l2]
    local src      = lines(editor:textrange(startPos, endPos) .. "\n")  -- "\n" keeps a trailing empty line

    local out, words, paraPrefix = {}, {}, nil
    local function flush()
        if paraPrefix and #words > 0 then wrap_paragraph(paraPrefix, words, width, out) end
        paraPrefix, words = nil, {}
    end

    for i = 1, #src do
        local text = src[i]
        local prefix, body = split_prefix(text)
        if is_blank(body) then
            flush()
            out[#out + 1] = (s_gsub(text, "%s+$", ""))      -- keep paragraph break
        else
            if paraPrefix and norm_prefix(paraPrefix) ~= norm_prefix(prefix) then flush() end
            paraPrefix = paraPrefix or prefix
            for w in body:gmatch("%S+") do words[#words + 1] = w end
        end
    end
    flush()

    editor:BeginUndoAction()
    editor:SetSel(startPos, endPos)
    editor:ReplaceSel(t_concat(out, eol_string()))
    editor:EndUndoAction()
end


-- 🚀 [SciTE Strips]

function align_csv(opts)
    if editor.SelectionStart == editor.SelectionEnd then editor:SelectAll() end
    local str = editor:GetSelText()
    if #str == 0 then return end

    opts = opts or {}
    local delim      = opts.delim or "|"
    local gap        = opts.gap or 1
    local alignRight = opts.alignRight or false
    local outerPipes = opts.outerPipes
    local space      = s_rep(" ", gap)

    local rows, nr = {}, 0
    for line in str:gmatch("[^\r\n]+") do
        if s_find(line, "%S") then nr = nr + 1; rows[nr] = line end
    end
    if nr == 0 then return end

    local dp = escapeForPattern(delim)
    if outerPipes == nil then
        outerPipes = s_find(rows[1], "^%s*" .. dp) ~= nil and s_find(rows[1], dp .. "%s*$") ~= nil
    end

    local table2d, maxCols = {}, 0
    for i = 1, nr do
        local trimmed = trim_ws(rows[i])
        -- remove one leading and one trailing delimiter
        trimmed = s_gsub(s_gsub(trimmed, "^" .. dp, ""), dp .. "$", "")
        local cells = parseCSVLine(trimmed, delim)
        for j = 1, #cells do cells[j] = trim_ws(cells[j]) end
        table2d[i] = cells
        if #cells > maxCols then maxCols = #cells end
    end

    local colWidths = {}
    for c = 1, maxCols do colWidths[c] = 0 end
    for i = 1, nr do
        local row = table2d[i]
        for c = 1, #row do
            local w = #row[c]
            if w > colWidths[c] then colWidths[c] = w end
        end
    end

    local outLines = {}
    local sep = space .. delim .. space
    local trim_tail = not outerPipes and not alignRight
    for i = 1, nr do
        local row, parts = table2d[i], {}
        for c = 1, maxCols do
            local cell = row[c] or ""
            local pad  = s_rep(" ", colWidths[c] - #cell)
            parts[c] = alignRight and (pad .. cell) or (cell .. pad)
        end
        local line = t_concat(parts, sep)
        if outerPipes then
            line = delim .. space .. line .. space .. delim
        elseif trim_tail then
            line = s_match(line, "^(.-)%s*$")
        end
        outLines[i] = line
    end

    editor:ReplaceSel(t_concat(outLines, "\n"))
end


-- 🚀 Aligning text in columns on multiple delimiters
local PATTERN_SPECIALS = "^$()%.[]*+-?"

local function buildCaseInsensitivePattern(s)
    local out = {}
    for i = 1, #s do
        local ch = s_sub(s, i, i)
        if s_find(ch, "%a") then
            out[i] = "[" .. ch:lower() .. ch:upper() .. "]"
        elseif s_find(PATTERN_SPECIALS, ch, 1, true) then
            out[i] = "%" .. ch
        else
            out[i] = ch
        end
    end
    return t_concat(out)
end

function align_on_multi(delimiters, opts)
    local str = editor:GetSelText()
    if #str == 0 then
        print("align_on_multi: no selection")
        return
    end

    opts = opts or {}
    local spacing    = opts.spacing or 1
    local alignRight = opts.alignRight
    if alignRight == nil then alignRight = _G.alignRight or false end

    if type(delimiters) == "string" then delimiters = { delimiters } end
    local numSlots = #delimiters
    local gap = s_rep(" ", spacing)

    -- Longest delimiters first so "<=" wins over "<"
    local matchOrder = {}
    for i = 1, numSlots do matchOrder[i] = delimiters[i] end
    t_sort(matchOrder, function(a, b) return #a > #b end)

    local slotOf, compiled = {}, {}
    for i = 1, numSlots do
        local d = matchOrder[i]
        slotOf[d:upper()] = i
        compiled[i] = {
            raw     = d,
            pattern = buildCaseInsensitivePattern(d),
            word    = s_find(d, "^[%w_]+$") ~= nil,
        }
    end

    local function findNext(line, fromPos)
        local bestS, bestE, bestRaw
        local len = #line
        for i = 1, #compiled do
            local c = compiled[i]
            local s, e = s_find(line, c.pattern, fromPos)
            if c.word then
                while s do
                    local okB = s == 1   or not s_find(line, "^[%w_]", s - 1)
                    local okA = e == len or not s_find(line, "^[%w_]", e + 1)
                    if okB and okA then break end
                    s, e = s_find(line, c.pattern, e + 1)
                end
            end
            if s and (not bestS or s < bestS or (s == bestS and e > bestE)) then
                bestS, bestE, bestRaw = s, e, c.raw
            end
        end
        return bestS, bestE, bestRaw
    end

    local colMaxWidths, lineData, nl = {}, {}, 0

    local function setSeg(segs, slot, text)
        segs[slot] = text
        local w = #text
        if w > (colMaxWidths[slot] or 0) then colMaxWidths[slot] = w end
    end

    for line in str:gmatch("[^\r\n]+") do
        local indent, rest = s_match(line, "^(%s*)(.*)$")
        local segments, delimsHit = {}, {}
        local cursor, pos, lastSlot = 1, 1, 0

        while true do
            local s, e, raw = findNext(rest, pos)
            if not s then break end
            local slot = slotOf[raw:upper()]
            if slot and slot > lastSlot then
                -- text before this delimiter belongs to the column of the previous hit
                setSeg(segments, lastSlot == 0 and 1 or slot, trim_ws(s_sub(rest, cursor, s - 1)))
                delimsHit[slot] = s_sub(rest, s, e)
                cursor, lastSlot = e + 1, slot
            end
            pos = e + 1
        end

        setSeg(segments, lastSlot + 1, trim_ws(s_sub(rest, cursor)))

        nl = nl + 1
        lineData[nl] = { indent = indent, segments = segments, delimsHit = delimsHit }
    end

    local delimWidthAt = {}
    for slot = 1, numSlots do
        local w = 0
        for i = 1, nl do
            local d = lineData[i].delimsHit[slot]
            if d and #d > w then w = #d end
        end
        delimWidthAt[slot] = w
    end

    local aligned = {}
    for i = 1, nl do
        local data = lineData[i]
        local buf, n = { data.indent }, 1

        for slot = 1, numSlots + 1 do
            local content = data.segments[slot] or ""
            local pad     = s_rep(" ", (colMaxWidths[slot] or 0) - #content)
            n = n + 1
            if alignRight then
                buf[n] = pad .. content
            elseif slot <= numSlots then
                buf[n] = content .. pad
            else
                buf[n] = content                       -- tail: no trailing pad
            end

            local dw = delimWidthAt[slot]
            if dw and dw > 0 then
                local dt = data.delimsHit[slot] or ""
                n = n + 1
                buf[n] = gap .. dt .. s_rep(" ", dw - #dt) .. gap
            end
        end

        aligned[i] = s_match(t_concat(buf), "^(.-)%s*$")
    end

    editor:ReplaceSel(t_concat(aligned, "\n"))
end

-- 🚀 [Universal Strips Wrapper]
function OnClear()
    scite.StripShow("")
end

function StripDlg(args)
    local t = {}
    for k, v in args:gmatch("(%w+)=([^ ]+)") do t[k] = v end

    if not t.func then
        print("Invalid call")
        return
    end
    StripFunc = t.func
    local dlg = t.dlg or ("'" .. t.func .. "'(&Cancel)")
    scite.StripShow((s_gsub(dlg, '\\n', '\n')))
end

function OnStrip(control, change)
    if change == 1 then StripExec(scite.StripValue(1)) end
end

local COMMA_ESC = "\0COMMA\0"

-- Pull "--flag=value" style options out of a string
local function take_num(val, pat, setter)
    return (s_gsub(val, pat, function(n) setter(tonumber(n)); return "" end))
end

local STRIP_HANDLERS = {}

STRIP_HANDLERS.AlignOnMulti = function(val)
    local opts = { spacing = 1, alignRight = false }
    val = take_num(val, "%-%-gap=(%d+)", function(n) opts.spacing = n end)
    val = take_num(val, "%-g=(%d+)",     function(n) opts.spacing = n end)
    val = s_gsub(val, "%-%-right",       function() opts.alignRight = true; return "" end)
    val = s_gsub(val, "%-r%f[%s\0]",     function() opts.alignRight = true; return "" end)
    val = s_gsub(trim_ws(val), "\\,", COMMA_ESC)

    local delims, n = {}, 0
    for d in (val .. ","):gmatch("([^,]*),") do
        d = s_gsub(trim_ws(d), COMMA_ESC, ",")
        if #d > 0 then n = n + 1; delims[n] = d end
    end
    align_on_multi(delims, opts)
end

STRIP_HANDLERS.AlignCSV = function(val)
    local opts = { delim = "|", gap = 1, alignRight = false }
    val = s_gsub(val, "\\,", COMMA_ESC)
    val = s_gsub(val, "%-d=(%S+)", function(d) opts.delim = s_gsub(d, COMMA_ESC, ","); return "" end)
    val = take_num(val, "%-%-gap=(%d+)", function(n) opts.gap = n end)
    val = take_num(val, "%-g=(%d+)",     function(n) opts.gap = n end)
    val = s_gsub(val, "%-%-no%-outer",   function() opts.outerPipes = false; return "" end)  -- before --outer
    val = s_gsub(val, "%-%-outer",       function() opts.outerPipes = true;  return "" end)
    val = s_gsub(val, "%-%-right",       function() opts.alignRight = true;  return "" end)
    val = s_gsub(val, "%-r%f[%s\0]",     function() opts.alignRight = true;  return "" end)

    local remainder = trim_ws((s_gsub(val, COMMA_ESC, ",")))
    if #remainder > 0 and opts.delim == "|" then opts.delim = remainder end
    align_csv(opts)
end

STRIP_HANDLERS.RegExMatch = function(val)
    if print_regex_match then
        print_regex_match(val)
    else
        print_matches(val)          -- fallback: print_regex_match is not defined in this file
    end
end

STRIP_HANDLERS.WrapText = function(val)
    WrapText(trim_ws(val))
end

-- Handlers that decide for themselves what to do without a selection
local STRIP_KEEP_SELECTION = { WrapText = true }

function StripExec(val)
    if not STRIP_KEEP_SELECTION[StripFunc] and editor.SelectionStart == editor.SelectionEnd then
        editor:SelectAll()
    end
    local handler = STRIP_HANDLERS[StripFunc]
    if handler then handler(val) end
end

function transposeText()
    local sel = editor:GetSelText()
    if #sel == 0 then
        print("No text selected!")
        return
    end

    local rows, nr, colCount = {}, 0, 0
    for line in sel:gmatch("[^\r\n]+") do
        local row, n = {}, 0
        for el in line:gmatch("%S+") do n = n + 1; row[n] = el end
        if n > 0 then
            nr = nr + 1
            rows[nr] = row
            if n > colCount then colCount = n end    -- widest row, not just the first
        end
    end
    if nr == 0 then return end

    local out = {}
    for i = 1, colCount do
        local newRow = {}
        for j = 1, nr do newRow[j] = rows[j][i] or "" end
        out[i] = t_concat(newRow, " ")
    end
    editor:ReplaceSel(t_concat(out, "\n"))
end

function align_columns()
    local str = editor:GetSelText()
    if #str == 0 then return end

    local gap, alignRight = " ", false

    local table2d, nr, colWidths = {}, 0, {}
    for line in str:gmatch("[^\r\n]+") do
        local words, n = {}, 0
        for w in line:gmatch("%S+") do
            n = n + 1
            words[n] = w
            if #w > (colWidths[n] or 0) then colWidths[n] = #w end
        end
        if n > 0 then nr = nr + 1; table2d[nr] = words end
    end
    if nr == 0 then return end

    local outLines = {}
    for i = 1, nr do
        local row, parts = table2d[i], {}
        local last = #row
        for c = 1, last do
            local w, width = row[c], colWidths[c]
            if alignRight then
                parts[c] = s_rep(" ", width - #w) .. w
            elseif c == last then
                parts[c] = w
            else
                parts[c] = w .. s_rep(" ", width - #w)
            end
        end
        outLines[i] = t_concat(parts, gap)
    end
    editor:ReplaceSel(t_concat(outLines, "\n"))
end
