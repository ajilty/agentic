#!/usr/bin/env bash
# ledger.sh — harness-agnostic board ledger (the router's durable control state).
# The orchestrator IS the driver: it appends events as it dispatches, and reads
# them back on resume. No deps beyond coreutils/awk/git.
#
#   ledger.sh append '<json-object>'   # one event line (write-ahead before dispatch)
#   ledger.sh retries <ticket> [task]  # COUNT of outcome REJECTED verdict rows (one per round; no-loop budget, derived), of one task when named
#   ledger.sh stopped <t> <id> [note]  # the closing row of a helper the router stopped before it returned
#   ledger.sh reground                 # reconstruct open lanes; reconcile vs this run's git worktrees
#                                       # first archives run-state files no current version reads (0.8.x leases/, active-writer.json)
#                                       # exit 0 = report (act on it), exit 3 = lane worktree the board lost -> HALT
#   ledger.sh leftovers                # report the trees of lanes whose work has ended and how to remove one safely; removes nothing, prints nothing to paste
#   ledger.sh result <t> <id> <file>   # store a writer's handback in the primary checkout's run dir
#   ledger.sh goal <note> [spec] [base] [main_model]  # journal the run-level goal (ADR-0020)
# Runs under bash 3.2 (macOS /bin/bash): no associative arrays.
set -euo pipefail
# Anchor the board at the MAIN checkout's root, never the process cwd: hooks fire
# from inside agent worktrees, and appending telemetry to a linked worktree's COPY
# of board.jsonl leaves that tree permanently dirty after squash-merge — reground
# then HALTs on "ambiguous in-flight writer" for lanes that are fully done
# (measured 2026-08-05: 4 false-positive HALTs, each dirty only with denied
# lines). git-common-dir resolves to the main .git from any linked worktree;
# non-git cwd (test fixtures) falls back to the old relative path.
_gcd="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
case "$_gcd" in */.git) _base="${_gcd%/.git}/";; *) _base="";; esac
ROOT="${_base}.agents/runs/orchestrate"; LEDGER="$ROOT/board.jsonl"
val() { sed -n "s/.*\"$2\":\"\([^\"]*\)\".*/\1/p" <<< "$1"; }
# Free text into a JSON string body: escape backslash and quote, turn newline/CR/tab into
# spaces, and drop every other control character (each would make the line invalid JSON).
jtext() { local x="${1//\\/\\\\}"; x="${x//\"/\\\"}"; printf '%s' "$x" | tr '\n\r\t' '   ' | tr -d '\000-\037\177'; }

# Progress-page nudge (0.9.6): when the current goal has an accepted progress page,
# every lane state change reminds the router, on stderr, that the page is due a
# refresh before the turn ends. Stated by the helper the router already calls, so
# the refresh rides the journal write instead of a rule it has to remember.
page_on() { [ -f "$LEDGER" ] && awk '/"event":"goal"/{on=0}
  /"event":"decision"/ && /"fork_id":"status-page"/{on=($0 ~ /"note":"accepted/)}
  END{exit on?0:1}' "$LEDGER"; }
page_nudge() {
  case "$1" in dispatched|returned|verdict|fork|decision|lane|done) ;; *) return 0 ;; esac
  case "${2:-}" in status-page) return 0 ;; esac
  page_on && echo "ledger.sh: progress page is on for this goal; refresh it before this turn ends (/orchestrate:status, or references/status-page-rules.md)" >&2
  return 0
}

# Outcome REJECTED rounds of a ticket (0.9.10): all of them, those of one task, or with a
# third argument one "task=count" list of every task its rows name. A verdict row's task
# is its own "task" or, without one, the task on the dispatched row sharing its
# dispatch_id, so naming the task once, on the dispatch, is enough. Plan-mode verdicts
# judge the spec and spend no retry. Field-order independent, like every board read here.
rejects() {
  [ -f "$LEDGER" ] || { [ -n "${3-}" ] || echo 0; return 0; }
  LT="$1" LK="${2-}" LALL="${3-}" awk '
    function f(k,   m) { if (match($0, "\"" k "\":\"[^\"]*\"")) { m = substr($0, RSTART, RLENGTH); sub("^\"" k "\":\"", "", m); sub("\"$", "", m); return m } return "" }
    f("ticket") != ENVIRON["LT"] { next }
    { e = f("event"); id = f("dispatch_id"); k = f("task") }
    e == "dispatched" && id != "" && k != "" { dt[id] = k }
    index($0, "\"verdict\":\"REJECTED\"") && !index($0, "\"mode\":\"plan\"") {
      if (k == "" && (id in dt)) k = dt[id]
      n++; if (k != "") { if (!(k in c)) ord[++nk] = k; c[k]++ }
    }
    END {
      if (ENVIRON["LALL"] != "") { for (i = 1; i <= nk; i++) printf "%s%s=%d", (i > 1 ? " " : ""), ord[i], c[ord[i]]; if (nk) print "" }
      else if (ENVIRON["LK"] != "") print c[ENVIRON["LK"]] + 0
      else print n + 0
    }' "$LEDGER"
}
# True when any dispatched row of the ticket names a task: its budget is then per task.
names_tasks() {
  [ -f "$LEDGER" ] && LT="$1" awk '
    function f(k,   m) { if (match($0, "\"" k "\":\"[^\"]*\"")) { m = substr($0, RSTART, RLENGTH); sub("^\"" k "\":\"", "", m); sub("\"$", "", m); return m } return "" }
    f("ticket") == ENVIRON["LT"] && f("event") == "dispatched" && f("task") != "" { y = 1; exit }
    END { exit y ? 0 : 1 }' "$LEDGER"
}
# A name from the board, made safe to show: the same mask `leftovers` uses.
shown() { printf '%s' "$1" | LC_ALL=C tr '\000-\037\177;&|<>()$`\\"'"'"'*?[]{}!#~^' '?'; }
# Close-out nudge (0.9.10). Measured 2026-12-19/20 over 133 dispatches of one real run:
# 2 lanes closed against 20 approved outcomes, and none of 38 writer dispatches named the
# round it replaced, so `leftovers` could call almost nothing finished; one ticket of many
# tasks took 23 rejections because the budget was counted per ticket or not at all. The
# outcome verdict row is the write the router always makes, so the reminder of what the
# next row owes rides it, on stderr, like the page nudge. It never changes the row.
verdict_nudge() {
  local line="$1" t v k id n br more out
  case "$line" in *'"mode":"plan"'*) return 0 ;; esac
  t="$(val "$line" ticket)"; v="$(val "$line" verdict)"; [ -n "$t" ] || return 0
  case "$v" in
    APPROVED) echo "ledger.sh: $(shown "$t") approved; once all of it has landed or been handed over, close the lane: ledger.sh done <ticket>" >&2 ;;
    REJECTED)
      k="$(val "$line" task)"; id="$(val "$line" dispatch_id)"
      # this row's task, and the branch the rejected round returned: the latest writer
      # return of the ticket, or of this task. On a ticket whose rows name tasks, a
      # verdict with no task names no branch: which round it judged would be a guess.
      out="$(LT="$t" LK="$k" LID="$id" awk '
        function f(k,   m) { if (match($0, "\"" k "\":\"[^\"]*\"")) { m = substr($0, RSTART, RLENGTH); sub("^\"" k "\":\"", "", m); sub("\"$", "", m); return m } return "" }
        f("ticket") != ENVIRON["LT"] { next }
        { e = f("event"); id = f("dispatch_id"); k = f("task"); b = f("branch") }
        e == "dispatched" && id != "" && k != "" { dt[id] = k; tasks = 1 }
        e == "returned" && b != "" { if (k == "" && (id in dt)) k = dt[id]; last[k] = b; any = b }
        END { K = ENVIRON["LK"]; if (K == "" && (ENVIRON["LID"] in dt)) K = dt[ENVIRON["LID"]]
              if (K != "") { print K; print last[K] } else { print ""; print (tasks ? "" : any) } }' "$LEDGER")"
      k="$(printf '%s\n' "$out" | sed -n 1p)"; br="$(printf '%s\n' "$out" | sed -n 2p)"
      if [ -z "$k" ] && names_tasks "$t"; then
        echo "ledger.sh: $(shown "$t") rejected, but dispatches of this ticket name tasks and this verdict names none (its own \"task\", or a dispatch_id whose dispatched row has one), so it counts toward no task's budget. A fix round's dispatched row carries \"replaces\":\"<the branch of the round it takes over from>\" and its \"task\" (references/dispatching.md)" >&2
        return 0
      fi
      n="$(rejects "$t" "$k")"
      if [ "$n" -ge 2 ]; then more="the one retry is spent, so this goes to the operator, not to another writer, unless they said otherwise"
      else more="one retry is left"; fi
      echo "ledger.sh: $(shown "$t")${k:+ task $(shown "$k")} rejected, round $n: $more. A fix round's dispatched row carries \"replaces\":\"$( [ -n "$br" ] && shown "$br" || echo '<the branch of the round it takes over from>')\"${k:+ and \"task\":\"$(shown "$k")\"} (references/dispatching.md)" >&2
 ;;
  esac
  return 0
}

