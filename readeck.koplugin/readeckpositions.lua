--[[--
Conversion of KOReader highlight positions into Readeck annotation positions.

KOReader (crengine) and Readeck do not count characters from the same origin:

- KOReader: "/body/DocFragment/body/main/section/p[6]/text()[10].274" is an
  offset inside ONE text node (the 10th direct text node of the paragraph);
- Readeck: selector "section/p[6]" + offset counted over the whole text of the
  element, text of its inline children (<em>, <span>, <a>…) included.

On top of that, the EPUB is not exactly the article stored by the server:
Readeck adds <mark> around existing highlights and footnote references for
their notes, and crengine sometimes returns corrupted paths ("section/ection").

So the text of the highlight is the reference here, and the KOReader position is
only a hint used to choose between several occurrences. A highlight that cannot
be located is reported as such: an approximate position is never returned.

A "range" is a pair of indexes in the list of visible (non-space) characters of
the article, which makes comparisons independent from selectors and whitespace.

This module is pure Lua, without any KOReader dependency (see spec/).

@module koplugin.readeck.positions
]]

local Positions = {}

local VOID_TAGS = {
    area = true, base = true, br = true, col = true, embed = true, hr = true,
    img = true, input = true, link = true, meta = true, param = true,
    source = true, track = true, wbr = true,
}

local HTML_TAGS = {}
for tag in ([[a abbr address area article aside audio b base bdi bdo blockquote
    body br button canvas caption cite code col colgroup data datalist dd del
    details dfn dialog div dl dt em embed fieldset figcaption figure footer form
    h1 h2 h3 h4 h5 h6 head header hr html i iframe img input ins kbd label legend
    li link main map mark menu meta meter nav noscript object ol optgroup option
    output p picture pre progress q rp rt ruby s samp script section select small
    source span strong style sub summary sup table tbody td template textarea
    tfoot th thead time title tr track u ul var video wbr]]):gmatch("%S+") do
    HTML_TAGS[tag] = true
end

-- Codepoints ignored when comparing texts: crengine collapses whitespace, adds
-- line breaks between blocks, and may drop invisible characters.
local IGNORED = {
    [0x09] = true, [0x0A] = true, [0x0B] = true, [0x0C] = true, [0x0D] = true,
    [0x20] = true, [0x85] = true, [0xA0] = true, [0xAD] = true, [0x1680] = true,
    [0x2028] = true, [0x2029] = true, [0x202F] = true, [0x205F] = true,
    [0x2060] = true, [0x3000] = true, [0xFEFF] = true,
}
for cp = 0x2000, 0x200F do IGNORED[cp] = true end

local ENTITIES = { amp = 38, lt = 60, gt = 62, quot = 34, apos = 39, nbsp = 160 }

