" Syntax for .ccdef conductor config files.
if exists("b:current_syntax")
  finish
endif

syn match ccdefComment "#.*$" contains=@Spell
syn match ccdefField "^\s*[A-Za-z0-9_.-]\+:" contains=ccdefFieldName
syn match ccdefFieldName "[A-Za-z0-9_.-]\+" contained
syn region ccdefList matchgroup=ccdefDelim start="\[" end="\]" oneline contains=ccdefItem
syn match ccdefItem "[^,[:space:]\]]\+" contained

hi def link ccdefComment   Comment
hi def link ccdefFieldName Identifier
hi def link ccdefDelim     Delimiter
hi def link ccdefItem      Constant

let b:current_syntax = "ccdef"