# The same catch at the dispatch row itself (0.9.10): a writer sent again after an outcome
# REJECTED, on a row that names no round it replaces. The row is written and stays; the
# reminder comes before the helper starts, so the branch can still go into its brief.
dispatch_nudge() {
  local line="$1" t k br
  t="$(val "$line" ticket)"; k="$(val "$line" task)"; [ -n "$t" ] || return 0
  # a writer or verifier row with no task, on a ticket whose earlier dispatches name
  # tasks: its rejections would count toward no task. Which task it is would be a guess.
  if [ -z "$k" ]; then
    case "$line" in *'"persona":"implementer"'*|*'"persona":"verifier"'*) ;; *) return 0 ;; esac
    ! names_tasks "$t" || { echo "ledger.sh: this dispatched row of $(shown "$t") names no \"task\" and earlier dispatches of the ticket do, so its return and verdict count toward no task's budget; put \"task\" on the verdict row you write for it (references/dispatching.md)" >&2; return 0; }
  fi
  case "$line" in *'"persona":"implementer"'*) ;; *) return 0 ;; esac
  case "$line" in *'"replaces":'*) return 0 ;; esac
  # the branch the latest writer return of this ticket (or task) left, when the latest
  # outcome verdict after it is REJECTED and no later dispatch already replaces it
  br="$(LT="$t" LK="$k" awk '
    function f(k,   m) { if (match($0, "\"" k "\":\"[^\"]*\"")) { m = substr($0, RSTART, RLENGTH); sub("^\"" k "\":\"", "", m); sub("\"$", "", m); return m } return "" }
    f("ticket") != ENVIRON["LT"] { next }
    { e = f("event"); id = f("dispatch_id"); k = f("task"); if (k == "" && (id in dt)) k = dt[id] }
    e == "dispatched" { if (id != "" && k != "") dt[id] = k; r = f("replaces"); if (r != "") rep[r] = 1; next }
    k != ENVIRON["LK"] { next }
    e == "returned" && f("branch") != "" { b = f("branch"); v = "" }
    e == "verdict" && !index($0, "\"mode\":\"plan\"") { v = f("verdict") }
    END { if (b != "" && v == "REJECTED" && !(b in rep)) print b }' "$LEDGER")"
  [ -z "$br" ] || echo "ledger.sh: this writer dispatch of $(shown "$t")${k:+ task $(shown "$k")} follows a rejection and its row names no \"replaces\". If it takes over from $(shown "$br"), put that branch in its brief before it starts, or it begins without the earlier commits; and with no \"replaces\" on a dispatched row, leftovers will never call that round's tree finished (references/dispatching.md)" >&2
  return 0
}

