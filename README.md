# conductor.nvim

Orchestrate LLM-assisted work across **many git worktrees and repos** from one
Neovim buffer.

- **Left pane** — a working doc (`.ccw`): a hand-authored index tree of
  `repo → worktree → phase → [split <id>]` nodes.
- **Right pane** — a single detail split that follows the cursor. For a node it
  is a **prompt composer**: a shared phase template (with embedded skill/tool
  results) above a `---` divider, and that node's chat below it.

You compose a prompt (skills run in the background and inline their output),
save to send it to your LLM, and the reply streams in below the divider. Tools
are just bash scripts; features are data (config + small Lua hooks). One LLM
backend, any OpenAI-compatible server (llama.cpp, oMLX, Ollama, LM Studio, …).

> Architecture & rationale: see [DESIGN.md](DESIGN.md).

## Install (lazy.nvim, local plugin)

```lua
{
  dir = vim.fn.expand("~/projects/bandleader.nvim"),
  name = "bandleader.nvim",
  lazy = false,
  config = function()
    require("bandleader").setup({
      adapter   = "openai",                      -- generic OpenAI-compatible
      base_url  = "https://llm.londonary.com/v1",-- your llama.cpp / oMLX / Ollama
      model     = "local-model",                 -- llama.cpp ignores; serves loaded model
      think     = false,                         -- ask reasoning models for direct answers
      max_tokens = 1024,
      -- api_key = "...",                         -- optional (Bearer)
      -- actions = { ... },                       -- see "Actions" below
    })
  end,
}
```

Registers the `conductor` (`.ccdef`) and `ccw` (`.ccw`/`.ccwork`) filetypes and
the `:Conductor*` commands.

## The two files

### `*.ccdef` — the conductor config (stable)

Defines repos, their phase agents, and the global toolbox. Custom indent
format: **a colon means "value on this line"; headings have no colon**;
underscores/slashes/`~` are literal.

```
conductor
  Yahoo conductor

global
  instructions          # sent as the system prompt (never shown in the pane);
    ~/dev/conductor/AGENTS.md   #   overridable per-repo / per-agent (see below)
  permissions
    approved             # tools that run silently
      read_file
      grep_search
      git_status
    banned               # never run; the model is told it was blocked
      rm -rf
      sudo
  tools                  # directories holding tool scripts
    ./tools
  skills                 # directories holding skill .md files
    ~/.claude/skills
  providers              # name -> { gather, summarize?, description? }
    branch_commits
      description: Commits on this branch not on main.
      gather: git log --oneline --no-merges main..HEAD

repos
  ypf
    root
      ~/ydev/ypf
    instructions         # OPTIONAL: override global instructions for this repo
      ./ypf-AGENTS.md
    agents               # phases; each binds a template + skills + tools + context
      plan
        template: ./phases/plan.md
        skills:   [problem-solving]
        tools:    [grep_search, read_file, branch_commits]
        context:  [branch_commits]    # providers pre-run into a ## Context block
      implementation
        template: ./phases/implementation.md
        skills:   [code-workflow]
        tools:    [grep_search, read_file, git_diff, run_tests, edit_file]
```

### `*.ccw` — the working doc (volatile)

Points at a conductor by name and lists the active worktrees. You hand-author
it; the plugin reads it (never rewrites it) and gives each `[split <id>]` its
own buffer.

```
---
conductor: Yahoo conductor
---

ypf
  yfuds_108_loan_issue
    plan
      [split window1]
    implementation
      [split window2]
nimbus
  ypf_1
    plan
      [split window3]
```

Opening a `.ccw` **builds automatically** — it scans the markers and opens the
detail split. (Run `:ConductorBuild` or `<localleader>cb` to rebuild; set
`auto_build = false` in `setup()` to opt out.)

A top-level heading need not be a repo. Any heading with a `[split <id>]` is a
chat node — an **agentless context** (e.g. `Vim_Config`) just has no phase
template/tools and uses your global instructions; pull in whatever you need with
`{{file:…}}` / `{{node:…}}` tokens:

```
Vim_Config
  [split window_vim_config]
```

Headings are single tokens — use `Vim_Config`, not `Vim Config` (only the first
word is read), and the standard 2-space indent.

