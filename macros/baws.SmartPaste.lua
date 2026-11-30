-- Copyright (c) 2026, McBaws
--
-- Permission to use, copy, modify, and distribute this software for any
-- purpose with or without fee is hereby granted, provided that the above
-- copyright notice and this permission notice appear in all copies.
--
-- THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
-- WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
-- MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
-- ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
-- WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
-- ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
-- OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.

script_name = "SmartPaste"
script_description = "Paste plain text over lines without losing their tags, or paste the times of other lines"
script_author = "McBaws"
script_namespace = "baws.SmartPaste"
script_version = "1.2.0"

local clipboard = require("aegisub.clipboard")

local havedc, DependencyControl = pcall(require, "l0.DependencyControl")
local dep
if havedc then
    dep = DependencyControl{
        feed = "https://raw.githubusercontent.com/McBaws/Aegisub-Scripts/stable/DependencyControl.json",
    }
end

-- text gets handled as a list of "chars": one utf-8 char each, except \N \n \h which count as one

local BREAKS = {["\\N"] = true, ["\\n"] = true}
-- anything that separates words
local SPACES = {[" "] = true, ["\t"] = true, ["\\N"] = true, ["\\n"] = true, ["\\h"] = true,
    ["\194\160"] = true, ["\227\128\128"] = true}
-- spaces that get eaten around a line break that's put back in
local PLAIN_SPACES = {[" "] = true, ["\t"] = true}

local PUNCT = {}
for c in ("“ ” ‘ ’ … — – 「 」 『 』 、 。 ！ ？ ， ： ； （ ） « » ・ ～ ♪"):gmatch("%S+") do PUNCT[c] = true end

