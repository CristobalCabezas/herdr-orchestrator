#!/usr/bin/env bash
# orchestrator.sh — Claude plans and writes the code, Antigravity (Gemini) reviews it.
# Usage (from a herdr pane, at the root of a git repo):
#   ./orchestrator.sh "Add JWT authentication to the /api/users endpoint"
# Optional variables:
#   MAX_ROUNDS=3          maximum number of review rounds
#   REVIEWER_KIND=...     herdr agent kind for the reviewer (default: antigravity-cli)
#   REVIEWER_ARGS="..."   flags for agy (default: --mode accept-edits)
# Resume an interrupted run (reuses the panes and .orq/TASK.md):
#   START_ROUND=2 CODER_PANE=wA:p2 REVIEWER_PANE=wA:p3 ./orchestrator.sh
set -euo pipefail
REVIEWER_KIND="${REVIEWER_KIND:-antigravity-cli}"
START_ROUND="${START_ROUND:-1}"
MAX_ROUNDS="${MAX_ROUNDS:-3}"
ROOT="$(git rev-parse --show-toplevel)"
ORQ="$ROOT/.orq"

if [ "$START_ROUND" -gt 1 ] && [ -z "${1:-}" ]; then
  # Also accept TAREA.md left over from the Spanish version of this script.
  if   [ -f "$ORQ/TASK.md" ];  then TASK="$(cat "$ORQ/TASK.md")"
  elif [ -f "$ORQ/TAREA.md" ]; then TASK="$(cat "$ORQ/TAREA.md")"
  else echo "No .orq/TASK.md found to resume from."; exit 1
  fi
else
  TASK="${1:?Pass the task as a quoted argument}"
fi

# --- Checks -------------------------------------------------------------------
[ "${HERDR_ENV:-}" = "1" ] || { echo "Run this script inside a herdr pane."; exit 1; }
for bin in herdr claude agy jq git; do
  command -v "$bin" >/dev/null || { echo "'$bin' is missing from PATH."; exit 1; }
done

