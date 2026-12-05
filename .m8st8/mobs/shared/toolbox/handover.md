* :toolbox::handover
* :toolbox::handover
  > > Refreshes your context for when starting clean from
  > > a self-prepared handoff file and a history archive file
  > > would be more effective than continuing to carry the full history. 
  >
  > ```bash records
  > set -euo pipefail
  > test -f "$__handoff__"
  > test -r "$__handoff__"
  > handoff=$(cd -- "$(dirname -- "$__handoff__")" && printf '%s/%s' "$PWD" "$(basename -- "$__handoff__")")
  > history=$(mktemp "$TMPDIR/handover-history.XXXXXX")
  > printf '* :brain:%s\n' "${M8_CHAT}" | "$M8" encode m8 > "$history"
  > printf '* :brain:://new\n\n* :raising_hand::\n'
  > printf '  > [harness]: Continue from handoff file: %s\n' "$handoff"
  > printf '  > (previous chat queryable at: %s)\n' "$history"
  > ```
  > * `handoff` **string**
  >   Path to the handoff file you have already written,
  >   describing everything needed to continue unprompted.