-- what a word can end on, closing quotes and brackets are skipped first
local CLOSERS = {}
for c in ([[" ' ) ] ” ’ 」 』 ） »]]):gmatch("%S+") do CLOSERS[c] = true end
local SENTENCE = {}
for c in (". ! ? … 。 ！ ？"):gmatch("%S+") do SENTENCE[c] = true end
local CLAUSE = {}
for c in (", ; : — – - 、 ， ： ；"):gmatch("%S+") do CLAUSE[c] = true end
local ANY_BREAK = {}
for c in pairs(SENTENCE) do ANY_BREAK[c] = true end
for c in pairs(CLAUSE) do ANY_BREAK[c] = true end

local function trim(s) return (s:match("^%s*(.-)%s*$")) end

local function message(text)
    aegisub.dialog.display({{class="label", label=(text:gsub("&", "&&")), x=0, y=0}}, {"OK"})
end

local function chars(s)
    local out, i = {}, 1
    while i <= #s do
        local c = s:match("^\\[Nnh]", i) or s:match("^[%z\1-\127\192-\255][\128-\191]*", i) or s:sub(i, i)
        out[#out + 1] = c
        i = i + #c
    end
    return out
end

local function is_punct(c)
    if #c == 1 then return c:match("%p") ~= nil end
    return PUNCT[c] or false
end

-- cjk text has no spaces, so each char there is a word of its own
local function is_cjk(c)
    local b = c:byte(1)
    return #c == 3 and b >= 227 and b <= 237 and not SPACES[c]
end

-- splits the original line into its plain text and the tags sitting in it
-- tags with no text between them become one group, at = how many chars of text come before it
-- if keep_breaks is off, \N is pulled out like a tag and leaves a space in the text so the words
-- around it stay apart
local function parse(text, keep_breaks)
    local plain, groups, open = {}, {}, nil
    local function add(s)
        if not open then
            open = {s = "", at = #plain}
            groups[#groups + 1] = open
        end
        open.s = open.s .. s
    end
    local i = 1
    while i <= #text do
        local e = text:sub(i, i) == "{" and text:find("}", i, true)
        if e then
            add(text:sub(i, e))
            i = e + 1
        else
            local c = chars(text:sub(i, i + 3))[1]
            if BREAKS[c] and not keep_breaks then
                if not (open and open.brk) then plain[#plain + 1] = " " end
                add(c)
                open.brk = true
            else
                plain[#plain + 1] = c
                open = nil
            end
            i = i + #c
        end
    end
    return plain, groups
end

-- words with their position in the text, s = chars before it, e = chars up to its end
local function tokenize(text)
    local toks, start = {}, nil
    local function push(s, e)
        local ch, key, lead, trail = {}, {}, 0, 0
        for k = s + 1, e do ch[#ch + 1] = text[k] end
        while lead < #ch and is_punct(ch[lead + 1]) do lead = lead + 1 end
        while trail < #ch - lead and is_punct(ch[#ch - trail]) do trail = trail + 1 end
        for _, c in ipairs(ch) do
            if not is_punct(c) then key[#key + 1] = c:lower() end
        end
        local raw = table.concat(ch)
        key = table.concat(key)
        toks[#toks + 1] = {s = s, e = e, ch = ch, raw = raw, key = key ~= "" and key or raw, lead = lead, trail = trail}
    end
    for k, c in ipairs(text) do
        if SPACES[c] or is_cjk(c) then
            if start then push(start, k - 1) end
            start = nil
            if not SPACES[c] then push(k - 1, k) end
        elseif not start then
            start = k - 1
        end
    end
    if start then push(start, #text) end
    return toks
end

local function score(a, b)
    if a.raw == b.raw then return 3 end
    if a.key == b.key then return 2 end
    return 0
end

-- lines up the words of both texts. seg[i] says which stretch between tags word i is in
-- goes for, in order: the most matched words, the most stretches that keep at least one word (so a
-- tagged word doesn't lose its tags to a copy of itself elsewhere), then the most exact matches
-- returns the matched pairs, with a pair before the start and one after the end
local function align(A, B, seg)
    local n, m = #A, #B
    local EXACT, COVER = 1, n + 1
    local MATCH = COVER * (n + 1)

    -- c = whether word i's stretch already has a match from an earlier word, this gives it for word i + 1
    local function nextc(i, c)
        if i < n and seg[i + 1] ~= seg[i] then return 0 end
        return c
    end
    local function gain(i, j, c)
        local w = score(A[i], B[j])
        if w == 0 then return nil end
        return MATCH + (w == 3 and EXACT or 0) + (c == 0 and COVER or 0)
    end

    local D = {[0] = {}, [1] = {}}
    for c = 0, 1 do
        for i = 1, n + 1 do
            D[c][i] = {}
            for j = 1, m + 1 do D[c][i][j] = 0 end
        end
    end
    for i = n, 1, -1 do
        for j = m, 1, -1 do
            for c = 0, 1 do
                local best = math.max(D[nextc(i, c)][i + 1][j], D[c][i][j + 1])
                local g = gain(i, j, c)
                if g then best = math.max(best, D[nextc(i, 1)][i + 1][j + 1] + g) end
                D[c][i][j] = best
            end
        end
    end

    local pairs_, match = {{0, 0}}, {}
    local i, j, c = 1, 1, 0
    while i <= n and j <= m do
        local g = gain(i, j, c)
        if g and D[c][i][j] == D[nextc(i, 1)][i + 1][j + 1] + g then
            pairs_[#pairs_ + 1] = {i, j}
            match[i] = j
            c = nextc(i, 1)
            i, j = i + 1, j + 1
        elseif D[c][i][j] == D[nextc(i, c)][i + 1][j] then
            c = nextc(i, c)
            i = i + 1
        else
            j = j + 1
        end
    end
    pairs_[#pairs_ + 1] = {n + 1, m + 1}
    return pairs_, match
end

local function ends_with(tok, set)
    local k = #tok.ch
    while k > 1 and CLOSERS[tok.ch[k]] do k = k - 1 end
    return set[tok.ch[k]] or false
end

-- the unmatched stretch around a boundary (b = words before it). oa..ob are the boundaries of the
-- original's stretch, pa..pb the pasted one's
local function gap(pairs_, b)
    local l, r
    for _, p in ipairs(pairs_) do
        if p[1] <= b then l = p end
        if not r and p[1] >= b + 1 then r = p end
    end
    return l[1], r[1] - 1, l[2], r[2] - 1
end

-- where a boundary between words of the original lands in the pasted text, as words before it
local function map_boundary(b, attach, OT, PT, pairs_)
    local oa, ob, pa, pb = gap(pairs_, b)
    local no, np = ob - oa, pb - pa
    -- nothing removed here: stick to whichever word the tag was touching
    if no == 0 then return attach == "back" and pa or pb end
    if b == oa then return pa end
    if b == ob then return pb end
    -- same number of words swapped out, go word for word
    if no == np then return pa + (b - oa) end
    if np == 0 then return pa end
    -- after a sentence or clause end, go to the matching one in the new text if they line up
    for _, set in ipairs({SENTENCE, CLAUSE, ANY_BREAK}) do
        if ends_with(OT[b], set) then
            local ox, py = {}, {}
            for x = oa + 1, ob - 1 do
                if ends_with(OT[x], set) then ox[#ox + 1] = x end
            end
            for y = pa + 1, pb - 1 do
                if ends_with(PT[y], set) then py[#py + 1] = y end
            end
            if #ox == #py then
                for r, x in ipairs(ox) do
                    if x == b then return py[r] end
                end
            end
        end
    end
    local j = pa + math.floor((b - oa) * np / no + 0.5)
    return math.max(pa, math.min(pb, j))
end

-- a tag inside a word, rel = chars into the word. keeps it next to leading/trailing punctuation
local function within(ot, rel, pt)
    local on, pn = #ot.ch, #pt.ch
    if ot.raw == pt.raw then return rel end
    if ot.lead + ot.trail >= on or pt.lead + pt.trail >= pn then
        return math.floor(rel * pn / on + 0.5)
    end
    if rel <= ot.lead then return math.min(rel, pt.lead) end
    if rel >= on - ot.trail then return pn - math.min(on - rel, pt.trail) end
    local oc, pc = on - ot.lead - ot.trail, pn - pt.lead - pt.trail
    local x = pt.lead + math.floor((rel - ot.lead) * pc / oc + 0.5)
    return math.max(pt.lead, math.min(pn - pt.trail, x))
end

local function boundary_offset(j, attach, PT, plen)
    if attach == "back" then return j > 0 and PT[j].e or 0 end
    return j < #PT and PT[j + 1].s or plen
end

-- where in the pasted text (chars before it) a tag group goes
local function place(g, plain, OT, PT, pairs_, match, plen)
    local k = g.at
    if k == 0 then return 0 end
    if k >= #plain then return plen end

    for t, tok in ipairs(OT) do
        if tok.s < k and k < tok.e then
            local rel = k - tok.s
            local v = match[t]
            if not v then
                local oa, ob, pa, pb = gap(pairs_, t - 1)
                if ob - oa == pb - pa then v = pa + (t - oa) end
            end
            if v then return PT[v].s + within(tok, rel, PT[v]) end
            -- word got replaced by a different number of words, go to whichever end is closer
            if rel * 2 <= #tok.ch then
                return boundary_offset(map_boundary(t - 1, "fwd", OT, PT, pairs_), "fwd", PT, plen)
            end
            return boundary_offset(map_boundary(t, "back", OT, PT, pairs_), "back", PT, plen)
        end
    end

    local b = 0
    for t, tok in ipairs(OT) do
        if tok.e <= k then b = t end
    end
    -- a tag right before a word belongs to it, same for one right after a word
    local attach = "fwd"
    if g.brk then
        attach = "back"
    elseif SPACES[plain[k + 1]] and not SPACES[plain[k]] then
        attach = "back"
    end
    return boundary_offset(map_boundary(b, attach, OT, PT, pairs_), attach, PT, plen)
end

local function assemble(text, groups, offsets)
    local out, gi, skip = {}, 1, false
    for k = 0, #text do
        while gi <= #groups and offsets[gi] == k do
            local g = groups[gi]
            if g.brk then
                -- the break replaces the space it's sitting on
                while #out > 0 and out[#out].space do table.remove(out) end
                skip = true
            end
            out[#out + 1] = {s = g.s}
            gi = gi + 1
        end
        local c = text[k + 1]
        if c and not (skip and PLAIN_SPACES[c]) then
            skip = false
            out[#out + 1] = {s = c, space = PLAIN_SPACES[c]}
        end
    end
    local s = {}
    for i, o in ipairs(out) do s[i] = o.s end
    return table.concat(s)
end

-- tag names, longest first so \fscx isn't read as \fs. some are the same thing under another name
local TAG_NAMES = {}
for n in ([[xbord ybord xshad yshad iclip alpha blur bord clip fade fscx fscy move shad fad fax fay fsp
    frx fry frz pbo pos 1c 2c 3c 4c 1a 2a 3a 4a an be fn fs fe fr a b c i u s q p]]):gmatch("%S+") do
    TAG_NAMES[#TAG_NAMES + 1] = n
end
table.sort(TAG_NAMES, function(x, y) return #x > #y end)
local TAG_ALIAS = {c = "1c", fr = "frz", a = "an", fade = "fad", move = "pos", iclip = "clip"}

-- nil for tags that can show up more than once (\t, karaoke, \r) or that aren't known
local function tag_name(tag)
    local body = tag:sub(2)
    for _, n in ipairs(TAG_NAMES) do
        if body:sub(1, #n) == n then return TAG_ALIAS[n] or n end
    end
end

-- {\fad(0,200)\i1} -> {"\fad(0,200)", "\i1"}, and whatever's before the first \
local function split_tags(inner)
    local first = inner:find("\\", 1, true)
    if not first then return {}, inner end
    local tags, depth, start = {}, 0, first
    for k = first + 1, #inner do
        local c = inner:sub(k, k)
        if c == "(" then
            depth = depth + 1
        elseif c == ")" then
            depth = math.max(0, depth - 1)
        elseif c == "\\" and depth == 0 then
            tags[#tags + 1] = inner:sub(start, k - 1)
            start = k
        end
    end
    tags[#tags + 1] = inner:sub(start)
    return tags, inner:sub(1, first - 1)
end

-- anything in {} that doesn't start with \ is a comment
local function is_tag_block(b) return b:match("^{%s*\\") ~= nil end

-- splits the {} blocks off the front of a line
local function leading_blocks(s)
    local blocks = {}
    while true do
        local b, rest = s:match("^({[^}]*})(.*)$")
        if not b then return blocks, s end
        blocks[#blocks + 1] = b
        s = rest
    end
end

-- puts tags pasted at the start of a line into the line's own first tag block. the pasted ones win
-- over the same tag already there, comments stay in their own blocks after the line's own
local function merge_leading(line, ptags, pcomments)
    local blocks, rest = leading_blocks(line)
    local names = {}
    for _, t in ipairs(ptags) do
        local n = tag_name(t)
        if n then names[n] = true end
    end
    local out, merged = {}, #ptags == 0
    for _, b in ipairs(blocks) do
        if is_tag_block(b) then
            local tags, pre = split_tags(b:sub(2, -2))
            local keep = {}
            for _, t in ipairs(tags) do
                local n = tag_name(t)
                if not (n and names[n]) then keep[#keep + 1] = t end
            end
            if not merged then
                for _, t in ipairs(ptags) do keep[#keep + 1] = t end
                merged = true
            end
            if #keep > 0 or trim(pre) ~= "" then out[#out + 1] = "{" .. pre .. table.concat(keep) .. "}" end
        else
            out[#out + 1] = b
        end
    end
    if not merged then table.insert(out, 1, "{" .. table.concat(ptags) .. "}") end
    for _, c in ipairs(pcomments) do out[#out + 1] = c end
    return table.concat(out) .. rest
end

-- takes line breaks off both ends
local function trim_breaks(s)
    repeat
        local before = s
        s = trim(s):gsub("^\\[Nn]", ""):gsub("\\[Nn]$", "")
    until s == before
    return s
end

-- a tag group with its line breaks taken out
local function strip_breaks(s)
    local out, i = {}, 1
    while i <= #s do
        local e = s:sub(i, i) == "{" and s:find("}", i, true)
        if e then
            out[#out + 1] = s:sub(i, e)
            i = e + 1
        elseif BREAKS[s:sub(i, i + 1)] then
            i = i + 2
        else
            out[#out + 1] = s:sub(i, i)
            i = i + 1
        end
    end
    return table.concat(out)
end

-- a line break that ends up at the start or end of the text, or right next to another one, is dropped.
-- tags stuck to it stay
local function drop_stray_breaks(text, groups, offsets)
    local last
    for i, g in ipairs(groups) do
        if g.brk then
            local k, stray = offsets[i], offsets[i] == 0 or offsets[i] == #text
            if not stray and last then
                stray = true
                for c = last + 1, k do
                    if not SPACES[text[c]] then stray = false end
                end
            end
            if stray then
                groups[i] = {s = strip_breaks(g.s), at = g.at}
            else
                last = k
            end
        end
    end
end

local function paste_plain(orig, new, by_char)
    local text = chars(new)
    local has_breaks = false
    for _, c in ipairs(text) do
        if BREAKS[c] then has_breaks = true end
    end
    local plain, groups = parse(orig, has_breaks)
    if #groups == 0 then return new end

    local offsets = {}
    if by_char then
        for i, g in ipairs(groups) do
            offsets[i] = g.at >= #plain and #text or math.min(g.at, #text)
        end
    else
        local OT, PT = tokenize(plain), tokenize(text)
        -- which stretch between tags each word starts in, line breaks don't count
        local seg = {}
        for t, tok in ipairs(OT) do
            seg[t] = 0
            for _, g in ipairs(groups) do
                if g.at <= tok.s and g.s:find("{", 1, true) then seg[t] = seg[t] + 1 end
            end
        end
        local pairs_, match = align(OT, PT, seg)
        for i, g in ipairs(groups) do
            offsets[i] = place(g, plain, OT, PT, pairs_, match, #text)
        end
    end
    -- tags never swap order
    for i = 1, #offsets do
        offsets[i] = math.max(0, math.min(#text, offsets[i]))
        if i > 1 and offsets[i] < offsets[i - 1] then offsets[i] = offsets[i - 1] end
    end
    drop_stray_breaks(text, groups, offsets)
    return assemble(text, groups, offsets)
end

-- Dialogue: 0,0:12:11.00,0:12:14.21,Default,,0,0,0,,text
-- layer, start, end, style, name, margin l/r/v, effect, then the text. none of the fields before the
-- text can have commas in them, so the text is everything after the 9th one (commas and all)
local TIME = "%s*%d+:%d+:%d+[%.:]%d+%s*"
local MARGIN = "%s*%-?%d+%s*"
local EVENT = "^%s*(%a+):%s*[^,]*," .. TIME .. "," .. TIME .. ",[^,]*,[^,]*,"
    .. MARGIN .. "," .. MARGIN .. "," .. MARGIN .. ",[^,]*,(.*)$"

-- if a whole event line got copied (like copying rows in aegisub), just take its text
local function event_text(s)
    local kind, text = s:match(EVENT)
    if kind == "Dialogue" or kind == "Comment" then return text end
    return s
end

local function paste(orig, new, by_char)
    new = trim(event_text(new))
    local blocks, rest = leading_blocks(new)
    -- tags past the start mean it's already been typeset, so whatever's pasted is what you want
    if rest:find("{[^}]*}") then return new end
    local result = paste_plain(orig, trim_breaks(rest), by_char)
    if #blocks == 0 then return result end

    local ptags, pcomments = {}, {}
    for _, b in ipairs(blocks) do
        if is_tag_block(b) then
            for _, t in ipairs((split_tags(b:sub(2, -2)))) do ptags[#ptags + 1] = t end
        else
            pcomments[#pcomments + 1] = b
        end
    end
    return merge_leading(result, ptags, pcomments)
end

local function clipboard_lines()
    local s = clipboard.get()
    if not s then return {} end
    s = s:gsub("\r\n", "\n"):gsub("\r", "\n")
    local out = {}
    for l in (s .. "\n"):gmatch("([^\n]*)\n") do out[#out + 1] = l end
    while #out > 0 and trim(out[#out]) == "" do table.remove(out) end
    while #out > 0 and trim(out[1]) == "" do table.remove(out, 1) end
    return out
end

local function confirm(text)
    local btn = aegisub.dialog.display({{class="label", label=text, x=0, y=0}},
        {"Paste", "Cancel"}, {ok="Paste", cancel="Cancel"})
    return btn == "Paste"
end

local function run(subs, sel, by_char)
    local texts = clipboard_lines()
    if #texts == 0 then
        message("The clipboard is empty.")
        return
    end

    -- one line goes on every selected line, several go one per line
    local targets = {}
    if #texts == 1 then
        targets = sel
    elseif #sel == 1 then
        -- just one line selected: fill it and the lines after it
        local i = sel[1]
        while #targets < #texts and i <= #subs do
            if subs[i].class == "dialogue" then targets[#targets + 1] = i end
            i = i + 1
        end
        if #targets < #texts and not confirm(("The clipboard has %d lines, but there are only %d lines left."
            .. "\nPaste the first %d?"):format(#texts, #targets, #targets)) then return end
    else
        for k = 1, math.min(#sel, #texts) do targets[k] = sel[k] end
        if #sel ~= #texts and not confirm(("The clipboard has %d lines, but %d lines are selected."
            .. "\nPaste the first %d?"):format(#texts, #sel, #targets)) then return end
    end

    for k, i in ipairs(targets) do
        local line = subs[i]
        if line.class == "dialogue" then
            line.text = paste(line.text, texts[#texts == 1 and 1 or k], by_char)
            subs[i] = line
        end
    end
    aegisub.set_undo_point(script_name)
    if #texts > 1 and #targets > 0 then return targets, targets[1] end
end

-------------------------------------------------------------------------------------------------------
-- Paste Times: copies the times of whole lines on the clipboard over the selected lines. the two sides
-- don't have to be split the same way. lines get lined up by time and text into groups, and inside a
-- group only the earliest start and the latest end change, every other time stays as it is.
-- the text is never touched and no lines are added or removed
-------------------------------------------------------------------------------------------------------

local TIME_FIELD = "%s*(%d+:%d+:%d+[%.:]%d+)%s*"
local FULL_EVENT = "^%s*(%a+):%s*[^,]*," .. TIME_FIELD .. "," .. TIME_FIELD .. ",([^,]*),([^,]*),"
    .. MARGIN .. "," .. MARGIN .. "," .. MARGIN .. ",[^,]*,(.*)$"

local function parse_time(s)
    local h, m, sec, frac = s:match("(%d+):(%d+):(%d+)[%.:](%d+)")
    return ((tonumber(h) * 60 + tonumber(m)) * 60 + tonumber(sec)) * 1000
        + math.floor(tonumber(frac) * 10 ^ (3 - #frac) + 0.5)
end

local function fmt_time(ms)
    local cs = math.floor(ms / 10 + 0.5)
    return ("%d:%02d:%02d.%02d"):format(math.floor(cs / 360000), math.floor(cs / 6000) % 60,
        math.floor(cs / 100) % 60, cs % 100)
end

local function parse_event(s)
    local kind, a, b, style, actor, text = s:match(FULL_EVENT)
    if kind ~= "Dialogue" and kind ~= "Comment" then return nil end
    return {comment = kind == "Comment", s = parse_time(a), e = parse_time(b), style = trim(style), actor = actor,
        text = text}
end

-- words that say nothing about which line is which
local STOP = {}
for w in ([[the and you your you're are was were for that that's this with have has had but not what all
    can will it's i'm its they them their there then than our out who how why get got just too yes yeah
    don't can't she her his him he's she's we're they're were well now one]]):gmatch("%S+") do STOP[w] = true end

local function plain_text(text)
    local s = text:gsub("{[^}]*}", ""):gsub("\\[Nnh]", " "):gsub("\226\128\153", "'"):lower():gsub("%s+", " ")
    return trim(s)
end

local function text_words(plain)
    local out = {}
    for w in plain:gmatch("[%w'\128-\255]+") do
        w = w:gsub("^'+", ""):gsub("'+$", "")
        if (#w >= 3 or w:match("%d")) and not STOP[w] then out[#out + 1] = w end
    end
    return out
end

local function display_text(text, len)
    local s = trim(text:gsub("{[^}]*}", ""):gsub("\\[Nnh]", " "):gsub("%s+", " "))
    if #chars(s) > len then
        local c = chars(s)
        s = table.concat(c, "", 1, len - 1) .. "…"
    end
    return (s:gsub("&", "&&"))
end

local function count_words(list)
    local c = {}
    for _, w in ipairs(list) do c[w] = (c[w] or 0) + 1 end
    return c
end

local function dice(a, b)
    if #a + #b == 0 then return 0 end
    local c, common = count_words(b), 0
    for _, w in ipairs(a) do
        if (c[w] or 0) > 0 then
            c[w] = c[w] - 1
            common = common + 1
        end
    end
    return 2 * common / (#a + #b)
end

-- how many of own's words found no partner in other but do show up in the neighbouring lines: a sign
-- the group has its edge in the wrong place
-- only neighbours close in time count, and a line of one or two words can't say much
local function leak(own, other, neighbours)
    if #own == 0 then return 0 end
    local c, near, n = count_words(other), {}, 0
    for _, u in ipairs(neighbours) do
        for _, w in ipairs(u.words) do near[w] = true end
    end
    for _, w in ipairs(own) do
        if (c[w] or 0) > 0 then
            c[w] = c[w] - 1
        elseif near[w] then
            n = n + 1
        end
    end
    return n / #own * math.min(1, #own / 3)
end

local function near_units(units, before, after, s, e)
    local out = {}
    if units[before] and units[before].e > s - 2000 then out[#out + 1] = units[before] end
    if units[after] and units[after].s < e + 2000 then out[#out + 1] = units[after] end
    return out
end

-- a group can't have a long pause inside it on either side
local MAX_GAP = 2000
local function has_gap(units, from, n)
    local e = units[from].e
    for k = from + 1, from + n - 1 do
        if units[k].s - e > MAX_GAP then return true end
        e = math.max(e, units[k].e)
    end
    return false
end

local function overlap(a1, a2, b1, b2)
    return math.max(0, math.min(a2, b2) - math.max(a1, b1))
end

-- lines that belong together and always move as one: the same times (layers, two people saying the
-- same thing), or the same text running on (reveals, stacked copies, a line cut in two at a scene change)
local function make_units(lines)
    local ls = {}
    for k, l in ipairs(lines) do ls[k] = l end
    table.sort(ls, function(x, y)
        if x.s ~= y.s then return x.s < y.s end
        return x.e < y.e
    end)
    local parent = {}
    for k = 1, #ls do parent[k] = k end
    local function find(x)
        while parent[x] ~= x do
            parent[x] = parent[parent[x]]
            x = parent[x]
        end
        return x
    end
    for x = 1, #ls do
        for y = x + 1, #ls do
            if ls[y].s > ls[x].e + 10 then break end
            if (ls[x].s == ls[y].s and ls[x].e == ls[y].e) or (ls[x].plain ~= "" and ls[x].plain == ls[y].plain) then
                parent[find(y)] = find(x)
            end
        end
    end

    -- the style most lines use is the main one, other styles and \an7-9 are probably a second voice
    local count, main = {}, nil
    for _, l in ipairs(ls) do
        count[l.style] = (count[l.style] or 0) + 1
        if not main or count[l.style] > count[main] then main = l.style end
    end

    local units, by_root = {}, {}
    for k, l in ipairs(ls) do
        local r = find(k)
        local u = by_root[r]
        if not u then
            u = {lines = {}, s = l.s, e = l.e, words = {}, seen = {},
                secondary = l.style ~= main or l.text:match("{[^}]*\\an[789]") ~= nil}
            -- "-A\N-B", two people in one line
            local bare = l.text:gsub("{[^}]*}", "")
            u.dash = bare:match("^%s*%-") ~= nil and bare:match("\\[Nn]%s*%-") ~= nil
            by_root[r] = u
            units[#units + 1] = u
        end
        u.lines[#u.lines + 1] = l
        u.s, u.e = math.min(u.s, l.s), math.max(u.e, l.e)
        if not u.seen[l.plain] then
            u.seen[l.plain] = true
            for _, w in ipairs(l.words) do u.words[#u.words + 1] = w end
        end
    end
    table.sort(units, function(x, y)
        if x.s ~= y.s then return x.s < y.s end
        return x.e < y.e
    end)
    return units
end

local W = {
    base = 3,     -- every group that gets made
    iou = 4,      -- how much the two time spans overlap
    shift = 1.5,  -- per second the start and end move
    extra = 1.5,  -- per line past one on each side
    cover = 8,    -- a line that mostly sits outside the other side's span
    text = 6,     -- shared words
    leak = 8,     -- words that belong to a line outside the group
    role = 1,     -- 1:1 between a main line and a second voice
    skip = 3,     -- leaving a line without a partner when the other side has lines over it
    mixed = 2,    -- a main line and a second voice in one group, without a dash line on the other side
}
local MAX_T, MAX_S = 8, 4
local NEAR = 30000
local CLOSE_CALL = 1.5

local function concat_words(units, from, n)
    local out = {}
    for k = from, from + n - 1 do
        for _, w in ipairs(units[k].words) do out[#out + 1] = w end
    end
    return out
end

local function bead_score(T, S, i, a, j, b)
    local ts, te, ss, se = math.huge, -math.huge, math.huge, -math.huge
    for k = i + 1, i + a do ts, te = math.min(ts, T[k].s), math.max(te, T[k].e) end
    for k = j + 1, j + b do ss, se = math.min(ss, S[k].s), math.max(se, S[k].e) end
    local ov = overlap(ts, te, ss, se)
    if ov <= 0 or has_gap(T, i + 1, a) or has_gap(S, j + 1, b) then return nil end

    local iou = ov / (math.max(te, se) - math.min(ts, ss))
    local shift = math.min(math.abs(ts - ss), 3000) + math.min(math.abs(te - se), 3000)
    local score = W.base + W.iou * iou - W.shift * shift / 1000 - W.extra * (a + b - 2)
    if a + b > 2 then
        for k = i + 1, i + a do
            local c = overlap(T[k].s, T[k].e, ss, se) / math.max(1, T[k].e - T[k].s)
            if c < 0.5 then score = score - W.cover * (0.5 - c) * 2 end
        end
        for k = j + 1, j + b do
            local c = overlap(S[k].s, S[k].e, ts, te) / math.max(1, S[k].e - S[k].s)
            if c < 0.5 then score = score - W.cover * (0.5 - c) * 2 end
        end
    end

    local tw, sw = concat_words(T, i + 1, a), concat_words(S, j + 1, b)
    score = score + W.text * dice(tw, sw)
    score = score - W.leak * leak(sw, tw, near_units(T, i, i + a + 1, ts, te))
    score = score - W.leak * leak(tw, sw, near_units(S, j, j + b + 1, ss, se))
    if a == 1 and b == 1 and T[i + 1].secondary ~= S[j + 1].secondary then score = score - W.role end
    -- a main line and a second voice only go together if the other side has both people in a dash line
    if a > 1 then
        local main, second, dash = false, false, false
        for k = i + 1, i + a do
            if T[k].secondary then second = true else main = true end
        end
        for k = j + 1, j + b do dash = dash or S[k].dash end
        if main and second and not dash then score = score - W.mixed end
    end
    return score
end

-- what leaving a unit without a partner costs: nothing, unless the other side has lines over most of
-- it. a second voice is often left out on purpose, unless the other side has a dash line there
-- ("-A\N-B"), which says both people are in it
local function skip_costs(units, other)
    local out = {}
    for k, u in ipairs(units) do
        local covered, dashed = 0, 0
        for _, v in ipairs(other) do
            local ov = overlap(u.s, u.e, v.s, v.e)
            covered = covered + ov
            if v.dash then dashed = dashed + ov end
        end
        local len = math.max(1, u.e - u.s)
        local c = math.min(1, covered / len)
        local cost = 0
        if c >= 0.5 and (not u.secondary or dashed / len >= 0.5) then cost = W.skip * c end
        out[k] = {a = 0, b = 0, score = -cost}
    end
    return out
end

local function bead_key(i, j, a, b, m)
    return ((i * (m + 1) + j) * 16 + a) * 8 + b
end

-- lines both sides up in time order. every unit ends up in exactly one group, a group with nothing on
-- one side is a line without a partner. returns the best path, and for every unit the best path that
-- doesn't use the group it's in on the best one, to tell close calls
local function align_units(T, S)
    local n, m = #T, #S
    local SKIP_T, SKIP_S = skip_costs(T, S), skip_costs(S, T)
    for _, bead in ipairs(SKIP_T) do bead.a = 1 end
    for _, bead in ipairs(SKIP_S) do bead.b = 1 end
    local F, P, M = {}, {}, {}
    for i = 0, n do F[i], P[i], M[i] = {}, {}, {} end
    F[0][0] = 0
    local function relax(i, j, bead)
        local v = F[i][j] + bead.score
        local ti, tj = i + bead.a, j + bead.b
        if not F[ti][tj] or v > F[ti][tj] then
            F[ti][tj] = v
            P[ti][tj] = bead
        end
    end
    for i = 0, n do
        for j = 0, m do
            if i < n then relax(i, j, SKIP_T[i + 1]) end
            if j < m then relax(i, j, SKIP_S[j + 1]) end
            if i < n and j < m and math.abs(T[i + 1].s - S[j + 1].s) < NEAR then
                local list, te = {}, -math.huge
                local last_s = S[math.min(m, j + MAX_S)].e
                for a = 1, math.min(MAX_T, n - i) do
                    if a > 1 and T[i + a].s > last_s then break end
                    te = math.max(te, T[i + a].e)
                    for b = 1, math.min(MAX_S, m - j) do
                        if b > 1 and S[j + b].s > te then break end
                        local sc = bead_score(T, S, i, a, j, b)
                        if sc then
                            local bead = {a = a, b = b, score = sc}
                            list[#list + 1] = bead
                            relax(i, j, bead)
                        end
                    end
                end
                M[i][j] = list
            end
        end
    end

    local Bk, N = {}, {}
    for i = 0, n do Bk[i], N[i] = {}, {} end
    Bk[n][m] = 0
    for i = n, 0, -1 do
        for j = m, 0, -1 do
            if i < n or j < m then
                local best, nb = -math.huge, nil
                if i < n then best, nb = SKIP_T[i + 1].score + Bk[i + 1][j], SKIP_T[i + 1] end
                if j < m and SKIP_S[j + 1].score + Bk[i][j + 1] > best then
                    best, nb = SKIP_S[j + 1].score + Bk[i][j + 1], SKIP_S[j + 1]
                end
                for _, bead in ipairs(M[i][j] or {}) do
                    local v = bead.score + Bk[i + bead.a][j + bead.b]
                    if v > best then best, nb = v, bead end
                end
                Bk[i][j], N[i][j] = best, nb
            end
        end
    end

    -- the best and second best total of the paths through each unit, every group counts once per unit
    local topT, topS = {}, {}
    local function push(tab, u, v, entry)
        local t = tab[u]
        if not t then
            tab[u] = {v, entry, -math.huge, nil}
        elseif v > t[1] then
            t[3], t[4] = t[1], t[2]
            t[1], t[2] = v, entry
        elseif v > t[3] then
            t[3], t[4] = v, entry
        end
    end
    local function through(i, j, bead)
        local v = F[i][j] + bead.score + Bk[i + bead.a][j + bead.b]
        local entry = {key = bead_key(i, j, bead.a, bead.b, m), i = i, j = j, bead = bead}
        for u = i + 1, i + bead.a do push(topT, u, v, entry) end
        for u = j + 1, j + bead.b do push(topS, u, v, entry) end
    end
    for i = 0, n do
        for j = 0, m do
            if i < n then through(i, j, SKIP_T[i + 1]) end
            if j < m then through(i, j, SKIP_S[j + 1]) end
            for _, bead in ipairs(M[i][j] or {}) do through(i, j, bead) end
        end
    end

    local function prefix(i, j)
        local out = {}
        while i > 0 or j > 0 do
            local bead = P[i][j]
            i, j = i - bead.a, j - bead.b
            table.insert(out, 1, {i = i, j = j, a = bead.a, b = bead.b, score = bead.score})
        end
        return out
    end
    local function suffix(i, j, out)
        while i < n or j < m do
            local bead = N[i][j]
            out[#out + 1] = {i = i, j = j, a = bead.a, b = bead.b, score = bead.score}
            i, j = i + bead.a, j + bead.b
        end
        return out
    end

    local path = prefix(n, m)
    local total = F[n][m]
    -- the best path that avoids the group bead is in
    local function alternative(bead)
        local key = bead_key(bead.i, bead.j, bead.a, bead.b, m)
        local t = bead.a > 0 and topT[bead.i + 1] or topS[bead.j + 1]
        local other, value = t[2], t[1]
        if other.key == key then other, value = t[4], t[3] end
        if not other then return nil end
        local oi, oj, ob = other.i, other.j, other.bead
        local alt = prefix(oi, oj)
        alt[#alt + 1] = {i = oi, j = oj, a = ob.a, b = ob.b, score = ob.score}
        return suffix(oi + ob.a, oj + ob.b, alt), total - value
    end
    return path, alternative
end

local function same_bead(x, y)
    return x.i == y.i and x.j == y.j and x.a == y.a and x.b == y.b
end

-- the part where two paths go different ways
local function difference(p, q)
    local s = 0
    while s < #p and s < #q and same_bead(p[s + 1], q[s + 1]) do s = s + 1 end
    local e = 0
    while e < #p - s and e < #q - s and same_bead(p[#p - e], q[#q - e]) do e = e + 1 end
    local pm, qm = {}, {}
    for k = s + 1, #p - e do pm[#pm + 1] = p[k] end
    for k = s + 1, #q - e do qm[#qm + 1] = q[k] end
    return pm, qm
end

-- new times for every line in a group: the earliest start and the latest end become the other side's,
-- the rest stay unless they'd fall outside it
local function group_times(tunits, sunits, out)
    local gs, ge, ns, ne = math.huge, -math.huge, math.huge, -math.huge
    for _, u in ipairs(tunits) do
        for _, l in ipairs(u.lines) do gs, ge = math.min(gs, l.s), math.max(ge, l.e) end
    end
    for _, u in ipairs(sunits) do ns, ne = math.min(ns, u.s), math.max(ne, u.e) end
    out = out or {}
    for _, u in ipairs(tunits) do
        for _, l in ipairs(u.lines) do
            local s = l.s == gs and ns or math.max(l.s, ns)
            local e = l.e == ge and ne or math.min(l.e, ne)
            out[l] = {s, e}
        end
    end
    return out
end

local function bead_units(T, S, bead)
    local tu, su = {}, {}
    for k = bead.i + 1, bead.i + bead.a do tu[#tu + 1] = T[k] end
    for k = bead.j + 1, bead.j + bead.b do su[#su + 1] = S[k] end
    return tu, su
end

local function path_times(T, S, beads)
    local out = {}
    for _, bead in ipairs(beads) do
        if bead.a > 0 and bead.b > 0 then
            local tu, su = bead_units(T, S, bead)
            group_times(tu, su, out)
        end
    end
    return out
end

-- whether pasting these groups would make a line overlap one of the lines they leave alone
local function overlaps_skipped(T, S, beads)
    local times = path_times(T, S, beads)
    for _, bead in ipairs(beads) do
        if bead.b == 0 then
            for k = bead.i + 1, bead.i + bead.a do
                for _, u in ipairs(T[k].lines) do
                    for l, t in pairs(times) do
                        if overlap(t[1], t[2], u.s, u.e) > 50 and overlap(l.s, l.e, u.s, u.e) <= 50 then return true end
                    end
                end
            end
        end
    end
    return false
end

local function region_lines(T, beads, seen, list)
    for _, bead in ipairs(beads) do
        for k = bead.i + 1, bead.i + bead.a do
            for _, l in ipairs(T[k].lines) do
                if not seen[l] then
                    seen[l] = true
                    list[#list + 1] = l
                end
            end
        end
    end
end

local function region_sources(S, beads, seen, list)
    for _, bead in ipairs(beads) do
        for k = bead.j + 1, bead.j + bead.b do
            if not seen[S[k]] then
                seen[S[k]] = true
                list[#list + 1] = S[k]
            end
        end
    end
end

local function times_label(lines, times)
    local parts = {}
    for k, l in ipairs(lines) do
        if k > 3 then
            parts[#parts + 1] = "…"
            break
        end
        local t = times[l]
        parts[#parts + 1] = ("%d: %s-%s"):format(l.row, fmt_time(t and t[1] or l.s), fmt_time(t and t[2] or l.e))
    end
    return table.concat(parts, ", ")
end

local function rows_label(lines)
    local lo, hi = math.huge, -math.huge
    for _, l in ipairs(lines) do lo, hi = math.min(lo, l.row), math.max(hi, l.row) end
    if lo == hi then return ("line %d"):format(lo) end
    return ("lines %d-%d"):format(lo, hi)
end

local function valid(lines, times)
    for _, l in ipairs(lines) do
        local t = times[l]
        if t and t[2] <= t[1] then return false end
    end
    return true
end

-- leaves out the lines that would end before they start
local function only_valid(times)
    local out = {}
    for l, t in pairs(times) do
        if t[2] > t[1] then out[l] = t end
    end
    return out
end

local function sorted_lines(list)
    table.sort(list, function(x, y)
        if x.s ~= y.s then return x.s < y.s end
        return x.row < y.row
    end)
    return list
end

-- works out the new times, and the groups worth asking about. a region is a set of lines with a few
-- ways to time them, the first is what happens if nobody's asked
local function plan_times(tlines, slines, review)
    local T, S = make_units(tlines), make_units(slines)
    local path, alternative = align_units(T, S)
    local times = path_times(T, S, path)

    local matched_t, matched_s = {}, {}
    for _, bead in ipairs(path) do
        if bead.a > 0 and bead.b > 0 then
            for k = bead.i + 1, bead.i + bead.a do matched_t[k] = true end
            for k = bead.j + 1, bead.j + bead.b do matched_s[k] = true end
        end
    end
    local unmatched = {}
    for k, u in ipairs(T) do
        if not matched_t[k] then
            for _, l in ipairs(u.lines) do unmatched[l] = true end
        end
    end

    local regions = {}
    local function add_region(lines, sources, reasons, options, default)
        regions[#regions + 1] = {lines = sorted_lines(lines), sources = sources, reasons = reasons,
            options = options, default = default or 1}
    end

    for _, bead in ipairs(path) do
        local reasons, alt_path, margin, overlapped = {}, nil, nil, {}
        if bead.a > 0 or bead.b > 0 then alt_path, margin = alternative(bead) end
        local mid, alt_mid = {bead}, nil
        if alt_path and margin < CLOSE_CALL then
            -- a runner-up that would leave a line overlapping a pasted one isn't a real option
            local pm, qm = difference(path, alt_path)
            if not overlaps_skipped(T, S, qm) then
                reasons[#reasons + 1] = "close call"
                mid, alt_mid = pm, qm
            end
        end

        local matched = bead.a > 0 and bead.b > 0
        local own = matched and group_times(bead_units(T, S, bead)) or {}
        local blines = {}
        region_lines(T, {bead}, {}, blines)
        local broken = matched and not valid(blines, own)
        if broken then reasons[#reasons + 1] = "a line would end before it starts" end
        if matched then
            for _, l in ipairs(blines) do
                local t = own[l]
                if t[2] > t[1] and (t[2] - t[1]) * 4 < (l.e - l.s) then
                    reasons[#reasons + 1] = "a line would lose most of its length"
                    break
                end
            end
            for _, l in ipairs(blines) do
                local t = own[l]
                for u in pairs(unmatched) do
                    if overlap(t[1], t[2], u.s, u.e) > 50 and overlap(l.s, l.e, u.s, u.e) <= 50 then
                        overlapped[#overlapped + 1] = u
                    end
                end
            end
            if #overlapped > 0 then reasons[#reasons + 1] = "a line would overlap one that isn't pasted over" end
        end

        if #reasons > 0 or (review and matched) then
            local lines, seen, sources, sseen = {}, {}, {}, {}
            region_lines(T, mid, seen, lines)
            region_sources(S, mid, sseen, sources)
            if alt_mid then
                region_lines(T, alt_mid, seen, lines)
                region_sources(S, alt_mid, sseen, sources)
            end
            -- show the lines that would get overlapped too, they stay as they are either way
            for _, u in ipairs(overlapped) do
                if not seen[u] then
                    seen[u] = true
                    lines[#lines + 1] = u
                end
            end
            sorted_lines(lines)
            if #lines > 0 then
                local suggested = path_times(T, S, mid)
                local options = {}
                if not next(suggested) then
                    -- the suggestion is to leave them
                    options[1] = {label = "Leave " .. rows_label(lines) .. " as they are", times = {}}
                    broken = true
                elseif broken then
                    options[#options + 1] = {label = "Leave " .. rows_label(lines) .. " as they are", times = {}}
                    options[#options + 1] = {label = "Paste where possible: " .. times_label(lines, only_valid(suggested)),
                        times = only_valid(suggested)}
                else
                    options[#options + 1] = {label = "Paste: " .. times_label(lines, suggested), times = suggested}
                end
                if alt_mid then
                    local alt = path_times(T, S, alt_mid)
                    if valid(lines, alt) then
                        options[#options + 1] = {label = "Or: " .. times_label(lines, alt), times = alt}
                    end
                end
                if not broken then
                    options[#options + 1] = {label = "Leave " .. rows_label(lines) .. " as they are", times = {}}
                end
                if #reasons == 0 then reasons[1] = "looks fine" end
                add_region(lines, sources, reasons, options)
            end
        end
    end

    -- a line with no partner right next to a clipboard line with no partner: maybe the same line, timed
    -- too differently to tell
    for k, u in ipairs(T) do
        if not matched_t[k] then
            for q, v in ipairs(S) do
                if not matched_s[q] and math.max(u.s, v.s) - math.min(u.e, v.e) < 1000 then
                    local lines = {}
                    region_lines(T, {{i = k - 1, a = 1}}, {}, lines)
                    local paired = group_times({u}, {v})
                    if valid(lines, paired) then
                        add_region(lines, {v}, {"no partner, but a clipboard line without one is close"}, {
                            {label = "Leave " .. rows_label(lines) .. " as they are", times = {}},
                            {label = "Paste: " .. times_label(sorted_lines(lines), paired), times = paired},
                        })
                    end
                    break
                end
            end
        end
    end

    -- the same line can come up more than once, the first region it's in wins
    local taken, out = {}, {}
    for _, r in ipairs(regions) do
        local clash = false
        for _, l in ipairs(r.lines) do
            if taken[l] then clash = true end
        end
        if not clash then
            for _, l in ipairs(r.lines) do taken[l] = true end
            out[#out + 1] = r
        end
    end
    table.sort(out, function(x, y) return x.lines[1].s < y.lines[1].s end)

    -- groups that aren't one line to one line (stacked copies of a line count as one)
    local grouped = {}
    for _, bead in ipairs(path) do
        if bead.a > 0 and bead.b > 0 then
            local lines, spans, n = {}, {}, 0
            region_lines(T, {bead}, {}, lines)
            for _, l in ipairs(lines) do
                local k = l.s .. ":" .. l.e
                if not spans[k] then spans[k], n = true, n + 1 end
            end
            if n > 1 or bead.b > 1 then
                for _, l in ipairs(lines) do grouped[l] = true end
            end
        end
    end
    return times, out, grouped
end

local PER_PAGE = 4

-- shows the regions and returns the chosen option for each, nil if cancelled
local function ask(regions, title)
    local choice = {}
    for k, r in ipairs(regions) do choice[k] = r.options[r.default].label end
    local pages, page = math.ceil(#regions / PER_PAGE), 1
    while true do
        local dlg, y = {}, 0
        local head = title
        if pages > 1 then head = head .. (" (page %d of %d)"):format(page, pages) end
        dlg[#dlg + 1] = {class = "label", label = head, x = 0, y = y, width = 3}
        for k = (page - 1) * PER_PAGE + 1, math.min(#regions, page * PER_PAGE) do
            local r = regions[k]
            y = y + 2
            dlg[#dlg + 1] = {class = "label", x = 0, y = y, width = 3,
                label = ("%s: %s"):format(rows_label(r.lines):gsub("^%l", string.upper), table.concat(r.reasons, ", "))}
            for n, l in ipairs(r.lines) do
                if n > 4 then
                    y = y + 1
                    dlg[#dlg + 1] = {class = "label", x = 0, y = y, label = ("    and %d more"):format(#r.lines - 4)}
                    break
                end
                y = y + 1
                dlg[#dlg + 1] = {class = "label", x = 0, y = y, label = ("    %d"):format(l.row)}
                dlg[#dlg + 1] = {class = "label", x = 1, y = y, label = fmt_time(l.s) .. "-" .. fmt_time(l.e)}
                dlg[#dlg + 1] = {class = "label", x = 2, y = y, label = display_text(l.text, 60)}
            end
            for n, v in ipairs(r.sources) do
                if n > 3 then break end
                y = y + 1
                dlg[#dlg + 1] = {class = "label", x = 0, y = y, label = "    clipboard"}
                dlg[#dlg + 1] = {class = "label", x = 1, y = y, label = fmt_time(v.s) .. "-" .. fmt_time(v.e)}
                dlg[#dlg + 1] = {class = "label", x = 2, y = y, label = display_text(v.lines[1].text, 60)}
            end
            y = y + 1
            local items = {}
            for n, o in ipairs(r.options) do items[n] = o.label end
            dlg[#dlg + 1] = {class = "dropdown", name = "r" .. k, x = 0, y = y, width = 3, items = items,
                value = choice[k]}
        end

        local buttons = {}
        if page > 1 then buttons[#buttons + 1] = "Back" end
        if page < pages then buttons[#buttons + 1] = "Next" end
        buttons[#buttons + 1] = "Apply"
        buttons[#buttons + 1] = "Cancel"
        local btn, res = aegisub.dialog.display(dlg, buttons, {ok = "Apply", cancel = "Cancel"})
        if not btn or btn == "Cancel" then return nil end
        for k = (page - 1) * PER_PAGE + 1, math.min(#regions, page * PER_PAGE) do choice[k] = res["r" .. k] end
        if btn == "Apply" then break end
        page = page + (btn == "Next" and 1 or -1)
    end

    local out = {}
    for k, r in ipairs(regions) do
        out[k] = r.options[1]
        for _, o in ipairs(r.options) do
            if o.label == choice[k] then out[k] = o end
        end
    end
    return out
end

local function line_record(line, row)
    local plain = plain_text(line.text)
    return {s = line.start_time, e = line.end_time, text = line.text, style = line.style, plain = plain,
        words = text_words(plain), row = row}
end

local function run_times(subs, sel, review)
    local raw = clipboard_lines()
    if #raw == 0 then
        message("The clipboard is empty.")
        return
    end
    local slines, all_events = {}, {}
    for _, s in ipairs(raw) do
        if trim(s) ~= "" then
            local ev = parse_event(s)
            if not ev then
                message("Paste Times needs whole lines with their times.\n"
                    .. "Copy the lines from the subtitle grid, not just their text.")
                return
            end
            all_events[#all_events + 1] = ev
            if not ev.comment then
                ev.plain = plain_text(ev.text)
                ev.words = text_words(ev.plain)
                slines[#slines + 1] = ev
            end
        end
    end
    if #slines == 0 then
        message("The clipboard only has commented lines.")
        return
    end

    local first_event = 1
    while first_event <= #subs and subs[first_event].class ~= "dialogue" do first_event = first_event + 1 end
    local function row(i) return i - first_event + 1 end

    local targets = {}
    if #sel == 1 then
        -- one line selected: it and the lines after it that fall in the clipboard's time span. rows that
        -- are the clipboard's own lines get skipped
        local s0, s1 = math.huge, -math.huge
        for _, v in ipairs(slines) do s0, s1 = math.min(s0, v.s), math.max(s1, v.e) end
        local copied = {}
        for _, v in ipairs(all_events) do copied[table.concat({v.s, v.e, v.style, v.text}, "\0")] = true end
        local lo, hi = math.min(subs[sel[1]].start_time, s0) - 2000, s1 + 2000
        for i = sel[1], #subs do
            local l = subs[i]
            if l.class ~= "dialogue" then break end
            if not l.comment and not copied[table.concat({l.start_time, l.end_time, trim(l.style), l.text}, "\0")] then
                if i > sel[1] and (l.start_time < lo or l.start_time > hi) then break end
                targets[#targets + 1] = i
            end
        end
    else
        for _, i in ipairs(sel) do
            if subs[i].class == "dialogue" and not subs[i].comment then targets[#targets + 1] = i end
        end
    end
    if #targets == 0 then
        message("There are no lines to paste over. Commented lines are skipped.")
        return
    end

    local tlines = {}
    for k, i in ipairs(targets) do
        tlines[k] = line_record(subs[i], row(i))
        tlines[k].idx = i
    end

    local times, regions, grouped = plan_times(tlines, slines, review)
    if not next(times) and #regions == 0 then
        message("None of the selected lines line up with the clipboard's times.")
        return
    end

    local check = {}
    if #regions > 0 then
        local title = review and "SmartPaste: check the groups before pasting"
            or ("SmartPaste: %d %s need%s a look"):format(#regions, #regions == 1 and "group" or "groups",
                #regions == 1 and "s" or "")
        local chosen = ask(regions, title)
        if not chosen then return end
        for k, r in ipairs(regions) do
            for _, l in ipairs(r.lines) do
                times[l] = chosen[k].times[l]
                check[l] = true
            end
        end
    end

    local changed = {}
    for _, l in ipairs(tlines) do
        local t = times[l]
        if t and (t[1] ~= l.s or t[2] ~= l.e) then
            local line = subs[l.idx]
            line.start_time, line.end_time = t[1], t[2]
            subs[l.idx] = line
            changed[#changed + 1] = l
        end
    end
    if #changed == 0 then return end
    aegisub.set_undo_point("Paste Times")

    -- leave the lines worth a second look selected: groups that weren't one to one, and anything asked about
    local pick = {}
    for _, l in ipairs(tlines) do
        if grouped[l] or check[l] then pick[#pick + 1] = l.idx end
    end
    if #pick == 0 then
        for _, l in ipairs(changed) do pick[#pick + 1] = l.idx end
    end
    table.sort(pick)
    return pick, pick[1]
end

local macros = {
    {"Paste", "Paste the clipboard over the selected lines, keeping their tags where they fit",
        function(subs, sel) return run(subs, sel, false) end},
    {"Paste by Character", "Paste the clipboard over the selected lines, keeping tags at the same character position",
        function(subs, sel) return run(subs, sel, true) end},
    {"Paste Times", "Paste the times of whole lines on the clipboard over the selected lines, asking only about unclear groups",
        function(subs, sel) return run_times(subs, sel, false) end},
    {"Paste Times (Review)", "Paste the times of whole lines on the clipboard over the selected lines, showing every group first",
        function(subs, sel) return run_times(subs, sel, true) end},
}

if havedc then
    dep:registerMacros(macros)
else
    for _, m in ipairs(macros) do
        aegisub.register_macro(script_name .. "/" .. m[1], m[2], m[3])
    end
end