A worktree name **is a branch name**: put the cursor on it and run
`:ConductorWorktree` (`<localleader>cw`) to create a real **git worktree** at
`<root>/<name>` (the node's cwd) — if the branch exists (local or remote) it's
checked out, otherwise a new branch is created off `origin/main` (fetched first).
You're prompted before it touches the repo.

`root` can be either the repo itself (worktrees nested under it) **or a container
of sibling worktrees** — e.g. `~/ydev/ypf` holding `main/`, a bare `origin/`, and
each branch as a sibling dir. Conductor finds the git anchor automatically
(`root` if it's a repo, else a child worktree/bare repo, preferring `main`/
`origin`); set the repo's `git:` field to pin it explicitly.

The tree is **color-coded by depth** with a nerd-font icon per level — repo /
worktree / phase / node. Customize the glyphs via `icons = { repo, worktree,
phase, node }` in `setup()`, and the colors via the `ConductorRepo` /
`ConductorWorktree` / `ConductorPhase` / `ConductorNode` highlight groups
(linked to `Directory` / `Function` / `Type` / `String` by default).

## The composer

Land on a `[split <id>]` node → the right pane shows:

```
Given the latest commits {{skill:branch_commits}}   📥→✅   ← skill token + status glyph
plan the fix.
---                                   ← divider (template above ┃ chat below)
--- user ---                          ← type your message here
…
--- assistant ---                     ← reply streams in below
…
```

**Context.** Everything is sent **except** what you exclude. Every line shows its
state in the sign column / line number: **green `▎` = will be sent** (the default
for the whole buffer). Select text and `<localleader>crx` to **exclude** it (red
`▎`, dimmed); `<localleader>crc` clears excludes (the selection in visual mode, or
all from normal mode). Excludes are extmark-backed (they ride your edits and
streamed replies, cover folded lines) and persist per node. The detail **winbar**
always shows the state — `ctx: full buffer`, or e.g. `ctx: full − ✗2`.

- **Tokens** embed live content, each with a 📥/✅/⚠️ status glyph:
  - **`{{skill:name}}`** — a skill/tool/provider, run **async** and cached per
    `(worktree, name)`.
  - **`{{file:path}}`** — a file's contents (relative to the worktree), resolved
    fresh on every scan.
  - **`{{node:repo/worktree/phase/id}}`** — another node's chat, so one node can
    pull in another's plan. Resolved fresh.
- **Expand** a token (`<localleader>cz`) to see/tune its output inline;
  **collapse** (`<localleader>cZ`) keeps your edits. A collapsed block shows a
  `▸ name (N lines collapsed)` indicator, and its open/closed state is remembered
  per node across restarts.
- Each `--- user ---` / `--- assistant ---` turn gets a faint **`· HH:MM`
  timestamp** (ghost text) showing when it was added; these persist across
  restarts.
- The chat keeps a trailing **`--- user ---`** turn — your place to type the next
  message (`<localleader>cu` jumps there and enters insert).
- **Save** (`:w`, or `<localleader>cc`) = **send**, but only when the last
  `--- user ---` turn has text (so plain saves don't fire). **Pending** (📥) tokens
  block the send — you get a notice naming them; save again when they're ✅.
  **Errored** (⚠️) tokens don't block — they ride along with their error text
  inline. Tokens are expanded into the prompt; the reply streams in **below
  `---`**, and a fresh `--- user ---` turn is appended for your reply.
- The template above `---` is the **shared** phase template — editing + saving
  updates it for every node of that phase.

## Commands & keymaps

| Command | Keymap (in `.ccw`) | Effect |
|---|---|---|
| `:ConductorBuild` | `<localleader>cb` | Scan the doc, open the detail split, spawn nothing — just read |
| `:ConductorOpen` | `<localleader>co` | Focus the detail split for the node under the cursor |
| `:ConductorContext` | `<localleader>cx` | Run the phase's `context` providers → terse `## Context` block |
| `:ConductorWorktree` | `<localleader>cw` | Create the **git worktree** for the worktree under the cursor (see below) |
| `:ConductorSend` | `<localleader>cc` | Send the focused node |
| `:ConductorCompact` | `<localleader>ck` | Compact a visual range in place (or the whole buffer) |
| `:Conductor <action>` | | Run a named action (tab-completes) |
| `:ConductorSync` | | Re-scan `[split <id>]` markers (also runs on `:w`) |
| | `<localleader>cn` | **Jump to any node** (fuzzy, by `repo / worktree / phase / id`) |
| | `<localleader>ca` | **Run an action** from a picker |

The pickers (use `vim.ui.select`, so Telescope-backed if you have
`telescope-ui-select`):

| Key | Picker | Inserts / does |
|---|---|---|
| `<localleader>ci` | capability | `{{skill:…}}` over skills + tools + providers (with descriptions) |
| `<localleader>cm` | marker | `--- user ---` · `--- assistant ---` · `--- ctx start` · `---` |
| `<localleader>cv` | variable | `${repo}` `${worktree}` `${phase}` `${node}` `${cwd}` `${tools}` `${skills}` `${address}` (live values previewed) |
| `<localleader>cn` | jump-to-node | moves the tree cursor to a node and shows it |
| `<localleader>ca` | run-action | runs a configured action on the focused node |
| `<localleader>cg` | git branches | `git fetch` + `git branch -a` in the worktree → insert a branch (local/remote/current tagged) |

In a **composer (node) buffer**: `<localleader>cc` save=send · `<localleader>cu`
jump to the `--- user ---` turn · `<localleader>cz`/`cZ` expand/collapse a token ·
`<localleader>ck` compact (visual selection, or whole buffer in normal mode) ·
`<localleader>crx` exclude selection from context · `<localleader>crc` clear excludes ·
plus the pickers above (`ci` `cm` `cv` `cn` `ca`).

## Capabilities

- **Tools** — executable scripts (bash or any shebang) in a `tools` dir. They
  read their argument on **stdin**, run in the worktree's cwd, and return
  **stdout**. The LLM calls them by name in an agentic loop. First `# ` comment
  = description. Add a tool = drop a script.
- **Providers** — `{ gather = <shell cmd>, summarize?, description? }`. Used two
  ways: pre-run into a node's `## Context` block (`context:`), and/or LLM-callable
  on demand (`tools:`).
- **Skills** — `.md` prompt files referenced by name; their text is injected. An
  optional `--- \n description: … \n ---` frontmatter line gives the picker a
  one-line summary (searchable in Telescope) and is stripped from the injected
  prompt. Tools use their first `# ` comment; providers use their `description`.
- **Permissions** — every tool call is classified **approved** (silent),
  **banned** (refused), or **ask** (prompted Yes/No/Always). Config-authored
  tokens/providers are trusted.

## Actions & extension (no core changes)

**Actions** are declarative — an instruction + a named applier:

```lua
require("conductor").setup({
  actions = {
    compact = { instruction = "Compact this note…", apply = "replace_buffer" },
    tldr    = { instruction = "One-line TL;DR.",     apply = "replace_buffer" },
    bullets = { instruction = "Rewrite as bullets.", apply = "replace_buffer" },
  },
})
```

Run with `:Conductor bullets`. **Appliers** are named functions (`replace_buffer`,
`append_buffer`, `prepend_buffer` built in); add your own:

```lua
local cc = require("conductor")
cc.define("extract_to", function(req, api, text) api.set("other/node/addr", text) end)
cc.on("before_send", function(req, api) --[[ mutate req.system/req.prompt/req.apply ]] end)
```

## Backend

Any OpenAI-compatible `/v1/chat/completions` server. The `openai` adapter
streams responses and handles reasoning models (`reasoning_content`), with
`think = false` to request direct answers. An `anthropic` adapter is also
included (`api_key` / `$ANTHROPIC_API_KEY`).

## Layout

```
lua/conductor/
  init.lua            entry: state, opts, registries, build, resolve_node
  core/ui.lua         panes, two-region buffers, node-content API, glyphs
  core/request.lua    prompt pipeline, agentic tool loop, gate, providers, context, actions
  core/compose.lua    {{skill}} tokens (async), expand/collapse, send window + gate, picker
  llm.lua             OpenAI/Anthropic adapters, streaming, tool loop
  regions.lua lines.lua store.lua paths.lua shell.lua  (pure/IO primitives)
  config.lua format.lua cdoc.lua tools.lua permissions.lua
examples/             demo.ccdef, demo.ccw, tools/ (stub pack), skills/, phases/
```

> The tools in `examples/tools/` are `printf` placeholders — swap each `printf`
> for the real command (`rg`, `git`, …) when you point it at a real worktree.