mkdir -p "$ORQ"
exclude() { grep -qxF "$1" "$ROOT/.git/info/exclude" 2>/dev/null || echo "$1" >> "$ROOT/.git/info/exclude"; }
exclude '.orq/'
# If the script lives inside the repo, keep `git add -A` from staging it.
SCRIPT_ABS="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
case "$SCRIPT_ABS" in "$ROOT"/*) exclude "/${SCRIPT_ABS#"$ROOT"/}" ;; esac
# Only delete the markers of the rounds about to be (re)run.
for ((N=START_ROUND; N<=MAX_ROUNDS; N++)); do rm -f "$ORQ/coder-$N.done" "$ORQ/review-$N.done"; done
# zsh escapes ? = # & when pasting URLs; inside quotes those backslashes stay literal.
TASK=$(sed -E 's/\\([?=#&])/\1/g' <<<"$TASK")
printf '%s\n' "$TASK" > "$ORQ/TASK.md"

# --- Wait for an agent to create its marker file ------------------------------
wait_for() { # $1 = marker file, $2 = agent label
  echo "⏳ Waiting for $2 (if it gets stuck, herdr marks it as 'blocked' in the sidebar)..."
  until [ -f "$1" ]; do sleep 5; done
}

# --- Send a message to an agent -----------------------------------------------
# Target the pane, not the name: herdr loses the name ("agent_not_found") if
# the agent restarts its session. If agent prompt still fails, type the text
# straight into the pane and send Enter separately (TUIs need it that way).
send() { # $1 = pane, $2 = message
  if ! herdr agent prompt "$1" "$2" >/dev/null 2>&1; then
    echo "↪ agent prompt failed on $1; typing directly into the pane."
    herdr pane send-text "$1" "$2" >/dev/null
    sleep 1
    herdr pane send-keys "$1" enter >/dev/null
  fi
}

# --- Layout: Claude on the right, reviewer below Claude -----------------------
if [ -n "${CODER_PANE:-}" ] && [ -n "${REVIEWER_PANE:-}" ]; then
  CLAUDE_PANE="$CODER_PANE"; AGY_PANE="$REVIEWER_PANE"; REUSE=1
  echo "♻ Reusing panes: Claude=$CLAUDE_PANE, reviewer=$AGY_PANE"
else
  REUSE=0
  CLAUDE_PANE=$(herdr pane split --current --direction right --cwd "$ROOT" | jq -r '.result.pane.pane_id')
  AGY_PANE=$(herdr pane split "$CLAUDE_PANE" --direction down --cwd "$ROOT" | jq -r '.result.pane.pane_id')
fi

# A new pane takes a moment to load its shell (.zshrc, nvm, oh-my-zsh...).
# Meanwhile herdr answers "agent_pane_busy", so we retry.
start_agent() { # $1 = name, $2 = kind, $3 = pane, rest = agent args
  local name="$1" kind="$2" pane="$3"; shift 3
  local output
  for attempt in $(seq 1 30); do
    if output=$(herdr agent start "$name" --kind "$kind" --pane "$pane" --timeout 60000 -- "$@" 2>&1); then
      echo "✅ $name started in $pane"; return 0
    fi
    if grep -q agent_pane_busy <<<"$output"; then sleep 1; continue; fi
    echo "❌ Could not start $name: $output"; exit 1
  done
  echo "❌ Pane $pane never became an available shell: $output"; exit 1
}

if [ "$REUSE" -eq 0 ]; then
  # Claude accepts edits without asking; shell commands still require approval.
  start_agent coder claude "$CLAUDE_PANE" --permission-mode acceptEdits

  # Reviewer: Antigravity CLI (agy), Gemini CLI's successor. accept-edits lets it
  # write REVIEW-N.md without confirmation; commands still require approval.
  # REVIEWER_ARGS lets you pass other flags, e.g. REVIEWER_ARGS="--mode auto".
  read -r -a AGY_ARGS <<<"${REVIEWER_ARGS:---mode accept-edits}"
  start_agent reviewer "$REVIEWER_KIND" "$AGY_PANE" "${AGY_ARGS[@]}"
fi

# --- Plan/code → review loop --------------------------------------------------
for ((N=START_ROUND; N<=MAX_ROUNDS; N++)); do
  if [ "$N" -eq 1 ]; then
    cat > "$ORQ/coder-$N.md" <<EOF
You are the developer. The task is in .orq/TASK.md.
If the task starts with /name, load and use the "name" skill or command to carry it out.
1. Write your plan to .orq/PLAN.md (steps, files to touch, risks).
2. Implement the plan and run the project's tests.
3. When done, run \`git add -A\` (do not commit).
4. As the very last step, create the empty file .orq/coder-$N.done
EOF
  else
    cat > "$ORQ/coder-$N.md" <<EOF
The review is in .orq/REVIEW-$((N-1)).md.
1. Fix every finding marked BLOCKER or MAJOR (or BLOQUEANTE / IMPORTANTE). If you
   disagree with one, explain why in .orq/RESPONSE-$N.md instead of changing the code.
2. Re-run the tests, then \`git add -A\` (do not commit).
3. As the very last step, create the empty file .orq/coder-$N.done
EOF
  fi
  send "$CLAUDE_PANE" "Read .orq/coder-$N.md and follow those instructions exactly."
  wait_for "$ORQ/coder-$N.done" "Claude (round $N)"

  cat > "$ORQ/reviewer-$N.md" <<EOF
You are the code reviewer. Do NOT modify any project code.
Context: task in .orq/TASK.md and plan in .orq/PLAN.md$( [ "$N" -gt 1 ] && echo "; the developer's response is in .orq/RESPONSE-$N.md if it exists" ).
1. Review the changes with \`git diff --cached\`.
2. Look for bugs, edge cases, security issues, missing tests and deviations from the plan.
3. Write .orq/REVIEW-$N.md with a list of findings, each labeled
   BLOCKER, MAJOR or MINOR, with file and line.
4. The last line of REVIEW-$N.md must be exactly
   "VERDICT: APPROVED" (if there is no BLOCKER or MAJOR) or "VERDICT: CHANGES".
5. As the very last step, create the empty file .orq/review-$N.done
EOF
  send "$AGY_PANE" "Read .orq/reviewer-$N.md and follow those instructions exactly."
  wait_for "$ORQ/review-$N.done" "Antigravity (round $N)"

  if tail -n 1 "$ORQ/REVIEW-$N.md" | grep -q "VERDICT: APPROVED"; then
    herdr notification show "✅ Antigravity approved the changes (round $N)" || true
    echo "✅ Approved in round $N. Check with 'git diff --cached' and commit yourself."
    exit 0
  fi
  echo "🔁 Antigravity requested changes (round $N). See .orq/REVIEW-$N.md"
done

herdr notification show "⚠️ No approval after $MAX_ROUNDS rounds" || true
echo "⚠️ Reached MAX_ROUNDS=$MAX_ROUNDS without approval. Decide using .orq/REVIEW-*.md"
exit 2
