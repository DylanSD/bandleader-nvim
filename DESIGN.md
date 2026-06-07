# Conductor — design & recreate guide

A single Neovim working document that supervises **many git worktrees across
many repos at once**: one agent process per worktree, output routed into
predefined, addressed nodes of an outline. This file is the complete spec and a
step-by-step guide to rebuild it from scratch.

---

## 1. Concept

- **Problem:** orchestrate parallel agent work across many worktrees and see it
  all land in one place, with each result routed to a known location.
- **Hard constraint:** Neovim has one global `cwd`, so concurrent per-worktree
  work cannot use in-process tools. **Solution: one subprocess per worktree,**
  each spawned with its own `cwd`. Agents do their own file ops inside that
  process. This is proven by the mock backend (see §9).
- **Protocol:** talk to each agent over a JSON-lines protocol shaped like ACP
  (Agent Client Protocol), so a real ACP agent (pi / Claude Code / Codex) drops
  in by swapping only the backend command + cwd. *Not* A2A (that is networked
  agent-to-agent; unnecessary for local worktrees).

## 2. Two files, two filetypes

| File | Filetype | Volatility | Holds |
|------|----------|-----------|-------|
| `*.conductor` | `conductor` | stable | global config + repos + agents (capabilities) |
| `*.cdoc` | `cdoc` | volatile | the live outline; active worktrees; results |

The working doc (`*.cdoc`) begins with a `conductor: <name\|path>` line pointing
at its config. Worktrees are added/removed in the `.cdoc` daily; the
`.conductor` config rarely changes.

```
┌─ conductors/ypf-nimbus.conductor   (STABLE)
│    conductor name · global(instructions/tools/skills)
│    repos → root + agents(plan, implementation) → template/skills/tools
├─ phases/plan.md, phases/implementation.md      (phase sub-node templates)
├─ skills/…                                        (skill files; passed by path)
└─ work/today.cdoc                   (VOLATILE)
     conductor: Yahoo conductor      ← pointer to the config
     ypf
       yfuds_108_loan_issue   → process, cwd = ypf.root/worktree
         plan / implementation  ← expanded from config templates
     nimbus
       ypf_1 …
```

## 3. The `.conductor` / `.cdoc` text format

Custom format — deliberately **not** YAML or Markdown. (Markdown italicizes
underscores, mangling branch names like `yfuds_108_loan_issue`.)

Rules:

- 2-space indent = nesting. No tabs.
- `# …` is a comment.
- **A colon appears only when the value is on the same line:** `template: x`,
  or an inline list `tools: [a, b, c]`.
- **Headings have no colon**; their value/children are the indented lines below.
  - children all bare leaves → a **list** (or a **scalar** if exactly one)
  - children are headings or `key:` lines → a **map**
- Values are literal to end of line — `_`, `/`, `~`, `.` need no quoting.

Needs a small custom parser (~50 lines); it is not YAML-compatible because
headings drop the colon and lists drop the `-`.

## 4. Semantics

- `global.instructions` → **always applied** to every agent (base layer).
- `global.tools` / `global.skills` → **defaults, fully replaced** by an agent's
  own list when it specifies one.
- `repos` wrapper is kept so a repo is unambiguous vs a config section, and new
  top-level sections can be added later without hard-coding reserved names.
- Worktrees are **never** in the config — they live in the working doc.

## 5. Identifier / address scheme

The hierarchy path *is* the identifier, used in config, buffer, and protocol:

| Address | Points at |
|---------|-----------|
| `ypf/yfuds_108_loan_issue` | a worktree → one agent process, cwd `<root>/<worktree>` |
| `ypf/yfuds_108_loan_issue/plan` | a phase → carries template + skills + tools |
| `ypf/yfuds_108_loan_issue/plan/discussion` | a leaf node → where output lands |

## 6. Full config example — `conductors/ypf-nimbus.conductor`

````
conductor
  Yahoo conductor

global
  instructions          # always applied to every agent
    ~/dev/conductor/AGENTS.md
    ~/dev/conductor/house-style.md
  tools                 # default; replaced by an agent's own tools
    ~/dev/conductor/tools/common
  skills                # default; replaced by an agent's own skills
    ~/.claude/skills

repos
  ypf
    root
      ~/ydev/ypf
    agents
      plan
        template: ./phases/plan.md
        skills:   [problem-solving]
        tools:    [read_file, grep_search, file_search, ask_questions]
      implementation
        template: ./phases/implementation.md
        skills:   [code-workflow]
        tools:    [read_file, insert_edit_into_file, create_file, run_command, get_diagnostics]

  nimbus
    root
      ~/ydev/nimbus
    agents
      plan
        template: ./phases/plan.md
        skills:   [problem-solving]
        tools:    [read_file, grep_search, file_search, ask_questions]
      implementation
        template: ./phases/implementation.md
        skills:   [code-workflow]
        tools:    [read_file, insert_edit_into_file, create_file, run_command, get_diagnostics]
