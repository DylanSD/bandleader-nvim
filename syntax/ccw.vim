" Syntax for .ccw working docs.
if exists("b:current_syntax")
  finish
endif

" ── Frontmatter block ─────────────────────────────────────────────────────
syn region ccwFrontmatter start="^---$" end="^---$" keepend
      \ contains=ccwFrontKey,ccwFrontValue,ccwFrontmatterBound

syn match ccwFrontmatterBound "^---$" contained
syn match ccwFrontKey         "^\s*[A-Za-z0-9_.-]\+:"me=e-1 contained
syn match ccwFrontValue       ":\s*\zs.*$" contained

" ── Section headers (top-level key: … outside frontmatter) ────────────────
syn match ccwSection "^[A-Za-z][A-Za-z0-9 _-]*:\s"

" ── Ticket IDs ────────────────────────────────────────────────────────────
syn match ccwTicket "\<[A-Z]\{2,\}-[0-9]\+\>"

" ── URLs ──────────────────────────────────────────────────────────────────
syn match ccwUrl "https\?://[^ \t\n]*"

" ── Indent-level colouring — any content, cycles every 3 levels ──────────
" Each pattern matches EXACTLY N leading spaces (position N+1 must be non-space),
" so patterns never overlap regardless of indent width used in the file.
" 'contains=' lets ticket IDs, URLs etc. still show their own colours inside.
let s:ic = "ccwTicket,ccwUrl,ccwAnnotation,ccwSplit,ccwAgentReply,ccwToolReply"
exe 'syn match ccwDepth1 "^ \S.*$"              contains=' . s:ic
exe 'syn match ccwDepth2 "^  \S.*$"             contains=' . s:ic
exe 'syn match ccwDepth3 "^   \S.*$"            contains=' . s:ic
exe 'syn match ccwDepth1 "^    \S.*$"           contains=' . s:ic
exe 'syn match ccwDepth2 "^     \S.*$"          contains=' . s:ic
exe 'syn match ccwDepth3 "^      \S.*$"         contains=' . s:ic
exe 'syn match ccwDepth1 "^       \S.*$"        contains=' . s:ic
exe 'syn match ccwDepth2 "^        \S.*$"       contains=' . s:ic
exe 'syn match ccwDepth3 "^         \S.*$"      contains=' . s:ic
exe 'syn match ccwDepth1 "^          \S.*$"     contains=' . s:ic
exe 'syn match ccwDepth2 "^           \S.*$"    contains=' . s:ic
exe 'syn match ccwDepth3 "^            \S.*$"   contains=' . s:ic
unlet s:ic

" ── Agent / tool output markers ───────────────────────────────────────────
syn match ccwAgentReply "^\s*cc>.*$"
syn match ccwToolReply  "^\s*»\s.*$"
syn match ccwAnnotation "—\s.*$"

" ── Comments ──────────────────────────────────────────────────────────────
syn match ccwComment "#.*$" contains=@Spell

" ── [split] marker ────────────────────────────────────────────────────────
syn match ccwSplit "\[split\]"

" ── Highlight links ───────────────────────────────────────────────────────
hi def link ccwFrontmatterBound Delimiter
hi def link ccwFrontmatter      Normal
hi def link ccwFrontKey         Identifier
hi def link ccwFrontValue       String
hi def link ccwSection          PreProc
hi def link ccwTicket           Constant
hi def link ccwUrl              Underlined
hi def link ccwDepth1           Statement
hi def link ccwDepth2           Type
hi def link ccwDepth3           PreProc
hi def link ccwAgentReply       String
hi def link ccwToolReply        Function
hi def link ccwAnnotation       Comment
hi def link ccwComment          Comment
hi def link ccwSplit            WarningMsg

let b:current_syntax = "ccw"
