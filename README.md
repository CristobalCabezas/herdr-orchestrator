# herdr-orchestrator.sh

A small Bash orchestrator that runs two AI coding agents side by side inside [herdr](https://herdr.dev):

- **Claude Code** (`claude`) plans the work and writes the code.
- **Antigravity CLI** (`agy`, Gemini CLI's successor) reviews the changes.

The script loops **code → review → fix** until the reviewer approves or a maximum number of rounds is reached. It never commits; the final commit is always yours.

## How it works

1. The script splits your current herdr pane into two new panes: Claude on the right and the reviewer below Claude.
2. It starts both agents with `herdr agent start`.
3. Each round, it writes instructions to `.orq/*.md` and sends each agent a one-line prompt telling it to read that file. Short prompts avoid issues with multi-line input in agent TUIs.
4. The agents share work through files and git, not through their terminals:
   - Claude writes a plan, implements it, runs the tests, stages everything with `git add -A` and creates `.orq/coder-N.done`.
   - The reviewer reads `git diff --cached`, writes `.orq/REVIEW-N.md` and creates `.orq/review-N.done`.
5. If the last line of `REVIEW-N.md` is `VERDICT: APPROVED`, the script stops successfully. Otherwise Claude gets the review and the next round starts.

```
round 1:  Claude ─ plan + code ─▶ git add -A ─▶ agy ─ review ─▶ VERDICT?
                                                                  │
round 2+: Claude ◀─ fix findings from REVIEW-(N-1).md ◀── CHANGES ┘
                                                     APPROVED ──▶ done
```

## Requirements

| Tool | Notes |
|---|---|
| [herdr](https://herdr.dev) | `curl -fsSL https://herdr.dev/install.sh \| sh` or `brew install herdr` |
| Claude Code (`claude`) | Signed in |
| Antigravity CLI (`agy`) | Signed in. Gemini CLI no longer works for individual accounts |
| `jq`, `git` | Used to parse herdr output and to diff and stage changes |

One-time setup:

```bash
# Better agent-state detection in herdr
herdr integration install claude
herdr integration install antigravity-cli

# Sign in to agy interactively once, then quit with /quit.
# An interactive login inside an automated pane would stall the run.
agy
```

Make the script executable:

```bash
chmod +x herdr-orchestrator.sh
```

## Usage

Run the script **from a herdr pane**, at the **root of a git repository**:

```bash
./herdr-orchestrator.sh "Add JWT authentication to the /api/users endpoint"
```

With options:

```bash
MAX_ROUNDS=5 REVIEWER_ARGS="--mode auto" ./herdr-orchestrator.sh "Refactor the booking service"
```

### Options (environment variables)

| Variable | Default | Description |
|---|---|---|
| `MAX_ROUNDS` | `3` | Maximum code → review rounds |
| `REVIEWER_KIND` | `antigravity-cli` | herdr agent kind for the reviewer. If your herdr version names it differently, check `herdr agent start --help` |
| `REVIEWER_ARGS` | `--mode accept-edits` | Flags passed to `agy` |
| `START_ROUND` | `1` | Round to start from (see [Resuming](#resuming-a-run)) |
| `CODER_PANE` | — | Existing pane ID running Claude (resume only) |
| `REVIEWER_PANE` | — | Existing pane ID running the reviewer (resume only) |

### Tips for writing the task

- **Skills and slash commands.** A task that starts with `/name` (for example `/ui-ux-pro-max ...`) tells Claude to load that skill or command. The task reaches Claude through a file, so the slash command is not typed into the prompt directly.
- **URLs.** zsh adds backslashes to URLs when you paste them (`\?`, `\=`, `\#`). The script removes them automatically.
- **Private links.** Claude Code cannot open private pages such as claude.ai artifacts. Export the content (HTML, PDF, image) into the repo and reference the file path in the task.
- **Node and other tooling.** The agents inherit the pane's shell. If your project needs a specific Node version, activate it (for example `nvm use 22`) before running the script so the tests can run.

## Automatic reviews inside Claude Code

`agy-review-hook.sh` runs the same review loop without panes or a separate script. When Claude finishes a turn that changed code, the hook sends the diff to `agy --print`. BLOCKER and MAJOR findings go back to Claude, which fixes them and is reviewed again, up to 3 reviews per prompt. MINOR findings are only shown to you.

Register it in `~/.claude/settings.json` for both events, using the absolute path:

```json
{
  "hooks": {
    "UserPromptSubmit": [
      { "hooks": [{ "type": "command", "command": "/path/to/agy-review-hook.sh", "timeout": 30 }] }
    ],
    "Stop": [
      { "hooks": [{ "type": "command", "command": "/path/to/agy-review-hook.sh", "timeout": 600 }] }
    ]
  }
}
```

Then turn it on in each repository where you want reviews. It is off by default because a review sends your prompt and code to Antigravity:

```bash
git config agy-review.enabled true     # on
git config agy-review.enabled false    # off
```

To skip the review once, include `#noreview` anywhere in your prompt. Reviews resume with the next prompt, and the skipped changes are not reviewed later. The exception is when earlier changes were still waiting for a review: the next review then covers both.

- It reviews what changed since you sent the prompt, including new files and commits made during the turn.
- Changes only to Markdown, lock files, `.env*`, `*.pem` or `*.key` do not trigger a review, and those files are left out of the diff. Antigravity can still read other files in the workspace.
- If `agy` fails, times out or returns no valid review, you see a warning and the changes are retried the next time Claude stops. A failure never counts as an approval.
- If Claude disagrees with a finding and leaves the code as is, the hook shows you the finding and lets the turn end.
- It never stages, commits or edits your files.

## Output files

Everything lives in `.orq/`, which the script adds to `.git/info/exclude` so it is never committed.

| File | Written by | Content |
|---|---|---|
| `TASK.md` | script | The task you passed |
| `PLAN.md` | Claude | Steps, files to touch, risks |
| `coder-N.md` / `reviewer-N.md` | script | Instructions sent to each agent in round N |
| `REVIEW-N.md` | reviewer | Findings labeled BLOCKER / MAJOR / MINOR, ending with `VERDICT: APPROVED` or `VERDICT: CHANGES` |
| `RESPONSE-N.md` | Claude (optional) | Why Claude disagrees with a finding instead of changing the code |
| `coder-N.done` / `review-N.done` | agents | Empty markers that tell the script a step has finished |

If the script itself lives inside the repo, it is also added to `.git/info/exclude` so `git add -A` does not stage it.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | The reviewer approved. Review with `git diff --cached`, then commit |
| `1` | Setup error: not in herdr, missing tool, or an agent failed to start |
| `2` | `MAX_ROUNDS` reached without approval. Read `.orq/REVIEW-*.md` and decide |

## Resuming a run

You can resume from any round, reusing the panes where the agents are already running. Do this if the script crashed, you stopped it with `Ctrl+C`, a herdr command failed, or you want more rounds after hitting `MAX_ROUNDS`.

### 1. Find the pane IDs

The script prints them at startup (`✅ coder started in wA:p2`). You can also list them:

```bash
herdr pane list --workspace "$HERDR_WORKSPACE_ID"
```

### 2. Pick the round to start from

Look at the markers in `.orq/`:

| What exists | Start from |
|---|---|
| `coder-N.done` and `review-N.done`, verdict `CHANGES` | `N + 1` |
| `coder-N.done` only (the review never finished) | `N`. The coder step reruns too, so delete nothing by hand |
| Nothing for round N | `N` |

For round 1 with no useful work yet, start over instead of resuming.

### 3. Resume

```bash
START_ROUND=2 CODER_PANE=wA:p2 REVIEWER_PANE=wA:p3 ./herdr-orchestrator.sh
```

- If you give no task argument, the script reuses `.orq/TASK.md`. It also accepts `.orq/TAREA.md` from the older Spanish version.
- To change the task, pass a new one as the argument.
- Only the markers for rounds `START_ROUND` through `MAX_ROUNDS` are deleted. Earlier reviews and plans stay untouched.
- `MAX_ROUNDS` is an absolute round number, not a count of extra rounds. To get two more rounds after round 3, use `START_ROUND=4 MAX_ROUNDS=5`.

### If an agent pane is gone

If you closed a pane, or the agent in it exited, start the agent again by hand in a shell pane:

```bash
claude --permission-mode acceptEdits     # coder pane
agy --mode accept-edits                  # reviewer pane
```

Then resume with those pane IDs. You can also skip `CODER_PANE` and `REVIEWER_PANE` to let the script create fresh panes. Claude will then start without memory of earlier rounds, but everything it needs is in `.orq/` and the staged diff.

## Troubleshooting

| Error | Cause | Fix |
|---|---|---|
| `agent_pane_busy ... is not an available shell` | A new pane was still loading its shell | Handled automatically: the script retries for up to 30 s. If it persists, check for slow shell startup (`.zshrc`) |
| `agent_not_found` | herdr lost the agent's name after the agent restarted its session | Handled automatically: the script targets panes by ID and, if needed, types the prompt directly. Resume if a run stopped on this |
| `This client is no longer supported for Gemini Code Assist` | Gemini CLI was retired | Use Antigravity CLI (`agy`). The script already does |
| Script waits forever at `⏳ Waiting for ...` | The agent is waiting for approval, crashed, or never created its `.done` file | Look at the agent's pane, since herdr marks it `blocked` in the sidebar. Approve or answer. If the agent finished without the marker, create it yourself: `touch .orq/coder-N.done` |
| Unwanted files staged | `git add -A` stages everything, including files that were already dirty | Unstage them, e.g. `git restore --staged path/`, ideally before starting |
| Unknown reviewer kind | Your herdr version names Antigravity differently | `REVIEWER_KIND=<name> ./herdr-orchestrator.sh ...` |

## Safety notes

- Both agents start in **accept-edits** mode. They edit files without asking, but shell commands still require approval, so a run may pause until you approve something in a pane.
- For fully unattended runs you can pass more permissive flags, such as `--dangerously-skip-permissions` for Claude in the script or `REVIEWER_ARGS="--mode auto"` for agy. Only do this in a container, VM or throwaway worktree.
- The script **never commits**. Always read `git diff --cached` before committing.
# herdr-orchestrator