````

## 7. Working doc example — `work/today.cdoc`

````
conductor: Yahoo conductor      # links to the config

ypf
  yfuds_108_loan_issue          # cwd = ~/ydev/ypf/yfuds_108_loan_issue
    plan
      solution
      discussion
    implementation
      features
      verification
  yfuds_28_durable_link
    plan
      solution
      discussion
    implementation
      features
      verification

nimbus
  ypf_1
    plan
      solution
      discussion
    implementation
      features
      verification
````

Phase sub-nodes (`solution`, `discussion`, `features`, `verification`) are
**expanded from the config's agent templates** when a worktree is added — not
hand-written.

## 8. Phase templates & the JSON protocol

`phases/plan.md`:

````
solution
discussion
````

`phases/implementation.md`:

````
features
verification
````

Conductor → agent (one JSON per line on stdin):

````json
{ "type": "run_phase",
  "address": "ypf/yfuds_108_loan_issue/plan",
  "cwd": "/Users/<you>/ydev/ypf/yfuds_108_loan_issue",
  "template": "/abs/phases/plan.md",
  "skills":   ["/abs/skills/problem-solving.md"],
  "tools":    ["read_file", "grep_search", "file_search", "ask_questions"] }
````

Agent → conductor (routed by `address`, relative to the phase):

| `type` | fields | effect |
|--------|--------|--------|
| `cwd` | `cwd` | proves isolation; annotates worktree header |
| `message` | `address`, `text` | append a line under that node |
| `step_done` | `index` | tick the Nth `- [ ]` checkbox |
| `tool` | `address`, `text` | append tool/commit output |
| `done` | `address` | phase finished |

## 9. The mock that already exists

A working proof of concept lives in this repo (mock backend = a real subprocess
per worktree, so isolation is genuinely proven):

```
lua/conductor/init.lua      commands, config, spawns 1 agent per worktree, routes events
lua/conductor/outline.lua   indent-outline render + address→node resolution + checkbox ticking
lua/conductor/agent.lua     vim.system subprocess per worktree, JSON-lines protocol
scripts/mock_agent.lua      fake ACP-shaped agent (the swappable backend)
plugin/conductor.lua        :ConductorOpen / :ConductorRunAll / :ConductorSubmit / :ConductorStop
```

Verified headlessly: 3 worktrees → 3 processes in 3 distinct cwds (incl.
`worktree1` vs `worktree10` disambiguation), checkboxes ticked, messages routed
to the right nodes, concurrently.

## 10. How to recreate, in order

1. **Outline + addressing** (`outline.lua`): render an indent outline; resolve
   an address (`repo/worktree/phase/node`) to a buffer position; append a child
   line under a node; tick the Nth checkbox; annotate a header. Use bare-line
   lists; tolerate a header annotation when matching (don't confuse
   `worktree1`/`worktree10`).
2. **Agent transport** (`agent.lua`): `vim.system` one subprocess per worktree
   with `cwd` set and `env` merged from `vim.fn.environ()`; buffer stdout and
   split on `\n`; `vim.json.decode` each line; `vim.schedule` the routing.
   `:write` JSON requests to stdin; `:kill` to stop.
3. **Mock backend** (`scripts/mock_agent.lua`): run via `nvim --headless -l`;
   emit a `cwd` event on launch (proves isolation); on `start`/`run_phase`,
   stream `message`/`step_done`/`tool` then `done`.
4. **Orchestrator** (`init.lua` + `plugin/conductor.lua`): commands to open,
   run all, submit the node under cursor, stop; route events to the outline.
5. **`.conductor` parser** (~50 lines): implement §3. Output a table of
   `{ conductor, global, repos = { <repo> = { root, agents = { <agent> =
   { template, skills, tools } } } } }`.
6. **Filetypes**: register `conductor` and `cdoc` filetypes (folding +
   highlighting). `.cdoc` first line `conductor:` resolves to a `.conductor`.
7. **Wire config → doc**: opening a `.cdoc` reads its config, expands each
   worktree's phases from templates, assembles the `run_phase` JSON from config
   (template/skills/tools/instructions, with replace semantics) + doc (worktree,
   cwd), and spawns one process per worktree.
8. **Real backend**: replace `mock_agent.lua` with an ACP connection (e.g. pi at
   `~/projects/pi`) — only the spawn command + cwd change; the event protocol
   and routing stay identical.

## 11. Open items

- Should `global.instructions` also be replaceable (currently always-applied)?
- Process model: one process per **worktree** (phases share cwd/context) vs per
  **worktree×phase** (cleaner tool/permission isolation).
- Worktree entry: typed names vs picked from `git worktree list`.
- Robustness: switch line-scan addressing to **extmark anchors** once nodes are
  hand-edited heavily.
- Final extension names (`.conductor` / `.cdoc` are defaults).
