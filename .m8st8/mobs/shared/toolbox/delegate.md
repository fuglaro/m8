
* :toolbox::delegate
  > > Delegate a bounded task with clear objectives, scope, and constraints.
  >
  > ```bash md
  > if [ -n "${__chatID__:-}" ]; then
  >   chatID=$__chatID__
  >   fresh=()
  > else
  >   chatID=$(od -An -N5 -tx1 /dev/urandom | tr -d ' \n')
  >   fresh=(--new)
  > fi
  > # Keep the continuation address even if this command is interrupted before it can answer.
  > printf 'delegate chatID=%s\n' "$chatID" >&2
  > if "$M8" say --answer --unwrap "${fresh[@]}" --mob "$__mob__" --agent "$__agent__" --chat delegated --chat "$chatID" -- "$__task__"; then
  >   printf '\n\n[Use chatID=%s to continue the conversation]\n' "$chatID"
  > else
  >   status=$?
  >   printf '\nDelegate failed (exit %s); continue with chatID=%s\n' "$status" "$chatID" >&2
  >   exit "$status"
  > fi
  > ```
  > * `mob` **string**
  >   The mob containing the target agent.
  > * `agent` **string**
  >   The agent name relative to the mob.
  > * `task` **string**
  >   The task to complete and any relevant scope or constraints.
  > * `chatID?` **string**
  >   The chat ID to resume, if not starting fresh.
* :toolbox::delegate