cmd="${1:-}"; shift || true
case "$cmd" in
  core)       # print the router's core instructions: SKILL.md without its frontmatter, plus
              # where the references live. ONE source for the three ways the core reaches a
              # router: injected by the start command (inside `brief`), re-attached by the
              # post-compaction hook, and loaded as the skill. Must stay under 9,500 characters
              # (hook output is capped at 10,000; tests/test_core_brief.sh holds the line).
    sk="$(cd "$(dirname "$0")/.." && pwd)"
    body="$(awk 'f>=2{print} /^---[[:space:]]*$/{f++}' "$sk/SKILL.md" 2>/dev/null | sed '/./,$!d')"
    [ -n "$body" ] || { echo "ledger.sh core: no core instructions found in $sk/SKILL.md" >&2; exit 2; }
    printf '%s\n\nThe references named above are files under %s/references/ (read them by that path).\n' "$body" "$sk" ;;

  brief)      # the core plus the references a run with a writer needs (sizing, dispatching,
              # routing, review rounds, shared targets, landing): what the start command injects.
              # A start has no size cap; the post-compaction hook does, so it carries `core`
              # alone. Injected text must never fail (a failed injection aborts the whole
              # command before the model sees it), so a broken install prints one line saying
              # what to do and exits 0.
    sk="$(cd "$(dirname "$0")/.." && pwd)"
    if ! bash "$0" core 2>/dev/null; then
      echo "ORCHESTRATE: the core instructions could not be printed from $sk. Load the orchestrate skill now and follow it from loop step 1."
      exit 0
    fi
    for n in sizing dispatching routing review-rounds shared-targets landing; do
      printf '\n---\n\n'
      if [ -f "$sk/references/$n.md" ]; then cat "$sk/references/$n.md"
      else echo "ORCHESTRATE: the reference $n could not be printed from $sk/references. Find and read $n.md in the orchestrate skill's references directory before the step that names it."; fi
    done
    exit 0 ;;

  rules)      # print one reference file by name (no extension): `ledger.sh rules status-page-rules`.
              # Also injected by a command, so a missing file prints one line and exits 0;
              # a name that is a path is misuse and exits 2.
    sk="$(cd "$(dirname "$0")/.." && pwd)"; n="${1:?reference name}"
    case "$n" in */*|*..*|-*) echo "ledger.sh rules: a bare reference name, not a path" >&2; exit 2 ;; esac
    if [ -f "$sk/references/$n.md" ]; then cat "$sk/references/$n.md"
    else echo "ORCHESTRATE: the reference $n could not be printed from $sk/references. Find and read $n.md in the orchestrate skill's references directory before going on."; fi ;;

  append)
    # The helper must out-earn `echo >>` or routers bypass it (measured: 311/503
    # field board lines had no ts; only `done`, whose helper does real work, hit
    # 100%). Stamps ts when absent and flags a non-canonical event name — but
    # NEVER drops the line: on an append-only journal a mis-named event beats a
    # lost one.
    mkdir -p "$ROOT"; line="$*"
    case "$line" in
      '{'*'"ts":'*) ;;
      '{'*) line="{\"ts\":\"$(date -u +%FT%TZ)\",${line#?}" ;;
    esac
    ev="$(val "$line" event)"
    case "$ev" in
      goal|intake|clarify|dispatched|returned|verdict|fork|decision|denied|lane|done|feedback) ;;
      *) echo "ledger.sh append: WARNING event '${ev:-<missing>}' is not canonical — invisible to reground/metrics/conformance (vocabulary: references/resume.md)" >&2 ;;
    esac
    # A hand-built goal with the wrong field name is a measured drift ("goal": instead
    # of "note":) that makes the anchor INVISIBLE to reground. Warn; the goal helper
    # gets it right for free.
    if [ "$ev" = goal ]; then case "$line" in *'"note":'*) ;;
      *) echo "ledger.sh append: WARNING goal event without a \"note\" field: reground's goal anchor reads note; use: ledger.sh goal '<note>' [spec] [base]" >&2 ;;
    esac; fi
    printf '%s\n' "$line" >> "$LEDGER"
    [ "$ev" != verdict ] || verdict_nudge "$line"
    [ "$ev" != dispatched ] || dispatch_nudge "$line"
    page_nudge "$ev" "$(val "$line" fork_id)" ;;

  retries)   # derived, never held: compaction can't corrupt a disk count. `retries <ticket>`
             # counts every outcome REJECTED round of the ticket; `retries <ticket> <task>`
             # those of one task (see rejects above). Three-lens rounds journal ONE verdict
             # row per round. Stdout is the number alone; when the ticket's rows name tasks
             # and none was asked for, stderr says the budget is per task and lists them.
    t="${1:?ticket}"; k="${2-}"
    rejects "$t" "$k"
    if [ -z "$k" ] && names_tasks "$t"; then per="$(rejects "$t" "" all)"
      echo "ledger.sh retries: dispatches of this ticket name tasks, and the budget is per task: ${per:+$(shown "$per") }(ledger.sh retries <ticket> <task>; a rejection naming no task counts toward none)" >&2
    fi ;;
  stopped)   # the closing row of a helper the router stopped before it returned:
             # `ledger.sh stopped <ticket> <dispatch_id> [note]`. Without it the dispatch stays
             # open on the board for good (measured 2026-12-20: four writers stopped by their
             # router, no row). Writes a `returned` row with status STOPPED, the persona ("-"
             # when the dispatch named none) and task of the dispatch it closes; refuses an id the board never dispatched or
             # one that already returned, so a mistyped id closes nothing.
    tk="${1:?ticket}"; did="${2:?dispatch_id}"; note="${3-}"
    [ -f "$LEDGER" ] || { echo "ledger.sh stopped: no board here; nothing written" >&2; exit 2; }
    out="$(LT="$tk" LID="$did" awk '
      function f(k,   m) { if (match($0, "\"" k "\":\"[^\"]*\"")) { m = substr($0, RSTART, RLENGTH); sub("^\"" k "\":\"", "", m); sub("\"$", "", m); return m } return "" }
      f("ticket") != ENVIRON["LT"] || f("dispatch_id") != ENVIRON["LID"] { next }
      { e = f("event") }
      e == "dispatched" { d = 1; p = f("persona"); k = f("task") }
      e == "returned" || e == "verdict" { r = 1 }
      END { if (p !~ /^[a-z]+$/) p = "-"; print (d ? 1 : 0) " " (r ? 1 : 0) " " p; print k }' "$LEDGER")"
    k="$(printf '%s\n' "$out" | sed -n 2p)"; read -r sd sr sp <<< "$(printf '%s\n' "$out" | sed -n 1p)"
    [ "${sd:-0}" = 1 ] || { echo "ledger.sh stopped: the board has no dispatched row for that ticket and dispatch_id; nothing written" >&2; exit 2; }
    [ "${sr:-0}" = 0 ] || { echo "ledger.sh stopped: that dispatch already has a returned or verdict row; nothing written" >&2; exit 1; }
    printf '{"ts":"%s","ticket":"%s","event":"returned","persona":"%s","dispatch_id":"%s","status":"STOPPED"%s%s}\n' \
      "$(date -u +%FT%TZ)" "$(jtext "$tk")" "${sp:--}" "$(jtext "$did")" \
      "$( [ -z "$k" ] || printf ',"task":"%s"' "$(jtext "$k")")" "$( [ -z "$note" ] || printf ',"note":"%s"' "$(jtext "$note")")" >> "$LEDGER"
    page_nudge returned ;;
  metrics)   # metrics (SKILL.md "Ledger"), derived by replaying the ledger (no separate sink). Optional
             # ticket filter. Emits key=val pairs; splits healthy escalations (forks/
             # decisions) from friction (rejects + oracle-inconsistencies + lease-conflicts).
    t="${1:-}"
    src(){ [ -f "$LEDGER" ] || return 0; if [ -n "$t" ]; then grep "\"ticket\":\"$t\"" "$LEDGER"; else cat "$LEDGER"; fi; }
    c(){ src | grep -c "$1" 2>/dev/null || true; }
    sh=$(c '"event":"done"'); di=$(c '"event":"dispatched"')
    # A prod confirmation (fork_id prod-ack:<target>) is routine, not a hard call: counted
    # as prod_acks, kept out of forks/decisions so those stay the healthy-escalation signal.
    # A progress-page row (fork_id status-page: acceptance, decline, cadence change) is
    # bookkeeping, not an escalation: excluded the same way (0.9.5).
    fk=$(src | grep -F '"event":"fork"' | grep -vF '"fork_id":"prod-ack:' | grep -vcF '"fork_id":"status-page"' 2>/dev/null || true)
    de=$(src | grep -F '"event":"decision"' | grep -vF '"fork_id":"prod-ack:' | grep -vcF '"fork_id":"status-page"' 2>/dev/null || true)
    pa=$(src | grep -F '"event":"decision"' | grep -cF '"fork_id":"prod-ack:' 2>/dev/null || true)
    rj=$(c '"verdict":"REJECTED"'); oi=$(c '"verdict":"INCONSISTENT_ORACLE"')
    lc=$(c '"event":"lease-conflict"'); dn=$(c '"event":"denied"'); fr=$(( rj + oi + lc ))
    # delegation health (the infra-log finding: verification is the least-delegated function).
    dr=$(c '"event":"dispatched".*"persona":"researcher"'); dp=$(c '"event":"dispatched".*"persona":"planner"')
    dimp=$(c '"event":"dispatched".*"persona":"implementer"'); da=$(c '"event":"dispatched".*"persona":"actuator"')
    # Horsepower actually spent (verify optimal usage): persona:model:effort:count over
    # dispatched events that journaled model/effort (optional fields; '-' when absent).
    # Escalated dispatches (references/sizing.md) show up as a distinct triple next to the tier default.
    # `|| true` is load-bearing: with ZERO dispatched events grep exits 1, and under
    # set -euo pipefail that killed metrics (and feedback with it) on a fresh board.
    mix="$(src | grep '"event":"dispatched"' | sed -n 's/.*"persona":"\([^"]*\)".*/\1 &/p' | while read -r p line; do
      m="$(printf '%s' "$line" | sed -n 's/.*"model":"\([^"]*\)".*/\1/p')"
      e="$(printf '%s' "$line" | sed -n 's/.*"effort":"\([^"]*\)".*/\1/p')"
      printf '%s:%s:%s\n' "$p" "${m:--}" "${e:--}"
    done | sort | uniq -c | awk '{print $2":"$1}' | paste -sd, - || true)"; mix="${mix:--}"
    dv=$(src | grep -cE '"event":"dispatched".*"persona":"(verifier|validator)"' 2>/dev/null || true)
    # unjournaled_work: returned/verdict events exceeding dispatched events on the same
    # ticket: personas that ran with no dispatched row, so model_mix cannot attribute
    # their horsepower and the run's cost is undercounted (measured 2026-08-05: planner +
    # verifier ran while model_mix showed nothing). Per-ticket so lanes can't cancel out.
    uw=0
    while IFS= read -r tk; do [ -n "$tk" ] || continue
      w=$(src | grep "\"ticket\":\"$tk\"" | grep -cE '"event":"(returned|verdict)"' 2>/dev/null || true)
      dd=$(src | grep "\"ticket\":\"$tk\"" | grep -c '"event":"dispatched"' 2>/dev/null || true)
      if [ "$w" -gt "$dd" ]; then uw=$((uw + w - dd)); fi
    done < <(src | grep -E '"event":"(returned|verdict)"' | sed -n 's/.*"ticket":"\([^"]*\)".*/\1/p' | sort -u)
    # verify_coverage: of shipped (done) lanes, how many got an outcome verdict? Field-order
    # independent, and a plan-mode verdict (the spec, not the change) does not count.
    verified=0; total=0
    while IFS= read -r tk; do [ -n "$tk" ] || continue; total=$((total+1))
      src | grep -F "\"ticket\":\"$tk\"" | grep -F '"event":"verdict"' | grep -vqF '"mode":"plan"' && verified=$((verified+1))
    done < <(src | grep '"event":"done"' | sed -n 's/.*"ticket":"\([^"]*\)".*/\1/p' | sort -u)
    printf 'shipped=%s dispatches=%s forks=%s decisions=%s prod_acks=%s rejects=%s oracle_inconsistent=%s lease_conflicts=%s denials=%s friction=%s disp_researcher=%s disp_planner=%s disp_implementer=%s disp_verifier=%s disp_actuator=%s verify_coverage=%s/%s model_mix=%s unjournaled_work=%s\n' \
      "$sh" "$di" "$fk" "$de" "$pa" "$rj" "$oi" "$lc" "$dn" "$fr" "$dr" "$dp" "$dimp" "$dv" "$da" "$verified" "$total" "$mix" "$uw" ;;

  feedback)  # Tier 3c, Layer 3: append a durable operator-feedback record (a ledger
             # metrics snapshot + a free-text rating) to the eval log, and echo it. This
             # is the live, observational complement to the headless A/B (tests/eval).
             # Stamped with the plugin version (ADR-0028) so cross-run trends attribute
             # behavior to releases instead of the operator's memory of "before/after".
    note="${*:-}"; ed="$ROOT/eval"; mkdir -p "$ed"
    pv="$(sed -n 's/.*"version": "\([^"]*\)".*/\1/p' "$(cd "$(dirname "$0")/../../.." && pwd)/.claude-plugin/plugin.json" 2>/dev/null | head -1)"; [ -n "$pv" ] || pv="-"
    m="$(bash "$0" metrics)"
    # Quote non-integer values (verify_coverage=1/2, model_mix=...) so the record stays
    # valid JSON; bare integers stay numeric.
    json=""; for kv in $m; do v="${kv#*=}"
      case "$v" in ''|*[!0-9]*) v="\"$v\"" ;; esac
      json="$json,\"${kv%%=*}\":$v"
    done
    nl="$(jtext "$note")"
    printf '{"ts":"%s","event":"feedback","plugin_version":"%s","note":"%s"%s}\n' "$(date -u +%FT%TZ)" "$pv" "$nl" "$json" >> "$ed/feedback.jsonl"
    printf 'feedback recorded -> %s\n%s\nnote: %s\n' "$ed/feedback.jsonl" "$m" "${note:-<none>}" ;;

  conformance)  # Tier 3c trace conformance: assert the ledger contains the expected
                # choreography as an ORDERED SUBSEQUENCE. Each arg is event[:detail],
                # e.g. dispatched:implementer, returned:researcher, verdict, verdict:APPROVED.
                # Catches orchestrate silently SKIPPING a step (e.g. the verifier never
                # ran -> no verdict). exit 0 = chain ran as designed; exit 1 = first unmet
                # step named; exit 64 = no specs.
    [ $# -gt 0 ] || { echo "usage: ledger.sh conformance <event[:detail]>..." >&2; exit 64; }
    specs=("$@"); n=$#; i=0
    if [ -f "$LEDGER" ]; then
      while IFS= read -r line; do
        [ "$i" -lt "$n" ] || break
        spec="${specs[$i]}"; kind="${spec%%:*}"; detail=""
        case "$spec" in *:*) detail="${spec#*:}";; esac
        case "$line" in *"\"event\":\"$kind\""*) ;; *) continue;; esac
        if [ -n "$detail" ]; then case "$line" in *"\"$detail\""*) ;; *) continue;; esac; fi
        i=$((i+1))
      done < "$LEDGER"
    fi
    [ "$i" -ge "$n" ] && exit 0
    echo "conformance: chain broke at step $((i+1))/$n — missing (or out of order): ${specs[$i]}" >&2
    exit 1 ;;

  reground)
    # Legacy run state: 0.8.x kept a writer lease and target leases on disk. Nothing reads
    # them since 0.9.0, but a leftover copy reads to a human or an agent as a live
    # single-writer limit (measured 2026-11-06). Archive, never delete, and say so once.
    # Never a failure path: an unwritable run dir or a second session that already
    # moved the files leaves reground's report intact (a non-zero exit here would
    # read as a HALT after compaction). Only the mover announces.
    legacy=""
    for f in active-writer.json leases "$ROOT"/tickets/*/lease "$ROOT"/tickets/*/ack-*; do
      case "$f" in "$ROOT"/*) [ -e "$f" ] && legacy="$legacy ${f#"$ROOT/"}" ;; *) [ -e "$ROOT/$f" ] && legacy="$legacy $f" ;; esac
    done
    if [ -n "$legacy" ]; then
      dest="$ROOT/legacy/$(date -u +%Y%m%dT%H%M%SZ)"; moved=""
      if mkdir -p "$dest" 2>/dev/null; then
        for f in $legacy; do
          case "$f" in */*) mkdir -p "$dest/${f%/*}" 2>/dev/null || continue ;; esac
          mv "$ROOT/$f" "$dest/$f" 2>/dev/null && moved="$moved $f"
        done
      fi
      [ -n "$moved" ] && echo "LEGACY STATE: moved${moved} to ${dest#"$_base"} (written by orchestrate 0.8.x; no current version reads them, so they carry no writer limit; delete the folder when convenient)"
      rmdir "$dest" 2>/dev/null || true
    fi
    # bash 3.2 safe (macOS /bin/bash): no associative arrays. One awk pass over the board
    # prints a T row per ticket (has-dispatched flag + its last lane event) and a B row per
    # branch the board names; the worktree scan then judges only trees this run knows.
    rows=""
    [ -f "$LEDGER" ] && rows="$(awk '
      function f(k,   m) { if (match($0, "\"" k "\":\"[^\"]*\"")) { m = substr($0, RSTART, RLENGTH); sub("^\"" k "\":\"", "", m); sub("\"$", "", m); return m } return "" }
      {
        t = f("ticket"); e = f("event"); if (t == "" || e == "") next
        if (e !~ /^(intake|clarify|dispatched|returned|verdict|fork|decision|lane|done)$/) next
        b = f("branch"); if (b != "" && e ~ /^(dispatched|returned|lane)$/) print "B|" b "|" t
        if (!(t in seen)) { seen[t] = 1; order[++n] = t }
        if (e == "dispatched") disp[t] = 1
        last[t] = e "|" f("persona") "|" b "|" f("slug") "|" f("verdict") "|" f("state") "|" f("mode") "|" (f("status") == "STOPPED" ? "STOPPED" : "")
      }
      END { for (i = 1; i <= n; i++) { t = order[i]; print "T|" t "|" ((t in disp) ? 1 : 0) "|" last[t] } }' "$LEDGER")"
    ambiguous=0; printed=0; tickets=""
    # (a) ledger intent: every ticket whose lane is not closed, by its last event
    while IFS='|' read -r kind t hasd ev persona branch slug verdict state mode status; do
      [ "$kind" = T ] || continue
      tickets="$tickets $t"
      [ "$t" = intake ] && continue          # pre-ticket clarify rows are not a lane
      case "$ev" in done) continue ;; lane) [ "$state" = closed ] && continue ;; esac
      printed=1
      case "$ev" in
        dispatched)
          case "$persona" in
            actuator)
              echo "OPEN WRITER   ticket=$t persona=actuator -> in flight or crashed; never re-dispatch an actuator without confirming with the operator" ;;
            implementer)
              if [ -z "$branch" ]; then
                echo "OPEN WRITER   ticket=$t persona=implementer branch=unknown -> in flight or crashed; before any re-dispatch, match each unclaimed worktree by this ticket id in its commit subjects (git -C <path> log --oneline origin/<base>..HEAD): a match may hold this writer's commits (adopt them, or ask the operator)"
              elif git rev-parse --verify -q "$branch" >/dev/null 2>&1; then
                echo "OPEN WRITER   ticket=$t persona=implementer branch=$branch -> in flight or crashed; reconcile that branch before any re-dispatch"
              else
                echo "OPEN WRITER   ticket=$t persona=implementer branch=$branch MISSING -> re-dispatch candidate"
              fi ;;
            *)
              # READ-ONLY lane (ADR-0014): the re-dispatch decision keys on the promoted
              # result's presence on disk; re-running a reader is idempotent.
              art="$ROOT/tickets/$t/findings/$slug.md"
              if [ -n "$slug" ] && [ -f "$art" ]; then
                echo "READONLY DONE  ticket=$t slug=$slug -> result on disk: $art"
              else
                echo "OPEN READONLY  ticket=$t persona=${persona:-?} slug=${slug:-?} -> re-dispatch (no result on disk${slug:+: $art})"
              fi ;;
          esac ;;
        returned)
          if [ "${status:-}" = STOPPED ]; then echo "OPEN LANE     ticket=$t last=returned:STOPPED persona=${persona:-?} -> you stopped it before it finished; dispatch it again or close the lane"
          else echo "OPEN LANE     ticket=$t last=returned persona=${persona:-?} -> route its result (a writer's goes to the verifier)"; fi ;;
        verdict)
          if [ "$mode" = plan ]; then
            case "$verdict" in
              APPROVED) echo "OPEN LANE     ticket=$t last=plan-verdict:APPROVED -> spec signed; dispatch the implementers" ;;
              *) echo "OPEN LANE     ticket=$t last=plan-verdict:${verdict:-?} -> back to the planner" ;;
            esac
          else
            case "$verdict" in
              APPROVED) echo "OPEN LANE     ticket=$t last=verdict:APPROVED -> awaiting landing" ;;
              REJECTED) echo "OPEN LANE     ticket=$t last=verdict:REJECTED -> awaiting fix (ledger.sh retries $t)" ;;
              *) echo "OPEN LANE     ticket=$t last=verdict:${verdict:-?} -> the operator" ;;
            esac
          fi ;;
        fork)     echo "OPEN LANE     ticket=$t last=fork -> halted, awaiting the operator" ;;
        intake)   echo "OPEN LANE     ticket=$t last=intake -> not yet dispatched" ;;
        clarify)  echo "OPEN LANE     ticket=$t last=clarify -> clarification open" ;;
        decision) echo "OPEN LANE     ticket=$t last=decision -> decision recorded; resume the lane" ;;
        *)        echo "OPEN LANE     ticket=$t last=$ev -> reconcile" ;;
      esac
    done <<< "$rows"
    # (b) disk ground truth, scoped to this run: a worktree is a lane of this run when its
    #     branch is named on a dispatched/returned/lane row, or it lives under
    #     .claude/worktrees/ or .agents/worktrees/ on a branch naming a ticket on the board.
    #     Other worktrees belong to other sessions: counted once, never judged.
    other=0; ondisk=0
    if git rev-parse --git-dir >/dev/null 2>&1; then
      while IFS='|' read -r wt br; do
        [ -n "$br" ] || continue
        kt="$(printf '%s\n' "$rows" | awk -F'|' -v b="$br" '$1 == "B" && $2 == b { t = $3 } END { print t }')"
        if [ -z "$kt" ]; then
          case "$wt" in
            */.claude/worktrees/*|*/.agents/worktrees/*)
              nb="-$(printf '%s' "$br" | tr '/_.' '---')-"
              for t in $tickets; do
                [ "$t" = intake ] && continue
                case "$nb" in *"-$(printf '%s' "$t" | tr '/_.' '---')-"*) kt="$t"; break ;; esac
              done ;;
          esac
        fi
        dirt="$(git -C "$wt" status --porcelain 2>/dev/null || true)"
        # board.jsonl-only dirt is hook-telemetry RESIDUE (pre-0.8.25 hooks appended to the
        # worktree's own board copy), not writer work, in any tree: report, never halt.
        if [ -n "$dirt" ] && [ -z "$(printf '%s\n' "$dirt" | grep -v '\.agents/runs/orchestrate/board\.jsonl$' || true)" ]; then
          echo "TELEMETRY RESIDUE $wt ($br) -> board.jsonl-only dirt, not writer work; safe to discard"; printed=1; continue
        fi
        # orchestrate's own lane naming (worktree-agent-*) that no board row names, with
        # uncommitted work: the ledger lost a writer. HALT; harness-named worktree-* trees stay "other".
        if [ -z "$kt" ] && [ -n "$dirt" ]; then
          case "$br" in
            worktree-agent-*) echo "UNJOURNALED WRITER $wt ($br) -> orchestrate-named tree with no ledger row; reconcile before dispatching"; printed=1; ambiguous=1; continue ;;
          esac
        fi
        [ -n "$kt" ] || { other=$((other + 1)); continue; }
        # A lane that is no longer in flight and still has its copy on disk: counted here, judged by `leftovers`.
        case "$(printf '%s\n' "$rows" | awk -F'|' -v t="$kt" '$1 == "T" && $2 == t { print $4 }')" in dispatched) ;;
          *) [ -z "$(printf '%s\n' "$rows" | awk -F'|' -v b="$br" '$1 == "B" && $2 == b')" ] || ondisk=$((ondisk + 1)) ;; esac
        [ -n "$dirt" ] || continue
        printed=1
        if [ "$(printf '%s\n' "$rows" | awk -F'|' -v t="$kt" '$1 == "T" && $2 == t { print $3 }')" = 1 ]; then
          echo "DIRTY WORKTREE $wt ($br) ticket=$kt -> in flight or crashed; confirm before re-dispatch"
        else
          echo "DIRTY WORKTREE $wt ($br) ticket=$kt -> uncommitted work and no dispatched row on the board (the ledger lost it); show the operator"; ambiguous=1
        fi
      done < <(git worktree list --porcelain 2>/dev/null | awk '
        /^worktree /{ sub(/^worktree /, ""); p = $0; n++ } /^branch /{ b = $2; sub("refs/heads/", "", b); if (n > 1) print p "|" b }')
      [ "$other" -gt 0 ] && echo "OTHER WORKTREES (not this run): $other"
      [ "$ondisk" -gt 0 ] && echo "LANE WORKTREES ON DISK: $ondisk whose lane is not in flight -> run: ledger.sh leftovers (says which are finished; removes nothing, and neither do you without the operator's yes)"
      made="$(git worktree list --porcelain 2>/dev/null | awk '/^worktree /{ p = $0 } /^detached/{ if (index(p, "/.agents/worktrees/")) n++ } END { print n + 0 }')"
      [ "$made" -gt 0 ] && echo "HAND-MADE COPIES: $made detached under .agents/worktrees -> yours to remove once the plan, apply or proof each was made for has ended"
    fi
    # Run-level anchor (ADR-0020): the latest `goal` event carries the north star + a
    # pointer to where the plan durably lives (spec/ADR). Surface it so a clean board
    # never reads as "finished" and resume doesn't depend on external prose.
    gline=""; [ -f "$LEDGER" ] && gline="$(grep '"event":"goal"' "$LEDGER" 2>/dev/null | tail -1 || true)"
    if [ -n "$gline" ]; then
      gn="$(val "$gline" note)"; gs="$(val "$gline" spec)"
      echo "GOAL: ${gn:-?}${gs:+ -> resume from plan: $gs}"
    fi
    [ "$printed" = 0 ] && echo "board: no open lanes${gline:+ (goal above is open unless the plan is complete: verify before concluding done)}"
    [ "$ambiguous" = 1 ] && { echo "REGROUND: lane worktree with no dispatched row -> HALT: show the operator before dispatching"; exit 3; }
    echo "REGROUND: clean" ;;

  decision)   # record a resolved DECISION_FORK or a prod confirmation (references/runtime.md "Judgment memory",
              # "Production changes"). The optional note carries the operator's answer, so a
              # prod "declined" never reads like an "approved": decision T prod-ack:<target> "" "approved: ..."
    tk="${1:?ticket}"; fid="${2:?fork_id}"; adr="${3:-}"; note="${4:-}"; mkdir -p "$ROOT"
    nl=""; if [ -n "$note" ]; then nl=",\"note\":\"$(jtext "$note")\""; fi
    printf '{"ts":"%s","ticket":"%s","event":"decision","fork_id":"%s","adr":"%s"%s}\n' "$(date -u +%FT%TZ)" "$tk" "$fid" "$adr" "$nl" >> "$LEDGER"
    page_nudge decision "$fid" ;;

  clarify)    # journal the router's intake-clarification decision (SKILL.md loop step 3, ADR-0004): which
              # clarification skill was selected (first-present-wins), so the choreography
              # is a checkable trace instead of invisible router-context behavior.
    sk="${1:?skill}"; tk="${2:-intake}"; mkdir -p "$ROOT"
    printf '{"ts":"%s","ticket":"%s","event":"clarify","skill":"%s"}\n' "$(date -u +%FT%TZ)" "$tk" "$sk" >> "$LEDGER" ;;

  goal)       # journal a run-level goal + a pointer to where the plan durably lives
              # (spec/ADR). The board records per-ticket lanes (what happened) but nothing
              # run-level, so a CLEAN board (no open lanes, or between phases) loses the
              # north star + next-step location across compaction — resume then depends on
              # an external prose doc. This event anchors the board to the goal (ADR-0020).
              # Run-level, so no ticket field (reground's lane loop skips no-ticket lines).
    # main_model: the router's own model (its system-prompt identity, or the operator's
    # answer at intake), the ceiling no persona runs above (references/sizing.md).
    note="${1:?goal note}"; spec="${2:-}"; base="${3:-}"; mm="${4:-}"; mkdir -p "$ROOT"
    printf '{"ts":"%s","event":"goal","note":"%s","spec":"%s","base":"%s"%s}\n' \
      "$(date -u +%FT%TZ)" "$(jtext "$note")" "$spec" "$base" "${mm:+,\"main_model\":\"$(jtext "$mm")\"}" >> "$LEDGER" ;;

  result)     # a writer's handback, stored in the PRIMARY checkout's run dir from wherever the
              # writer runs: `ledger.sh result <ticket> <dispatch_id> <file>`. A writer in its own
              # worktree cannot write there with its file tools, and a result left inside its tree
              # is untracked work that keeps the tree alive after the lane ends (measured
              # 2026-11-21: 36 of 51 leftover trees, 5 holding the only copy of a result).
              # Never replaces a stored result that differs, and removes the writer's copy only
              # once the stored one is proven equal.
    tk="${1:?ticket}"; did="${2:?dispatch_id}"; src="${3:?file}"
    for n in "$tk" "$did"; do case "$n" in */*|.|..|*..*|-*) echo "ledger.sh result: ticket and dispatch_id are names, not paths" >&2; exit 2 ;; esac; done
    [ -f "$src" ] && [ ! -L "$src" ] || { echo "ledger.sh result: not a regular file: $src" >&2; exit 2; }
    # Inside a git checkout whose primary this helper cannot find (a worktree of a bare
    # repository), the run dir would resolve inside the caller's own tree: refuse.
    if [ -z "$_base" ] && git rev-parse --git-dir >/dev/null 2>&1; then
      echo "ledger.sh result: cannot find the primary checkout from here; nothing stored" >&2; exit 1
    fi
    dst="$ROOT/tickets/$tk/results/$did.md"
    mkdir -p "${dst%/*}" 2>/dev/null || { echo "ledger.sh result: cannot create ${dst%/*}; nothing stored" >&2; exit 1; }
    if [ -L "$dst" ] || { [ -e "$dst" ] && [ ! -f "$dst" ]; }; then
      echo "ledger.sh result: $dst exists and is not a plain file; nothing stored, your file is untouched at $src" >&2; exit 1
    fi
    sdir="$(cd "$(dirname "$src")" && pwd -P)"
    if [ "$sdir/$(basename "$src")" != "$(cd "${dst%/*}" && pwd -P)/$did.md" ]; then
      if [ -e "$dst" ]; then
        cmp -s "$src" "$dst" || { echo "ledger.sh result: a different result is already stored at $dst; nothing replaced, your file is untouched at $src" >&2; exit 1; }
      else
        tmp="$(mktemp "${dst%/*}/.handin.XXXXXX" 2>/dev/null)" || { echo "ledger.sh result: could not store $dst; your file is untouched at $src" >&2; exit 1; }
        # ln refuses an existing name, so two hand-ins of one id cannot replace each other;
        # where the disk has no hard links, an exclusive create does the same.
        if cp "$src" "$tmp" 2>/dev/null && cmp -s "$src" "$tmp"; then
          ln "$tmp" "$dst" 2>/dev/null || { [ -e "$dst" ] || ( set -C; cat "$tmp" > "$dst" ) 2>/dev/null; } || true
        fi
        rm -f "${tmp:?}" 2>/dev/null || true
        { [ -f "$dst" ] && cmp -s "$src" "$dst"; } || { echo "ledger.sh result: could not store $dst; your file is untouched at $src" >&2; exit 1; }
      fi
      # The writer's copy is now a duplicate. It is removed only when it sits in a linked
      # worktree (a writer's own tree) and git does not track it there; anywhere else it stays.
      gd="$(git -C "$sdir" rev-parse --path-format=absolute --git-dir 2>/dev/null || true)"
      gc="$(git -C "$sdir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
      if [ -n "$gd" ] && [ "$gd" != "$gc" ] && [ -z "$(git -C "$sdir" ls-files -- "$(basename "$src")" 2>/dev/null)" ]; then rm -f "${src:?}"; fi
    fi
    tail -n 1 "$dst" | grep -q 'orchestrate:complete' || echo "ledger.sh result: WARNING $dst does not end with the completion sentinel; the router will read it as unfinished" >&2
    echo "$dst" ;;
  leftovers)  # report the trees of lanes whose work has ended: `ledger.sh leftovers`. It REMOVES
              # NOTHING and changes nothing: no worktree, branch, file, lock or ref, and no fetch.
              # Four review rounds of a version that removed found about 25 ways to delete work
              # that existed nowhere else; a wrong verdict here costs a wrong line, not the work.
              # Judges only a worktree whose branch a board row names, exactly, for one ticket,
              # and whose lane is not in flight. Never a name match, never a detached copy,
              # never another session's tree, never the base branch itself.
              # DONE landed: every path the branch changed since the fork is, on the base,
              #   exactly the branch's version; or one commit on the base since the fork is the
              #   branch's change and left every such path at the branch's version (a squash
              #   merge the base has since edited). A branch with nothing of its own counts only
              #   once the lane is closed. No merge is run.
              # DONE replaced: the ticket is closed and a later `dispatched` row of it says
              #   "replaces":"<this branch>".
              # A DONE line names the tree and why, a landed one the commit judged. It carries no command:
              # a line pasted later removed a tree that had since gained ignored files (git
              # deletes those unasked), and a path with a "#" in it, pasted into zsh with
              # extended globbing, removed a different tree. One fixed footer says how to
              # remove safely instead, starting with running this report again.
              # HOLDS: done, but the tree has an untracked or ignored file, an uncommitted
              # change or a lock, each named.
              # LEFT: not done. The base is origin's as last fetched when there is an origin.
    [ $# -eq 0 ] || { echo "usage: ledger.sh leftovers (reports; removes nothing)" >&2; exit 64; }
    git rev-parse --git-dir >/dev/null 2>&1 || { echo "LEFTOVERS: git cannot read this place as a checkout (it is not one, or git rejects its settings or environment): nothing judged"; exit 0; }
    # Reading must stay reading: no index refresh or index.lock in the trees it looks at (which
    # would also run the post-index-change hook), and no blob fetched on demand in a partial
    # clone. A partial clone is not judged at all: older git ignores the second setting.
    GIT_OPTIONAL_LOCKS=0; GIT_NO_LAZY_FETCH=1; export GIT_OPTIONAL_LOCKS GIT_NO_LAZY_FETCH
    # No file-system monitor either: `git status` would start its daemon and leave it running.
    # And names are read case-sensitively: with core.ignoreCase set on a case-sensitive disk,
    # git takes an untracked readme.md for the tracked README.md and shows nothing. On a disk
    # that folds case this can only add a HOLDS, never a DONE. Both go where `git -c` puts
    # its settings, which git reads last: a caller's own -c or GIT_CONFIG_COUNT cannot undo them.
    GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS:+$GIT_CONFIG_PARAMETERS }'core.fsmonitor=false' 'core.ignorecase=false'"; export GIT_CONFIG_PARAMETERS
    [ -z "$(git config --get-regexp '^(remote\..*\.(promisor|partialclonefilter)|extensions\.partialclone)$' 2>/dev/null || true)" ] \
      || { echo "LEFTOVERS: this is a partial clone, where comparing content would download it: nothing judged"; exit 0; }
    gline=""; [ -f "$LEDGER" ] && gline="$(grep '"event":"goal"' "$LEDGER" 2>/dev/null | tail -1 || true)"
    base="$(val "$gline" base)"
    [ -n "$base" ] || base="$(git symbolic-ref --short -q refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||' || true)"
    [ -n "$base" ] || { echo "LEFTOVERS: no base branch known (no goal row names one, and origin/HEAD is not set): nothing judged"; exit 0; }
    case "$base" in -*) base_ok="" ;; *) base_ok=1 ;; esac
    { [ -n "$base_ok" ] && git check-ref-format --branch "$base" >/dev/null 2>&1; } || { echo "LEFTOVERS: the base on the board is not a branch name: nothing judged"; exit 0; }
    # Names are shown, never trusted: a path, branch, ticket or file name is printed with every
    # character a shell would act on replaced by "?", so a report line pasted into a shell
    # cannot run what a name spells. The exact path is git's to give (worktree list -z).
    safef() { LC_ALL=C tr '\000-\011\013-\037\177;&|<>()$`\\"'"'"'*?[]{}!#~^' '?'; }
    safe() { printf '%s' "$1" | safef; }
    sbase="$(safe "$base")"
    if git remote get-url origin >/dev/null 2>&1; then baseref="refs/remotes/origin/$base"; basesay="origin/$sbase as last fetched (fetch first for a current answer)"
    else baseref="refs/heads/$base"; basesay="the local branch $sbase"; fi
    git rev-parse --verify -q "$baseref^{commit}" >/dev/null 2>&1 || { echo "LEFTOVERS: base $sbase is not a branch here: nothing judged"; exit 0; }
    git worktree list --porcelain -z >/dev/null 2>&1 || { echo "LEFTOVERS: this git cannot list worktrees safely (needs git 2.36 or later): nothing judged"; exit 0; }
    # Paths are compared literally (a file may be named like pathspec magic) and from the top of
    # the checkout (the names git prints are top-relative, whatever folder the caller stands in).
    # Any git failure here means "not proven", never "nothing to lose".
    top="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "LEFTOVERS: run it from inside a checkout's working tree: nothing judged"; exit 0; }
    gd() { GIT_LITERAL_PATHSPECS=1 git -C "$top" -c core.quotePath=false diff --no-ext-diff --no-textconv --no-color --no-renames --ignore-submodules=none "$@"; }
    same_paths() { [ -s "$3" ] && xargs -0 env GIT_LITERAL_PATHSPECS=1 git -C "$top" diff --quiet --no-ext-diff --no-textconv --ignore-submodules=none "$1" "$2" -- < "$3" 2>/dev/null; }   # <commit> <tip> <name list>
    onbase() {   # <tip>: 0 when everything it changed is on the base; sets `own`, the number of paths it changed
      local nl rc; own=1
      nl="$(mktemp 2>/dev/null)" || return 1
      rc=0; onbase_ "$1" "$nl" || rc=$?
      rm -f "${nl:?}"; return "$rc"
    }
    onbase_() {
      local mb pid s
      mb="$(git merge-base "$baseref" "$1" 2>/dev/null)" || return 1
      gd --name-only -z "$mb" "$1" > "$2" 2>/dev/null || return 1
      own="$(tr -cd '\000' < "$2" | wc -c | tr -d ' ')"
      [ "$own" != 0 ] || return 0
      same_paths "$baseref" "$1" "$2" && return 0
      # A squash merge the base has since edited: one base commit with the branch's patch
      # that left every path the branch changed at exactly the branch's version.
      pid="$(gd "$mb" "$1" 2>/dev/null | git patch-id --stable 2>/dev/null | awk '{ print $1 }' || true)"
      [ -n "$pid" ] || return 1
      for s in $(git -C "$top" -c core.quotePath=false log -p --no-merges --max-count=1000 --no-ext-diff --no-textconv --no-color --no-renames --ignore-submodules=none "$mb..$baseref" 2>/dev/null \
                 | git patch-id --stable 2>/dev/null | awk -v p="$pid" '$1 == p { print $2 }' || true); do
        same_paths "$s" "$1" "$2" && return 0
      done
      return 1
    }
    # One pass over the board. T: a ticket's last event and state. B: a branch and the ticket
    # that named it. R: a branch a later dispatch of that ticket says it replaces.
    rows=""
    [ -f "$LEDGER" ] && rows="$(awk '
      function f(k,   m) { if (match($0, "\"" k "\":\"[^\"]*\"")) { m = substr($0, RSTART, RLENGTH); sub("^\"" k "\":\"", "", m); sub("\"$", "", m); return m } return "" }
      {
        t = f("ticket"); e = f("event"); if (t == "" || e == "") next
        if (e !~ /^(intake|clarify|dispatched|returned|verdict|fork|decision|lane|done)$/) next
        if (index(t, "|")) next                         # "|" separates the fields below: such a ticket is never judged
        b = f("branch"); if (b != "" && !index(b, "|") && e ~ /^(dispatched|returned|lane)$/) print "B|" b "|" t
        r = f("replaces"); if (r != "" && !index(r, "|") && e == "dispatched") { print "R|" r "|" t; print "B|" r "|" t }
        if (!(t in seen)) { seen[t] = 1; order[++n] = t }
        last[t] = e "|" f("state")
      }
      END { for (i = 1; i <= n; i++) { t = order[i]; print "T|" t "|" last[t] } }' "$LEDGER")"
    ndone=0; nhold=0; nleft=0; tix=.agents/runs/orchestrate/tickets
    while IFS="$(printf '\037')" read -r wt br locked; do   # the unit separator: bash 3.2 cannot split on \001
      [ -n "$wt" ] && [ -n "$br" ] || continue                 # a detached copy is its maker's to remove
      [ "$br" != "$base" ] || continue                          # the base is nobody's lane
      case "$br" in *'|'*) continue ;; esac                     # "|" separates the board fields below
      kt="$(printf '%s\n' "$rows" | awk -F'|' -v b="$br" '$1 == "B" && $2 == b && !($3 in s) { s[$3] = 1; n++; t = $3 } END { if (n == 1) print t; else if (n > 1) print "|" }')"
      [ -n "$kt" ] || continue                                  # no row names it
      [ "$kt" != "|" ] || { echo "LEFT    $(safe "$wt") ($(safe "$br")) -> more than one ticket names its branch"; nleft=$((nleft + 1)); continue; }
      ts="$(printf '%s\n' "$rows" | awk -F'|' -v t="$kt" '$1 == "T" && $2 == t { print $3 "|" $4 }')"
      ev="${ts%%|*}"; st="${ts#*|}"
      [ "$ev" = dispatched ] && continue                        # in flight
      closed=""; case "$ev" in done) closed=1 ;; lane) [ "$st" = closed ] && closed=1 ;; esac
      tag="$(safe "$wt") ($(safe "$br")) ticket=$(safe "$kt")"
      tip="$(git rev-parse --verify -q "refs/heads/$br^{commit}" 2>/dev/null || true)"
      [ -n "$tip" ] && [ -d "$wt" ] || { echo "LEFT    $tag -> its folder or branch is missing"; nleft=$((nleft + 1)); continue; }
      why=""; own=1
      if onbase "$tip"; then { [ "$own" = 0 ] && [ -z "$closed" ]; } || why=landed
      elif [ -n "$closed" ] && [ -n "$(printf '%s\n' "$rows" | awk -F'|' -v b="$br" -v t="$kt" '$1 == "R" && $2 == b && $3 == t')" ]; then why=replaced
      fi
      if [ -z "$why" ]; then
        if [ -n "$closed" ]; then echo "LEFT    $tag -> not all of it is on $sbase: waiting for its merge, handed over, or merged in another form"
        elif [ "$own" = 0 ]; then echo "LEFT    $tag -> its lane is open and it holds no change of its own yet"
        else echo "LEFT    $tag -> its lane is open and its change is not on $sbase"; fi
        nleft=$((nleft + 1)); continue
      fi
      # What the tree holds beyond its commits: anything here is named, and no command is printed.
      hold=""
      sts="$(git -C "$wt" status --porcelain --untracked-files=no --ignore-submodules=none 2>/dev/null)" || hold="git status failed there;"
      [ -z "$sts" ] || hold="$hold$(printf '%s\n' "$sts" | sed -n '1,3p' | safef | tr '\n' ';')"
      # Tracked files git was told not to look at (sparse checkout, assume-unchanged): one that
      # is on disk and differs from what git holds is an edit `status` cannot show.
      hid=0
      while IFS= read -r -d '' f; do
        case "$f" in [a-zS]\ ?*) f="${f#? }" ;; *) continue ;; esac
        [ -e "$wt/$f" ] || [ -L "$wt/$f" ] || continue
        # A path with a clean filter (LFS) is not hashed, since the filter may write: it counts as differing.
        case "$(GIT_LITERAL_PATHSPECS=1 git -C "$wt" check-attr filter -- "$f" 2>/dev/null)" in *": filter: unspecified"|*": filter: unset") ;; *) hid=$((hid + 1)); continue ;; esac
        [ "$(GIT_LITERAL_PATHSPECS=1 git -C "$wt" hash-object -- "$f" 2>/dev/null || echo unreadable)" = "$(GIT_LITERAL_PATHSPECS=1 git -C "$wt" ls-files -s -- "$f" 2>/dev/null | awk '{ print $2; exit }')" ] || hid=$((hid + 1))
      done < <(git -C "$wt" ls-files -v -z 2>/dev/null || true)
      [ "$hid" = 0 ] || hold="$hold$hid tracked files git was told not to watch (skip-worktree or assume-unchanged) differ on disk or pass through a filter;"
      # A merge, rebase, cherry-pick, revert or patch series stopped midway keeps its state in the tree's own git dir.
      wgd="$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null || true)"
      for m in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD BISECT_LOG rebase-apply rebase-merge sequencer; do
        [ -n "$wgd" ] && [ ! -e "$wgd/$m" ] || { hold="${hold}an operation stopped midway, or its git dir cannot be read ($m);"; break; }
      done
      res="$(git -C "$wt" ls-files --others -- "$tix" 2>/dev/null | sed -n '1,3p' | safef | tr '\n' ' ' || true)"
      [ -z "$res" ] || hold="${hold}run files, perhaps a result nobody stored (ledger.sh result stores one): $res;"
      unt="$(git -C "$wt" ls-files --others --exclude-standard --directory --no-empty-directory -- . ":(exclude)$tix" 2>/dev/null || true)"
      [ -z "$unt" ] || hold="$hold$(printf '%s\n' "$unt" | wc -l | tr -d ' ') untracked: $(printf '%s\n' "$unt" | sed -n '1,3p' | safef | tr '\n' ' ');"
      igs="$(git -C "$wt" ls-files --others --ignored --exclude-standard --directory --no-empty-directory -- . ":(exclude)$tix" 2>/dev/null || true)"
      [ -z "$igs" ] || hold="$hold$(printf '%s\n' "$igs" | wc -l | tr -d ' ') git-ignored: $(printf '%s\n' "$igs" | sed -n '1,3p' | safef | tr '\n' ' ');"
      wrefs="$(git -C "$wt" for-each-ref --format='%(refname)' refs/worktree refs/bisect refs/rewritten 2>/dev/null | sed -n '1,3p' | safef | tr '\n' ' ' || true)"
      [ -z "$wrefs" ] || hold="${hold}refs of its own that go with it: $wrefs;"
      [ -z "$locked" ] || hold="${hold}locked$(safe "${locked#locked}") (the operator's to release);"
      case "$(pwd -P)/" in "$wt"/*) hold="${hold}you are standing in it;" ;; esac
      if [ -n "$hold" ]; then echo "HOLDS   $tag $why -> $hold look before anyone removes it"; nhold=$((nhold + 1)); continue; fi
      # No command is printed: the line says what was judged, and the footer how to act on it.
      if [ "$why" = landed ]; then echo "DONE    $tag landed -> everything it changed is on $sbase; its branch was at $tip when judged"
      else echo "DONE    $tag replaced -> a later round took its place; its branch is not on $sbase, so the branch stays"; fi
      ndone=$((ndone + 1))
    done < <(git worktree list --porcelain -z 2>/dev/null | tr '\n\0' '\002\n' | awk '
      function out() { if (n > 1 && p != "") print p "\037" b "\037" l }
      /^worktree /{ out(); sub(/^worktree /, ""); p = $0; b = ""; l = ""; n++ }
      /^branch /{ b = $2; sub("refs/heads/", "", b) }
      /^locked/{ l = $0 }
      END { out() }')
    [ "$ndone" = 0 ] || echo "TO REMOVE a DONE tree, only on the operator's yes: run this report again first and act only on a tree it still calls DONE, since git deletes a tree's ignored files unasked and this report is stale once anything writes there. Then: git worktree remove, never --force, with the path quoted so the shell reads it literally (git worktree list --porcelain -z gives it exactly). Only after that succeeded, a landed branch goes, and only while it still points at the commit on its line: git update-ref -d refs/heads/<branch> <that commit>. A replaced tree's branch stays."
    echo "LEFTOVERS: $ndone done, $nhold done but holding something, $nleft left; judged against $basesay; nothing was removed, and nothing is to be without the operator's yes" ;;
  done)       # close a lane. Verification is guidance, not a gate: a non-T0 lane with no
              # verdict still closes, with a stderr warning; verify_coverage in `metrics`
              # is the retrospective signal. T0 (the oracle is the check) never warns.
    tk="${1:?ticket}"; mkdir -p "$ROOT"; tier=""; hv=0
    if [ -f "$LEDGER" ]; then
      # Field-order independent: match the ticket and the event with separate greps (a
      # hand-appended line may put event before ticket), then extract the field.
      tl="$(grep -F "\"ticket\":\"$tk\"" "$LEDGER" 2>/dev/null || true)"
      tier="$(printf '%s\n' "$tl" | grep -F '"event":"intake"' | sed -n 's/.*"tier":"\([^"]*\)".*/\1/p' | tail -1 || true)"
      printf '%s\n' "$tl" | grep -F '"event":"verdict"' | grep -vqF '"mode":"plan"' && hv=1 || true
    fi
    case "$tier" in
      T0*|t0*) ;;
      *) [ "$hv" = 1 ] || echo "orchestrate: warning: $tk closed without a Verifier verdict (tier=${tier:-unknown}); verify_coverage will show the gap" >&2 ;;
    esac
    printf '{"ts":"%s","ticket":"%s","event":"done"}\n' "$(date -u +%FT%TZ)" "$tk" >> "$LEDGER"
    page_nudge done ;;

  page-check) # progress-page checks (0.9.6; contract in references/status-page.html).
              #   page-check <file>            the page alone: prose budgets, finish dates that
              #                                disagree, script that does not parse
              #   page-check --publish <file>  plus the page against the board and the clock,
              #                                run before every publish (the publish hook runs it)
              # Prints one line per failure. Exit 1 on any failure, 2 when the page cannot be
              # read at all (fail closed: an unparseable page is not a passing one).
              # Why deterministic: the refresh rules were prose, and on quiet ticks a router
              # bumped the stamp, appended a history line, and left the rest as written the
              # night before (measured 2026-11-09/10). A fresh stamp proved nothing.
    pub=0; if [ "${1:-}" = --publish ]; then pub=1; shift; fi
    f="${1:?page file}"; [ -f "$f" ] || { echo "page-check: no such file: $f" >&2; exit 2; }
    bad=0
    awk '
      function words(x,  n,a){ n=split(x,a,/[ \t]+/); return n - (a[1]=="") - (a[n]=="" && n>1) }
      # A sentence ends at . ! or ? followed by a space and a capital, or at the end of
      # the text; "e.g." and "11 a.m. ET" do not end one.
      function sentences(x,  y,n){ y=x; gsub(/(^|[^A-Za-z])([aApP]\.[mM]|e\.g|i\.e|etc|vs|approx)\./,"",y)
        n=gsub(/[.!?]+ +[A-Z]/,"",y); return n + 1 }
      function report(name,x,maxw,maxs){
        if (words(x) > maxw) { printf "%s: %d words (budget %d): %.60s...\n", name, words(x), maxw, x; bad=1 }
        if (maxs && sentences(x) > maxs) { printf "%s: %d sentences (budget %d)\n", name, sentences(x), maxs; bad=1 }
      }
      # The string value of key on this line; key must start the line or follow { , or
      # a space, so " t:" never matches inside "at:".
      function field(line,key,  re,rest){ re="(^|[{ ,\t])" key ": *\""
        if (!match(line,re)) return "\001"; rest=substr(line,RSTART+RLENGTH-1)
        if (match(rest,/"([^"\\]|\\.)*"/)) return substr(rest,RSTART+1,RLENGTH-2); return "\001" }
      # Every string on this line belongs to the open array; the array closes when what
      # follows the last string contains ].
      function scan(line,  rest){ rest=line
        if (field(rest,"t")!="\001") { cnt++; report(arr" item "cnt, field(rest,"t"), 30, 0); rest="" ; if (line ~ /\][ \t]*,?[ \t]*$/ && line !~ /\}[ \t]*,?[ \t]*$/) rest="]" }
        while (match(rest,/"([^"\\]|\\.)*"/)) { cnt++; report(arr" item "cnt, substr(rest,RSTART+1,RLENGTH-2), arr=="changed"?20:30, 0); rest=substr(rest,RSTART+RLENGTH) }
        if (rest ~ /\]/) { if (arr=="changed" && cnt>5) { printf "changed: %d bullets (budget 5)\n", cnt; bad=1 }; arr="" } }
      /const DATA = \{/ {in_data=1; seen_data=1; next}
      in_data && /^\};/ {in_data=0}
      !in_data {next}
      arr != "" { scan($0); next }
      /^[ \t]*(changed|needs): *\[/ { arr=($0 ~ /changed/) ? "changed" : "needs"; cnt=0
        line=$0; sub(/^[^[]*\[/,"",line); scan(line); next }
      { x=field($0,"headline"); if (x!="\001") { seen_head=1; report("headline", x, 20, 1); next } }
      { x=field($0,"sublead");  if (x!="\001") { report("sublead", x, 40, 2); next } }
      { x=field($0,"d"); if (x!="\001") report("window step", x, 25, 0) }
      { x=field($0,"m"); if (x!="\001") report("stream item", x, 30, 0) }
      { x=field($0,"t"); if (x!="\001") report("made/history entry", x, 25, 0) }
      END {
        if (!seen_data || !seen_head) { print "page-check: no DATA block with a double-quoted headline found; cannot check this page" > "/dev/stderr"; exit 2 }
        exit bad ? 1 : 0 }
    ' "$f" || { rc=$?; [ "$rc" = 2 ] && exit 2; bad=1; }

    # The page script must parse (node when present; the banner and render are code).
    if command -v node >/dev/null 2>&1; then
      jsd="$(mktemp -d "${TMPDIR:-/tmp}/page-check.XXXXXX")"   # node judges a file by its extension
      awk '/<script>/{f=1;next} /<\/script>/{f=0} f' "$f" > "$jsd/page.js"
      node --check "$jsd/page.js" >/dev/null 2>&1 || { echo "script: the page code does not parse (node --check)"; bad=1; }
      rm -rf "$jsd"
    else
      echo "page-check: node not installed; the parse check was skipped" >&2
    fi

    # Board facts for the cross-checks, read in journal order so the LAST word wins: a
    # ticket closed and then dispatched again is open; a fork answered and then raised
    # again is waiting. Field order inside a row is free.
    facts="$(mktemp "${TMPDIR:-/tmp}/page-facts.XXXXXX")"
    if [ "$pub" = 1 ] && [ -f "$LEDGER" ]; then
      awk '
        function j(k,  r){ r="\"" k "\":\"[^\"]*\""; if (match($0,r)) return substr($0,RSTART+length(k)+4,RLENGTH-length(k)-5); return "" }
        { t=j("ticket"); e=j("event"); fk=j("fork_id"); if (t!="") T[t]=1
          if (e=="done") D[t]=1
          if (e=="dispatched" || e=="intake") { D[t]=0; A[t]=0 }          # reopened: earlier done/approval no longer stands
          if (e=="verdict") { if (j("mode")=="plan") { if (j("verdict")=="APPROVED") P[t]=1; else P[t]=0 }
                              else if (j("verdict")=="APPROVED") A[t]=1; else A[t]=0 }
          if (e=="fork" && fk!="") K[t "/" fk]="open"
          if (e=="decision" && fk!="") K[t "/" fk]="decided" }
        END { for (t in T) print "ticket\t" t; for (t in D) if (D[t]) print "done\t" t
              for (t in A) if (A[t]) print "approved\t" t; for (t in P) if (P[t]) print "plan\t" t
              for (k in K) print "fork\t" k "\t" K[k] }' "$LEDGER" > "$facts"
    fi
    awk -v pub="$pub" -v facts="$facts" '
      BEGIN { while ((getline line < facts) > 0) { split(line,a,"\t"); if (a[1]=="fork") K[a[2]]=a[3]; else F[a[1] "\t" a[2]]=1 }   # an empty facts file must not swallow the page
              split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec",MON," ")
              MRE="(Jan(uary)?|Feb(ruary)?|Mar(ch)?|Apr(il)?|May|June?|July?|Aug(ust)?|Sep(t(ember)?)?|Oct(ober)?|Nov(ember)?|Dec(ember)?)" }
      function field(line,key,  re,rest){ re="(^|[{ ,\t])" key ": *\""
        if (!match(line,re)) return "\001"; rest=substr(line,RSTART+RLENGTH-1)
        if (match(rest,/"([^"\\]|\\.)*"/)) return substr(rest,RSTART+1,RLENGTH-2); return "\001" }
      function fail(m){ print m; bad=1 }
      # Dates in x, normalised to "Nov 18": "Nov 18", "November 18", "18 Nov", "2026-11-18".
      # A month name must be a whole word ("Decision 4" is not December).
      function dates(x, out,  n,m,y,pad,i,num){ n=0; pad=" " x " "; gsub(/[^A-Za-z0-9-]/," ",pad)
        y=pad; while (match(y," " MRE " [0-9][0-9]? ")) { m=substr(y,RSTART+1,RLENGTH-2); y=substr(y,RSTART+RLENGTH-1)
          num=m; sub(/^[A-Za-z]+ /,"",num); out[++n]=substr(m,1,3) " " (num+0) }
        y=pad; while (match(y," [0-9][0-9]? " MRE " ")) { m=substr(y,RSTART+1,RLENGTH-2); y=substr(y,RSTART+RLENGTH-1)
          num=m; sub(/ .*/,"",num); sub(/^[0-9]+ /,"",m); out[++n]=substr(m,1,3) " " (num+0) }
        y=pad; while (match(y,/ 20[0-9][0-9]-[01][0-9]-[0-3][0-9] /)) { m=substr(y,RSTART+1,10); y=substr(y,RSTART+RLENGTH-1)
          out[++n]=MON[substr(m,6,2)+0] " " (substr(m,9,2)+0) }
        return n }
      # Finish dates a sentence claims: a date in the same clause as a forward-looking
      # finish word. Past tense ("completed Nov 7") is a report, not a claim.
      function claims(where,x,  lx,seg,w,d,n,i){ lx=x
        while (match(tolower(lx),/(target[a-z]*|finish[a-z]*|complet[a-z]*|done by|estimat[a-z]*|due)[^.;]*/)) {
          seg=substr(lx,RSTART,RLENGTH); lx=substr(lx,RSTART+RLENGTH); w=tolower(seg); sub(/[^a-z].*/,"",w)
          if (w ~ /^(finished|completed)$/) continue
          n=dates(seg,d); for (i=1;i<=n;i++) { claim[++nc]=d[i]; cwhere[nc]=where } } }
      function short(x){ return length(x)>50 ? substr(x,1,50) "..." : x }
      # What the journal says about one page entry.
      #   kind ask       listed as waiting on the operator (needs, pending)
      #   kind unstarted shown as not started, or as waiting on the operator (next, you, queued, op)
      #   kind finished  shown as done or live
      #   kind other     in flight, built, or waiting on a date: a done ROW is not proof it is
      #                  live, so merged-but-unproven work may stay here
      function judge(sec,label,ref,kind,shown,  key,t){
        if (ref=="\001" || ref=="") { if (sec!="streams") fail(sec ": \"" short(label) "\" has no ref, so it cannot be checked against the journal"); return }
        if (ref ~ /^none:/) {
          if (kind=="ask") fail(sec ": \"" short(label) "\" is an ask with no decision behind it; journal it as a fork and name it fork:<ticket>/<fork_id>")
          else unver++
          return }
        if (ref ~ /^fork:/) { key=substr(ref,6)
          if (!(key in K)) { fail(sec ": \"" short(label) "\" names a decision the journal does not have (" key ")"); return }
          if (K[key]=="decided" && (kind=="ask" || kind=="unstarted")) fail(sec ": \"" short(label) "\" still waits on the operator, but the journal shows it answered")
          return }
        if (ref ~ /^plan:/) { t=substr(ref,6)
          if (!(("ticket\t" t) in F)) { fail(sec ": \"" short(label) "\" names a ticket the journal does not have (" t ")"); return }
          if (kind=="finished" && !(("plan\t" t) in F)) fail(sec ": \"" short(label) "\" is shown as " shown ", but the journal has no approved plan for " t)
          return }
        if (!(("ticket\t" ref) in F)) { fail(sec ": \"" short(label) "\" names a ticket the journal does not have (" ref ")"); return }
        if (kind=="finished") { if (!(("done\t" ref) in F) && !(("approved\t" ref) in F)) fail(sec ": \"" short(label) "\" is shown as " shown ", but the journal has no done row or approved outcome verdict for " ref) }
        else if ((kind=="ask" || kind=="unstarted") && (("done\t" ref) in F)) fail(sec ": \"" short(label) "\" is shown as " shown ", but the journal records " ref " as done") }
      /const DATA = \{/ {in_data=1; next}
      in_data && /^\};/ {in_data=0}
      !in_data {next}
      { if (match($0,/^[ \t]*[A-Za-z_]+:/)) { k=$0; sub(/^[ \t]*/,"",k); sub(/:.*/,"",k)
          if (k ~ /^(headline|sublead|changed|tiles|needs|window|winTitle|winSub|states|order|streams|made|pending|later|estimate|history|howto|foot|updated|updated_at|cadence_minutes|eyebrow)$/) sec=k } }
      sec=="headline" || sec=="sublead" || sec=="winSub" { x=field($0,sec); if (x!="\001") claims(sec,x) }
      sec=="tiles" { l=field($0,"l"); v=field($0,"v"); if (l!="\001" && tolower(l) ~ /target|finish|complet|done by|estimat|due/ && tolower(l) !~ /(finished|completed)/) { n=dates(v " " l,d); for (i=1;i<=n;i++) { claim[++nc]=d[i]; cwhere[nc]="tiles" } } }
      sec=="estimate" { x=field($0,"complete"); if (x!="\001") { ne=dates(x,EST) } }
      sec=="window" { x=field($0,"name"); if (x!="\001") claims("window",x); x=field($0,"d"); if (x!="\001") claims("window",x) }
      # Every entry on the line is judged, wherever the array opens or closes: objects
      # {..} carry their own ref; a bare string in needs or pending has none.
      pub=="1" && (sec=="needs" || sec=="pending" || sec=="window" || sec=="streams") {
        rest=$0; if (sec=="needs" || sec=="pending") sub(/^[ \t]*(needs|pending):[ \t]*\[?/,"",rest)
        while (match(rest,/\{[^{}]*\}|"([^"\\]|\\.)*"/)) { e=substr(rest,RSTART,RLENGTH); rest=substr(rest,RSTART+RLENGTH)
          if (sec=="needs" || sec=="pending") {
            if (substr(e,1,1)=="{") judge(sec,field(e,"t"),field(e,"ref"),"ask","waiting on the operator")
            else judge(sec,substr(e,2,length(e)-2),"\001","ask","waiting on the operator") }
          else if (substr(e,1,1)=="{" && sec=="window") { st=field(e,"state")
            if (st!="\001") judge(sec,field(e,"name"),field(e,"ref"),(st=="done")?"finished":((st=="next"||st=="you")?"unstarted":"other"),st) }
          else if (substr(e,1,1)=="{" && sec=="streams") { st=field(e,"st"); r=field(e,"ref")
            if (st!="\001" && r!="\001") judge(sec,field(e,"n"),r,(st=="live")?"finished":((st=="queued"||st=="op")?"unstarted":"other"),st) } } }
      END {
        for (i=1;i<=nc;i++) {
          if (!ne) { fail(cwhere[i] ": names " claim[i] " as the finish date, but the estimate card gives no date"); continue }
          ok=0; for (q=1;q<=ne;q++) if (claim[i]==EST[q]) ok=1
          if (!ok) fail(cwhere[i] ": names " claim[i] " as the finish date, but the estimate card says " EST[1] (ne>1 ? " to " EST[ne] : "")) }
        if (pub=="1" && unver) print "note: " unver " entries marked none: cannot be checked against the journal"
        exit bad ? 1 : 0 }
    ' "$f" || bad=1
    rm -f "$facts"

    if [ "$pub" = 1 ]; then
      # The stamp is the real publish time: UTC, not in the future, no older than ten
      # minutes. Minutes are computed in awk (no GNU/BSD date arithmetic to differ on).
      now="${PAGE_CHECK_NOW:-$(date -u +%FT%TZ)}"
      ua="$(sed -n 's/^[[:space:]]*updated_at:[[:space:]]*"\([^"]*\)".*/\1/p' "$f" | head -1)"
      case "$ua" in
        20[0-9][0-9]-[01][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-5][0-9]Z)
          age="$(awk -v a="$ua" -v n="$now" '
            function mins(ts,  y,m,d){ y=substr(ts,1,4)+0; m=substr(ts,6,2)+0; d=substr(ts,9,2)+0
              if (m<=2) { y--; m+=12 }                                   # days from civil date
              return (365*y + int(y/4) - int(y/100) + int(y/400) + int((153*(m-3)+2)/5) + d) * 1440 + substr(ts,12,2)*60 + substr(ts,15,2) }
            BEGIN { print mins(n) - mins(a) }')"
          if [ "$age" -lt 0 ]; then echo "updated_at: $ua is in the future (now $now)"; bad=1
          elif [ "$age" -gt 10 ]; then echo "updated_at: $ua is not the publish time (now $now); stamp the page when you publish it, with date -u +%FT%TZ"; bad=1; fi ;;
        *) echo "updated_at: \"$ua\" is not a UTC timestamp from date -u +%FT%TZ"; bad=1 ;;
      esac
      # The stale-top tripwire. Fingerprint everything in DATA except the stamp and the
      # history, whitespace collapsed. If the journal has NEWS since the last passing
      # check (a lane closed, a verdict, a fork raised or answered) and the fingerprint
      # has not moved, only the stamp and history were touched. It catches the lazy
      # refresh that was measured; a refresh that changes one word passes it, so the
      # cross-checks above carry the weight, not this.
      fp="$(awk '/const DATA = \{/{d=1;next} d&&/^\};/{d=0} !d{next}
                 /^[ \t]*(updated|updated_at):/{next}
                 /^[ \t]*history:[ \t]*\[/{h=1} h{ if ($0 ~ /\][ \t]*,?[ \t]*$/) h=0; next }
                 { gsub(/[ \t]+/," "); sub(/^ /,""); sub(/ $/,""); if ($0!="") print }' "$f" | cksum | awk '{print $1}')"
      ev=0; [ -f "$LEDGER" ] && ev="$(grep -E '"event":"(verdict|fork|decision|done)"' "$LEDGER" | grep -vcF '"fork_id":"status-page"' || true)"
      st="$ROOT/status.check"
      if [ -f "$st" ]; then
        read -r ofp oev < "$st" || true
        if [ "${oev:-0}" -lt "$ev" ] && [ "$ofp" = "$fp" ]; then
          echo "stale: the journal has $((ev - ${oev:-0})) new results (lanes closed, verdicts, decisions) since the last checked publish, but nothing on the page changed except the stamp and the history. Rebuild the headline, lead, changed strip, tiles, needs, window, streams and calls from the journal, then add the history line."
          bad=1
        fi
      fi
      # Recorded only on a pass, so a refused page cannot make its own stale state the baseline.
      if [ "$bad" = 0 ]; then mkdir -p "$ROOT"; printf '%s %s\n' "$fp" "$ev" > "$st"; fi
    fi
    exit "$bad" ;;

  *) echo "usage: ledger.sh {core|brief|rules <name>|append '<json>'|retries <ticket> [task]|stopped <ticket> <dispatch_id> [note]|reground|leftovers|result <ticket> <dispatch_id> <file>|metrics [ticket]|feedback <note>|conformance <event[:detail]>...|clarify <skill> [ticket]|decision <ticket> <fork_id> [adr] [note]|goal <note> [spec] [base] [main_model]|done <ticket>}" >&2; exit 64 ;;
esac
