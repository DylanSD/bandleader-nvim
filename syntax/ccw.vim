" Syntax for .ccw / .ccwork working docs.
if exists("b:current_syntax")
  finish
endif

syn match ccwComment "#.*$" contains=@Spell
syn match ccwFrontmatter "^---$"
syn match ccwPointer "^conductor:.*$"
syn match ccwSplit "\[split\]"
syn match ccwAgentReply "^\s*cc>.*$"
syn match ccwToolReply  "^\s*»\s.*$"
syn match ccwAnnotation "—\s.*$"

hi def link ccwComment     Comment
hi def link ccwFrontmatter Delimiter
hi def link ccwPointer     PreProc
hi def link ccwSplit       Special
hi def link ccwAgentReply  String
hi def link ccwToolReply   Function
hi def link ccwAnnotation  Comment

let b:current_syntax = "ccw"