-- Decode UTF-8 text (and HTML entities if asked) into a list of codepoints.
local function to_codepoints(s, with_entities)
    local cps = {}
    local i, n = 1, #s
    while i <= n do
        local b = s:byte(i)
        local cp, len = b, 1
        if b == 38 and with_entities then
            local entity = s:match("^&(#?%w+);", i)
            if entity then
                local value = ENTITIES[entity]
                    or tonumber(entity:match("^#[xX](%x+)$") or "", 16)
                    or tonumber(entity:match("^#(%d+)$") or "")
                if value then cp, len = value, #entity + 2 end
            end
        elseif b >= 0xC0 then
            len = b >= 0xF0 and 4 or b >= 0xE0 and 3 or 2
            cp = b % (len == 4 and 8 or len == 3 and 16 or 32)
            for j = i + 1, i + len - 1 do
                cp = cp * 64 + (s:byte(j) or 0x80) % 64
            end
        end
        cps[#cps + 1] = cp
        i = i + len
    end
    return cps
end

local function visible_codepoints(s)
    local res = {}
    for _, cp in ipairs(to_codepoints(s)) do
        if not IGNORED[cp] then res[#res + 1] = cp end
    end
    return res
end

-- Are two texts identical, whitespace and invisible characters aside?
function Positions.same_text(a, b)
    local ca, cb = visible_codepoints(a or ""), visible_codepoints(b or "")
    if #ca ~= #cb then return false end
    for i = 1, #ca do
        if ca[i] ~= cb[i] then return false end
    end
    return true
end

-- =============================================================================
-- Article parsing
-- =============================================================================

-- Position of the ">" closing the tag opened at i, quoted attributes skipped.
local function find_tag_end(html, i)
    local quote
    while true do
        local p = html:find(quote or "[>\"']", i)
        if not p then return nil end
        local c = html:sub(p, p)
        if quote then
            quote = nil
        elseif c == ">" then
            return p
        else
            quote = c
        end
        i = p + 1
    end
end

-- Position of the <main> tag holding the article. Video and picture bookmarks
-- have a first <main class="photo"> without text.
local function find_article(html)
    local first
    local i = 1
    while true do
        local s = html:find("<main[%s>]", i)
        if not s then return first end
        local e = find_tag_end(html, s)
        if not e then return first end
        first = first or s
        if html:sub(s, e):find('class="content"', 1, true) then return s end
        i = e + 1
    end
end

-- Parse the article contained in an EPUB chapter. Returns nil if there is none.
function Positions.parse(html)
    local i = html and find_article(html)
    if not i then return nil end

    local doc = {
        -- All the visible characters, in document order. Characters added by
        -- Readeck in the EPUB only (note references) are "ghosts".
        cps = {}, ghost = {},
        -- The same without ghosts: what the server knows. Ranges index these.
        s_cps = {}, s_node = {}, s_off = {},
        -- Index conversion from the first list to the second one. For a ghost,
        -- index of the last real character before it.
        to_server = {},
    }

    local root
    local cur

    local function add_text(raw)
        if raw == "" then return end
        local node = {
            parent = cur,
            cps = to_codepoints(raw, true),
            ghost = cur.ghost,
            blank = not raw:find("%S"),
            first = #doc.cps + 1,      -- first visible character, all included
            s_first = #doc.s_cps + 1,  -- the same, server side
        }
        cur.children[#cur.children + 1] = node
        for off, cp in ipairs(node.cps) do
            if not IGNORED[cp] then
                doc.cps[#doc.cps + 1] = cp
                if not node.ghost then
                    local s = #doc.s_cps + 1
                    doc.s_cps[s], doc.s_node[s], doc.s_off[s] = cp, node, off - 1
                end
                doc.to_server[#doc.cps] = #doc.s_cps
            end
        end
    end

    local n = #html
    while i <= n do
        local lt = html:find("<", i, true)
        if not lt then break end
        if cur then add_text(html:sub(i, lt - 1)) end

        if html:sub(lt, lt + 3) == "<!--" then
            local _, e = html:find("-->", lt + 4, true)
            i = (e or n) + 1
        else
            local gt = find_tag_end(html, lt)
            if not gt then break end
            i = gt + 1
            local inner = html:sub(lt + 1, gt - 1)
            local close, tag = inner:match("^(/?)(%a[%w:%-]*)")
            tag = tag and tag:lower()
            if close == "/" then
                -- Close the nearest open element of that name, if any
                local node = cur
                while node and node.tag ~= tag do node = node.parent end
                if node then
                    cur = node.parent
                    if not cur then break end -- </main>
                end
            elseif tag then -- neither a doctype nor a processing instruction
                local node = { tag = tag, parent = cur, children = {} }
                node.ghost = cur and cur.ghost
                    or tag == "a" and inner:find('epub:type="noteref"', 1, true) ~= nil
                if cur then
                    cur.children[#cur.children + 1] = node
                else
                    root = node
                end
                if (tag == "script" or tag == "style") and inner:sub(-1) ~= "/" then
                    local s = html:lower():find("</" .. tag, i, true)
                    i = s or n + 1
                end
                if not (inner:sub(-1) == "/" or VOID_TAGS[tag]) then cur = node end
            end
        end
    end

    doc.root = root
    return doc
end

-- =============================================================================
-- Document position -> Readeck position
-- =============================================================================

-- Index of an element among the siblings of the same name known by the server.
local function server_index(node)
    local idx = 0
    for _, child in ipairs(node.parent.children) do
        if child.tag == node.tag and not child.ghost then idx = idx + 1 end
        if child == node then return idx end
    end
end

-- Number of characters of an element located before one of its text nodes,
-- server side. Returns total, true once the text node is found.
local function length_before(element, text_node)
    local total = 0
    for _, child in ipairs(element.children) do
        if child == text_node then return total, true end
        if child.children then
            local len, found = length_before(child, text_node)
            total = total + len
            if found then return total, true end
        elseif not child.ghost then
            total = total + #child.cps
        end
    end
    return total, false
end

local function to_selector(doc, text_node, offset)
    -- <mark> elements are most likely added by Readeck in the EPUB for existing
    -- highlights: use the element around them.
    local element = text_node.parent
    local node = element
    while node ~= doc.root do
        if node.tag == "mark" then element = node.parent end
        node = node.parent
    end
    local steps = {}
    node = element
    while node ~= doc.root do
        table.insert(steps, 1, string.format("%s[%d]", node.tag, server_index(node)))
        node = node.parent
    end
    if #steps == 0 then return nil end
    return table.concat(steps, "/"), (length_before(element, text_node)) + offset
end

-- Convert a range into Readeck selectors and offsets.
-- Returns start_selector, start_offset, end_selector, end_offset, or nil for a
-- text placed directly at the root of the article, which has no selector.
function Positions.range_to_selectors(doc, range)
    local a, b = range[1], range[2]
    local ss, so = to_selector(doc, doc.s_node[a], doc.s_off[a])
    local es, eo = to_selector(doc, doc.s_node[b], doc.s_off[b] + 1)
    if not (ss and es) then return nil end
    return ss, so, es, eo
end

-- Text of a range, without whitespace (to be compared with same_text).
function Positions.range_to_text(doc, range)
    local parts = {}
    for i = range[1], range[2] do
        local cp = doc.s_cps[i]
        if cp < 0x80 then
            parts[#parts + 1] = string.char(cp)
        else
            local tail = {}
            local first = cp < 0x800 and 0xC0 or cp < 0x10000 and 0xE0 or 0xF0
            for j = cp < 0x800 and 1 or cp < 0x10000 and 2 or 3, 1, -1 do
                tail[j] = string.char(0x80 + cp % 64)
                cp = math.floor(cp / 64)
            end
            parts[#parts + 1] = string.char(first + cp) .. table.concat(tail)
        end
    end
    return table.concat(parts)
end

-- =============================================================================
-- Readeck position -> range
-- =============================================================================

local function split_selector(selector)
    local steps = {}
    for part in selector:gmatch("[^/]+") do
        local tag, idx = part:match("^([^%[]+)%[(%d+)%]$")
        steps[#steps + 1] = { tag = tag or part, idx = tonumber(idx) }
    end
    return steps
end

-- First element matching the selector, like the XPath query of the server does:
-- a step without index matches every child of that name.
local function query(element, steps, level)
    local step = steps[level]
    if not step then return element end
    local count = 0
    for _, child in ipairs(element.children) do
        if child.tag == step.tag and not child.ghost then
            count = count + 1
            if not step.idx or step.idx == count then
                local found = query(child, steps, level + 1)
                if found then return found end
            end
        end
    end
end

-- Index of the first visible character at or after an offset of an element.
local function offset_to_index(element, offset)
    local remaining = offset
    local index
    local function walk(node)
        for _, child in ipairs(node.children) do
            if child.children then
                if walk(child) then return true end
            elseif not child.ghost then
                index = child.s_first
                for i = 1, math.min(remaining, #child.cps) do
                    if not IGNORED[child.cps[i]] then index = index + 1 end
                end
                remaining = remaining - #child.cps
                if remaining <= 0 then return true end
            end
        end
    end
    if walk(element) then return index end
end

-- Range of an annotation returned by the server, or nil if it cannot be found.
function Positions.annotation_to_range(doc, annotation)
    local function locate(selector, offset)
        if type(selector) ~= "string" or type(offset) ~= "number" then return nil end
        local element = query(doc.root, split_selector(selector), 1)
        return element and offset_to_index(element, offset)
    end
    local a = locate(annotation.start_selector, annotation.start_offset)
    local b = locate(annotation.end_selector, annotation.end_offset)
    if not (a and b) or b <= a then return nil end
    return { a, b - 1 }
end

-- =============================================================================
-- KOReader highlight -> range
-- =============================================================================

-- Split a KOReader XPointer.
-- "/body/DocFragment/body/main/section/p[1]/text()[2].176" -> "section/p[1]", 2, 176
function Positions.parse_xpointer(xpointer)
    if type(xpointer) ~= "string" then return nil end
    local path = xpointer:match("/body/main%[?%d*%]?/(.*)$") or xpointer
    local selector, node_idx, offset = path:match("^(.*)/text%(%)%[(%d+)%]%.(%d+)$")
    if selector then return selector, tonumber(node_idx), tonumber(offset) end
    selector, offset = path:match("^(.*)/text%(%)%.(%d+)$")
    if not selector then selector, offset = path:match("^(.+)%.(%d+)$") end
    if selector then return selector, 1, tonumber(offset) end
end

-- crengine sometimes eats the first letter of a tag ("section/ection/p[2]").
local function repair_tag(tag)
    if HTML_TAGS[tag] then return tag end
    for candidate in pairs(HTML_TAGS) do
        if candidate:sub(2) == tag then return candidate end
    end
    return tag
end

-- Locate an XPointer in the EPUB. Returns an index in doc.cps, and whether the
-- path was followed up to the end. When it was not, the index is the beginning
-- of the deepest element reached.
local function xpointer_to_index(doc, xpointer)
    local selector, node_idx, offset = Positions.parse_xpointer(xpointer)
    if not selector then return nil, false end

    local element = doc.root
    for _, step in ipairs(split_selector(selector)) do
        local tag, count, found = repair_tag(step.tag), 0, nil
        for _, child in ipairs(element.children) do
            if child.tag == tag then
                count = count + 1
                if count == (step.idx or 1) then found = child; break end
            end
        end
        if not found then
            node_idx = nil
            break
        end
        element = found
    end

    if node_idx then
        local count = 0
        for _, child in ipairs(element.children) do
            if child.cps and not child.blank then
                count = count + 1
                if count == node_idx then
                    local index = child.first
                    for i = 1, math.min(offset, #child.cps) do
                        if not IGNORED[child.cps[i]] then index = index + 1 end
                    end
                    return index, offset <= #child.cps
                end
            end
        end
    end

    local function first_text(node)
        for _, child in ipairs(node.children) do
            local index = child.cps and child.first or child.children and first_text(child)
            if index then return index end
        end
    end
    return first_text(element), false
end

-- Occurrence of needle in haystack which is the closest to the hint.
local function find_nearest(haystack, needle, hint)
    local best
    local len = #needle
    local first = needle[1]
    for i = 1, #haystack - len + 1 do
        if haystack[i] == first then
            local j = 2
            while j <= len and haystack[i + j - 1] == needle[j] do j = j + 1 end
            if j > len then
                if best and not hint then return nil, "ambiguous" end
                if best and math.abs(best - hint) <= math.abs(i - hint) then
                    return best -- occurrences are now moving away
                end
                best = i
            end
        end
    end
    return best, "not_found"
end

-- Range of a KOReader highlight, or nil and the reason of the failure.
function Positions.highlight_to_range(doc, h)
    local p0, exact0 = xpointer_to_index(doc, h.pos0)
    local p1, exact1 = xpointer_to_index(doc, h.pos1)

    if h.text_edited then
        -- The text was rewritten by the user: only the position can be used.
        if not (exact0 and exact1) or p0 == p1 then return nil, "not_found" end
        local first, last = math.min(p0, p1), math.max(p0, p1) - 1
        while doc.cps[first] and first <= last
              and doc.to_server[first] == (doc.to_server[first - 1] or 0) do
            first = first + 1
        end
        if first > last then return nil, "not_found" end
        return { doc.to_server[first], doc.to_server[last] }
    end

    local needle = visible_codepoints(h.text or "")
    if #needle == 0 then return nil, "empty" end

    -- crengine may store both ends in any order
    local hint = p0 and p1 and math.min(p0, p1) or p0 or p1

    -- As displayed by KOReader, note references included
    local i, reason = find_nearest(doc.cps, needle, hint)
    if i then
        local first, last = i, i + #needle - 1
        while first <= last and doc.to_server[first] == (doc.to_server[first - 1] or 0) do
            first = first + 1
        end
        if first > last then return nil, "not_found" end
        return { doc.to_server[first], doc.to_server[last] }
    end

    -- Highlight older than the note references now present in the EPUB
    if #doc.cps ~= #doc.s_cps then
        local s_hint = hint and (doc.to_server[hint] or #doc.s_cps)
        local s_i, s_reason = find_nearest(doc.s_cps, needle, s_hint)
        if s_i then return { s_i, s_i + #needle - 1 } end
        reason = s_reason
    end
    return nil, reason
end

-- =============================================================================
-- Comparisons
-- =============================================================================

function Positions.equals(r1, r2)
    return r1[1] == r2[1] and r1[2] == r2[2]
end

function Positions.overlaps(r1, r2)
    return r1[1] <= r2[2] and r2[1] <= r1[2]
end

function Positions.contains(outer, inner)
    return outer[1] <= inner[1] and inner[2] <= outer[2]
end

-- Was this server annotation created from this highlight by a former version of
-- the plugin, which sent KOReader selectors with wrong offsets? Meant for
-- annotations already known to be misplaced.
-- Deliberately strict, as the answer is used to delete the annotation: both ends
-- must have the very selectors of the highlight, and offsets must bear the mark
-- of the former computation.
function Positions.is_misplaced_copy(h, annotation)
    local s0, n0, o0 = Positions.parse_xpointer(h.pos0)
    local s1, n1, o1 = Positions.parse_xpointer(h.pos1)
    if not (s0 and s1) then return false end
    local function matches(sa, na, oa, sb, nb, ob)
        if annotation.start_selector ~= sa or annotation.end_selector ~= sb then
            return false
        end
        local start_raw = annotation.start_offset == oa
        local end_raw = annotation.end_offset == ob
        -- Neither end was converted
        if start_raw and end_raw then return true end
        -- Both ends were shifted by the same wrong length
        if sa == sb and na == nb
           and annotation.end_offset - annotation.start_offset == ob - oa then
            return true
        end
        -- Only one end was converted. The Readeck web interface gives an index to
        -- every step of its selectors, crengine does not.
        local indexed = not (sa .. "/" .. sb):gsub("[^/]+%[%d+%]", ""):find("[^/]")
        return (start_raw or end_raw) and not indexed
    end
    return matches(s0, n0, o0, s1, n1, o1) or matches(s1, n1, o1, s0, n0, o0)
end

return Positions
