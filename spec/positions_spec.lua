-- Tests of readeckpositions.lua. Run from the root of the repository with any
-- Lua interpreter: lua spec/positions_spec.lua
package.path = "readeck.koplugin/?.lua;" .. package.path
local Positions = require("readeckpositions")

local MAIN = "/body/DocFragment/body/main/"
local function epub(article)
    return '<html><body><p class="desc">d</p><main class="content">' .. article .. "</main></body></html>"
end

-- Structure of an OpenEdition article: numbered paragraphs, a paragraph nested in
-- a <div> (not a sibling of the others), inline elements.
local ARTICLE = [[<section><p><span>1</span>Premier paragraphe.</p>
<div><p><span>2</span>Dans une note.</p></div>
<p><span>3</span>Sur les <em>littératies </em>(2012). Dans une <em>translittératie</em>
 (Thomas&nbsp;&amp; al.), nous convergeons.</p><p><span>4</span>Fin du texte.</p></section>]]

-- What the server makes of it once annotated, in an EPUB downloaded again
local ANNOTATED = ARTICLE:gsub("Dans une <em>translittératie</em>",
    '<mark>Dans une </mark><em><mark>translittératie</mark></em>'
    .. '<a id="noteref1" href="#note1" epub:type="noteref">1</a>')

local count = 0
local function check(name, article, h, expected)
    local doc = Positions.parse(epub(article))
    local range, reason = Positions.highlight_to_range(doc, h)
    local got = range and table.concat({ Positions.range_to_selectors(doc, range) }, " ") or reason
    assert(got == expected, name .. ": expected " .. expected .. ", got " .. tostring(got))
    if range then
        -- The number of a note reference only exists in the EPUB
        local text = h.text:gsub("translittératie1", "translittératie")
        assert(h.text_edited or Positions.same_text(text, Positions.range_to_text(doc, range)), name)
        local s, so, e, eo = Positions.range_to_selectors(doc, range)
        local back = Positions.annotation_to_range(doc,
            { start_selector = s, start_offset = so, end_selector = e, end_offset = eo })
        assert(back and Positions.equals(range, back), name .. ": round trip")
    end
    count = count + 1
end

local function hl(p0, p1, text, edited)
    return { drawer = "lighten", pos0 = MAIN .. p0, pos1 = MAIN .. p1, text = text, text_edited = edited }
end

check("first text node after an inline element", ARTICLE,
    hl("section/p[1]/text().0", "section/p[1]/text().7", "Premier"),
    "section[1]/p[1] 1 section[1]/p[1] 8")
local across = hl("section/p[2]/text()[2].8", "section/p[2]/text()[3].17",
    "Dans une translittératie (Thomas & al.)")
check("across inline elements, nested paragraph before", ARTICLE, across,
    "section[1]/p[2] 29 section[1]/p[2] 69")
check("same, with marks and note references in the epub", ANNOTATED, across,
    "section[1]/p[2] 29 section[1]/p[2] 69")
check("note reference inside the text", ANNOTATED,
    hl("section/p[2]/mark/text().0", "section/p[2]/text()[3].17", "Dans une translittératie1 (Thomas & al.)"),
    "section[1]/p[2] 29 section[1]/p[2] 69")
check("corrupted path", ARTICLE,
    hl("ection/p[2]/text()[2].8", "ection/p[2]/text()[3].17", across.text),
    "section[1]/p[2] 29 section[1]/p[2] 69")
check("several paragraphs", ARTICLE,
    hl("section/p[2]/text()[3].19", "section/p[3]/text().3", "nous convergeons.\n4Fin"),
    "section[1]/p[2] 71 section[1]/p[3] 4")
check("nearest occurrence", ARTICLE,
    hl("section/p[2]/text()[2].8", "section/p[2]/text()[2].12", "Dans"),
    "section[1]/p[2] 29 section[1]/p[2] 33")
check("edited text", ARTICLE,
    hl("section/p[3]/text().0", "section/p[3]/text().3", "réécrit", true),
    "section[1]/p[3] 1 section[1]/p[3] 4")
check("unknown text", ARTICLE,
    hl("section/p[3]/text().0", "section/p[3]/text().3", "ailleurs"), "not_found")

-- Annotations created by former versions
local h = hl("section/p[2]/text()[2].8", "section/p[2]/text()[3].17", "x")
local function annotation(selector, s, e)
    return { start_selector = selector, end_selector = selector, start_offset = s, end_offset = e }
end
assert(Positions.is_misplaced_copy(h, annotation("section/p[2]", 8, 17)), "raw offsets")
assert(not Positions.is_misplaced_copy(h, annotation("section[1]/p[2]", 8, 17)), "web annotation")
assert(not Positions.is_misplaced_copy(h, annotation("section/p[2]", 30, 45)), "other annotation")
h = hl("section[1]/p[2]/text()[2].8", "section[1]/p[2]/text()[2].17", "x")
assert(not Positions.is_misplaced_copy(h, annotation("section[1]/p[2]", 8, 40)), "extended on the web")

print(count .. " positions OK")
