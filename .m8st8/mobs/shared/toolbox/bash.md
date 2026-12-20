
* :toolbox::bash
* :toolbox::bash
  > > Run a bash command.
  > > Use $TMPDIR instead of /tmp.
  > :shield:secure contain-writes-soft no-edit-git airgap
  > :shield:contain-env
  > :shield:contain-home
  >
  > ```bash
  > set -m
  > export TMPDIR="${TMPDIR:-/tmp}/"
  > (set +m; set -o pipefail; bash -euo pipefail -c "$__command__" 2>&1 |
  >   awk 'BEGIN{n=24000}{l=length+1;if(n>0){print substr($0,1,n);fflush()}n-=l}END{if(n<0)print "[truncated at 24KB]"}') & p=$!
  > expired=0
  > trap 'expired=1' USR1
  > (sleep "${__timeout__:-30}"; kill -USR1 "$$"; kill -TERM -"$p" 2>/dev/null || :; sleep 30; kill -KILL -"$p" 2>/dev/null || :) & t=$!
  > s=0
  > while :; do
  >   wait "$p" 2>/dev/null && { s=0; break; } || s=$?
  >   kill -0 "$p" 2>/dev/null || break
  > done
  > if [ "$expired" -eq 1 ]; then
  >   wait "$t" 2>/dev/null || :
  >   s=124
  > else
  >   kill -TERM -"$t" 2>/dev/null || :
  >   wait "$t" 2>/dev/null || :
  > fi
  > exit "$s"
  > ```
  > * `command` **string**
  >   The bash command to run.
  > * `timeout?` **number**
  >   Seconds before SIGTERM (default 30), then SIGKILL after 30 more seconds. A timeout returns status 124.

