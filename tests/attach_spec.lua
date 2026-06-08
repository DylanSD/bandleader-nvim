local T = require("tests.harness")
local M = require("bandleader")

T.test("_mime_for maps common extensions (images, pdf, text)", function()
  T.eq(M._mime_for("a.png"), "image/png")
  T.eq(M._mime_for("shot.JPG"), "image/jpeg") -- case-insensitive, jpg→jpeg
  T.eq(M._mime_for("x.webp"), "image/webp")
  T.eq(M._mime_for("doc.pdf"), "application/pdf")
  T.eq(M._mime_for("LoanPoller.kt"), "text/plain")
  T.eq(M._mime_for("noext"), "text/plain")
end)

T.test("_attach_item builds a file-part record (file:// url, mime, basename)", function()
  local it = M._attach_item("/tmp/proj/diagram.png", "Desktop")
  T.eq(it.url, "file:///tmp/proj/diagram.png")
  T.eq(it.mime, "image/png")
  T.eq(it.name, "diagram.png")
  T.eq(it.src, "Desktop")
end)

T.test("decorate_attachments shows queued files as ghost text on the user turn", function()
  local buf = T.register_node(M, "r/wt/plan/att", { "---", "", "--- user ---", "", "hi" })
  M._attachments = M._attachments or {}
  M._attachments["r/wt/plan/att"] = { M._attach_item("/tmp/a.png", "Desktop"), M._attach_item("/tmp/b.kt", "worktree") }
  M.decorate_attachments("r/wt/plan/att")
  local ns = vim.api.nvim_get_namespaces()["bandleader-attach"]
  local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
  T.eq(#marks, 1)
  local txt = marks[1][4].virt_text[1][1]
  T.ok(txt:find("a%.png") and txt:find("b%.kt"), "ghost lists attached names: " .. txt)
  M._attachments["r/wt/plan/att"] = nil
end)
