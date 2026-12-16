# review.nvim

Review a change in Neovim before you open the pull request.

[differential](https://github.com/thepartly/differential) groups the hunks of the change by
intent, rates each group (focus, skim or noise), and orders the groups so that a definition comes
before its callers. review.nvim shows one group at a time: its description, then its diff, file by
file. The sidebar lists every group with its stats, and the files of the current group as a tree.
Comment threads from `.code-review/` show in full under the lines they are about, on added or
removed lines.

## Requirements

- Neovim 0.12 or later.
- git. Hunks follow your `diff.algorithm` setting, for example `git config --global diff.algorithm histogram`.
- Rust, to build `dfrn`, the sidecar that runs differential's engine.
- `dfr` from `cargo install differential`. The grouping agent runs `dfr agent --doc` to read the class table.
- A grouping agent: Claude Code (`claude`) or OpenCode (`opencode`).

## Install

With lazy.nvim:

```lua
{
  dir = "~/Code/review.nvim",
  build = "cargo build --release --manifest-path dfrn/Cargo.toml",
  cmd = "Review",
  opts = {},
}
```

### OpenCode as the grouping agent

The opencode backend runs an agent that denies everything, then allows reads and the three
commands the grouping prompt needs. Install it, then make one real call to prove it is read-only:

```sh
dfrn/target/release/dfrn agent-file > ~/.config/opencode/agents/review-grouper.md
dfrn/target/release/dfrn probe --backend opencode --model claude-agent/sonnet
```

The probe must report `ok` for all four checks: spawn, stdin, fetch and write. Run it again after
you change the agent file or upgrade OpenCode. Then configure the plugin:

```lua
opts = { backend = "opencode", model = "claude-agent/sonnet" }
```

## Use

- `:Review` reviews the branch and the uncommitted work against the merge-base with the default branch.
- `:Review main..HEAD`, `:Review main...feature` or `:Review HEAD~3 HEAD` review a range.

The whole change shows at once, in file order. Grouping runs in the background: a float in the
corner of the diff shows the stage and the time so far. When it is done, the review switches to the
first group. A cached grouping returns at once. If the model's answer is not valid JSON, dfrn asks
once more, and caches only an answer that parses.

| Key | Action |
| --- | --- |
| `]g` `[g` | Next or previous group |
| `]f` `[f` | Next or previous file in the group |
| `]c` `[c` | Next or previous hunk |
| `]r` `[r` | Next or previous comment thread, into the next group at the end |
| `<leader>rl` | All threads to the quickfix list |
| `<leader>rc` | Comment on the line, or on the selected lines in visual mode |
| `<leader>rr` | Reply to the thread on the line |
| `<leader>ro` | Resolve or reopen the thread on the line |
| `t` | Toggle unified and split layout |
| `za` | Open a fold: skim groups fold all but one example of each shape |
| `gf` | Open the file at this line |
| `R` | Group again, without the cache |
| `<CR>` | In the sidebar: show the group, or jump to the file |
| `q` | Close the review |
| `g?` | List the keys |

To write a comment or a reply, type it in the buffer that opens and write it with `:w`. To cancel,
use `:q!`.

## Configuration

```lua
require("review").setup({
  backend = "claude-code", -- or "opencode"
  model = nil,             -- provider/model for opencode
  layout = "unified",      -- or "split"
  context = 3,             -- unchanged lines around each hunk
  sidebar_width = 52,
  prose_width = 100,       -- wrap width for descriptions and threads
  author = vim.env.USER,   -- your name on comments
  dfrn = nil,              -- path to dfrn; default is this checkout's build
})
```

## Comment threads

A thread is one Markdown file in `.code-review/` at the root of the working tree, as
`git rev-parse --show-toplevel` gives it. Each linked worktree therefore has its own threads: a
review opened in a worktree reads that worktree's `.code-review/`, and the `review_comment` tool
writes to the worktree of the file it comments on. The format is the one
[code-review.nvim](https://github.com/choplin/code-review.nvim) uses. The file name prefix is the
status: `action-required_`, `waiting-review_` or `resolved_`. review.nvim adds one optional
frontmatter key, `side: old`, for a thread on a removed line. It keeps all other keys when it
writes a file.

A thread keeps the text it was written about in its `## Context` block. When the code moves,
review.nvim finds that text again:

1. The text is still at its line: the thread shows there.
2. The text is somewhere else in the file: the thread shows at the nearest match, marked `moved`.
3. The text is gone: the thread is orphaned. It shows in the quickfix list (`<leader>rl`) only.

The quickfix list also holds threads on files outside the reviewed change.

## Tests

```sh
make test
```

The tests make no model calls.

## How it works

`dfrn serve` links `differential-engine` and speaks JSON lines on stdio:

| Method | Answer |
| --- | --- |
| `open` | The plan document and the text of each hunk |
| `file_sides` | The old and new text of each file |
| `group` | Starts grouping. Progress and the grouped document come as events |
| `cancel` | Stops grouping |

The engine reads hunks from `git diff-tree`, which ignores `diff.algorithm`. dfrn adds
`--diff-algorithm` from your git config to that one call.
