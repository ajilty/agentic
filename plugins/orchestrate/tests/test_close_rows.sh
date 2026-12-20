# Closing rows and per-task retries (0.9.10). The board of one real run (2026-12-19/20,
# 133 dispatches) closed 2 lanes against 20 approved outcomes, named no replaced round,
# left four stopped writers with no row, and counted 23 rejections of a many-task ticket
# as one budget. The reminders ride the verdict row; the count follows the task.
R="$HERE/../skills/orchestrate/runtime/ledger.sh"
board=".agents/runs/orchestrate/board.jsonl"
a() { bash "$R" append "$1" 2>&1 >/dev/null; }
has() { case "$1" in *"$2"*) pass;; *) fail "$3: $1";; esac; }
hasnt() { case "$1" in *"$2"*) fail "$3: $1";; *) pass;; esac; }

d="$(mktemp_repo)"; cd "$d"

# 1) retries without task names: the count is what it always was, and stderr is silent.
a '{"ticket":"P","event":"verdict","verdict":"REJECTED"}' >/dev/null
a '{"ticket":"P","event":"verdict","verdict":"REJECTED","mode":"plan"}' >/dev/null
assert_eq "$(bash "$R" retries P 2>&1)" "1" "no tasks: one outcome rejection, nothing on stderr"
assert_eq "$(bash "$R" retries NONE 2>&1)" "0" "unknown ticket counts 0"

# 2) per task: a verdict's task is its own, or the one on the dispatch sharing its id.
a '{"ticket":"L","event":"dispatched","persona":"implementer","dispatch_id":"i1","task":"T7"}' >/dev/null
a '{"ticket":"L","event":"returned","persona":"implementer","dispatch_id":"i1","branch":"wt-t7"}' >/dev/null
a '{"ticket":"L","event":"dispatched","persona":"implementer","dispatch_id":"i9","task":"T9"}' >/dev/null
a '{"ticket":"L","event":"returned","persona":"implementer","dispatch_id":"i9","branch":"wt-t9"}' >/dev/null
a '{"ticket":"L","event":"dispatched","persona":"verifier","dispatch_id":"v1","task":"T7"}' >/dev/null
e1="$(a '{"dispatch_id":"v1","verdict":"REJECTED","event":"verdict","ticket":"L"}')"
has "$e1" 'task T7 rejected, round 1: one retry is left' "first rejection of a task says one retry is left"
has "$e1" '"replaces":"wt-t7" and "task":"T7"' "it names that task's returned branch, not the latest of the ticket"
e2="$(a '{"ticket":"L","event":"verdict","verdict":"REJECTED","task":"T7"}')"
has "$e2" 'round 2: the one retry is spent, so this goes to the operator' "second rejection of a task says the retry is spent"
e9="$(a '{"ticket":"L","event":"verdict","verdict":"REJECTED","task":"T9"}')"
has "$e9" 'task T9 rejected, round 1' "another task of the same ticket has its own budget"
has "$e9" '"replaces":"wt-t9"' "and its own branch"
a '{"ticket":"L","event":"verdict","verdict":"REJECTED","task":"T7","mode":"plan"}' >/dev/null
assert_eq "$(bash "$R" retries L T7 2>/dev/null)" "2" "retries <ticket> <task> counts that task, plan verdicts excluded"
assert_eq "$(bash "$R" retries L T9 2>/dev/null)" "1" "the other task"
assert_eq "$(bash "$R" retries L T8 2>/dev/null)" "0" "a task with no rejection"
assert_eq "$(bash "$R" retries L 2>/dev/null)" "3" "retries <ticket> stays the whole ticket's count on stdout"
has "$(bash "$R" retries L 2>&1 >/dev/null)" 'the budget is per task: T7=2 T9=1' "and says on stderr that the budget is per task"
assert_eq "$(bash "$R" retries L T7 2>&1 >/dev/null)" "" "asking for a task prints nothing on stderr"

# 3) a verdict with no task on a ticket that names tasks: says so, guesses no branch or round.
eu="$(a '{"ticket":"L","event":"verdict","verdict":"REJECTED"}')"
has "$eu" 'this verdict names none' "an untasked verdict on a tasked ticket is called out"
hasnt "$eu" 'wt-t' "and no branch is guessed for it"
hasnt "$eu" 'rejected, round' "nor a round count"

# 3b) the same call-out when no rejection names a task yet, and when the verdict's
#     dispatch (a verifier sent without a task) has none; retries says the budget is per task.
a '{"ticket":"M","event":"dispatched","persona":"implementer","dispatch_id":"m1","task":"T1"}' >/dev/null
a '{"ticket":"M","event":"returned","persona":"implementer","dispatch_id":"m1","branch":"wt-m1"}' >/dev/null
a '{"ticket":"M","event":"dispatched","persona":"verifier","dispatch_id":"mv"}' >/dev/null
em="$(a '{"ticket":"M","event":"verdict","verdict":"REJECTED"}')"
has "$em" 'this verdict names none' "first untasked rejection on a tasked ticket is called out"
hasnt "$em" 'rejected, round' "with no round count"
em2="$(a '{"ticket":"M","event":"verdict","verdict":"REJECTED","dispatch_id":"mv"}')"
has "$em2" 'this verdict names none' "a verdict whose verifier dispatch has no task is called out"
has "$(bash "$R" retries M 2>&1 >/dev/null)" 'the budget is per task' "retries says so even before any rejection names a task"
assert_eq "$(bash "$R" retries M T1 2>/dev/null)" "0" "and the untasked rejections count toward no task"

# 3c) the dispatch row itself: a writer sent again after a rejection with no "replaces".
dn() { a "{\"ticket\":\"$1\",\"event\":\"dispatched\",\"persona\":\"implementer\",\"dispatch_id\":\"$2\"$3}"; }
has "$(dn L i1b ',"task":"T7"')" 'follows a rejection and its row names no "replaces". If it takes over from wt-t7' "a retry row without replaces names the branch to hand over"
assert_eq "$(dn L i9b ',"task":"T9","replaces":"wt-t9"')" "" "a retry row with replaces is silent"
assert_eq "$(dn L i9c ',"task":"T9"')" "" "once a dispatch replaces the branch, a later one is silent"
ex="$(dn L ix '')"
has "$ex" 'names no "task" and earlier dispatches of the ticket do' "a writer row with no task on a tasked ticket is called out"
hasnt "$ex" 'takes over from' "and no replaced branch is guessed for it"
has "$(a '{"ticket":"L","event":"dispatched","persona":"verifier","dispatch_id":"vx"}')" 'names no "task"' "so is a verifier row"
assert_eq "$(a '{"ticket":"L","event":"dispatched","persona":"researcher","dispatch_id":"rx","slug":"s"}')" "" "a researcher row is not"
a '{"ticket":"L","event":"dispatched","persona":"implementer","dispatch_id":"i5","task":"T5"}' >/dev/null
a '{"ticket":"L","event":"returned","persona":"implementer","dispatch_id":"i5","branch":"wt-t5"}' >/dev/null
a '{"ticket":"L","event":"verdict","verdict":"REJECTED","task":"T5","mode":"plan"}' >/dev/null
assert_eq "$(dn L i5b ',"task":"T5"')" "" "a plan-mode rejection is not a rejected round"
assert_eq "$(dn L i8 ',"task":"T8"')" "" "a task with no rejected round is silent"
a '{"ticket":"N","event":"dispatched","persona":"implementer","dispatch_id":"n1"}' >/dev/null
a '{"ticket":"N","event":"returned","persona":"implementer","dispatch_id":"n1","branch":"wt-n1"}' >/dev/null
assert_eq "$(dn N n2 '')" "" "no verdict yet: silent"
a '{"ticket":"N","event":"verdict","verdict":"REJECTED"}' >/dev/null
has "$(dn N n2b '')" 'If it takes over from wt-n1' "an untasked ticket: the retry row without replaces is caught"
assert_eq "$(a '{"ticket":"N","event":"dispatched","persona":"verifier","dispatch_id":"nv"}')" "" "only writer rows are checked"
a '{"ticket":"N","event":"verdict","verdict":"APPROVED"}' >/dev/null
assert_eq "$(dn N n3 '')" "" "after an approval: silent"

# 4) approved: the reminder to close; plan-mode and other rows: none. The row is always written.
ea="$(a '{"ticket":"L","event":"verdict","verdict":"APPROVED","task":"T7"}')"
has "$ea" 'close the lane: ledger.sh done <ticket>' "an approved outcome reminds to close the lane"
assert_eq "$(a '{"ticket":"L","event":"verdict","verdict":"APPROVED","mode":"plan"}')" "" "a plan-mode approval prints nothing"
assert_eq "$(a '{"ticket":"L","event":"verdict","verdict":"REJECTED","mode":"plan"}')" "" "a plan-mode rejection prints nothing"
assert_eq "$(a '{"ticket":"L","event":"verdict","verdict":"INCONSISTENT_ORACLE"}')" "" "another verdict prints nothing"
assert_eq "$(grep -c '"event":"verdict"' "$board")" "16" "every verdict row was appended"

# 5) names with shell and glob characters: counted exactly, shown masked, never expanded.
touch Tfile
a '{"ticket":"G","event":"dispatched","persona":"implementer","dispatch_id":"g1","task":"T*"}' >/dev/null
a '{"ticket":"G","event":"returned","persona":"implementer","dispatch_id":"g1","branch":"b$(touch pwned)`x`;y"}' >/dev/null
eg="$(a '{"ticket":"G","event":"verdict","verdict":"REJECTED","dispatch_id":"g1"}')"
has "$eg" 'task T? rejected, round 1' "a glob in a task name is masked, not expanded"
has "$eg" '"replaces":"b??touch pwned??x??y"' "a hostile branch name is masked"
assert_no_file pwned
assert_eq "$(bash "$R" retries G 'T*' 2>/dev/null)" "1" "the task is matched as text"
assert_eq "$(bash "$R" retries G 'T.' 2>/dev/null)" "0" "not as a pattern"

# 6) stopped: the closing row of a helper the router stopped.
a '{"ticket":"S","event":"dispatched","persona":"implementer","dispatch_id":"s1","task":"T1"}' >/dev/null
a '{"ticket":"S","event":"dispatched","persona":"verifier","dispatch_id":"s2"}' >/dev/null
n0="$(wc -l < "$board")"
bash "$R" stopped S nope >/dev/null 2>&1; assert_eq "$?" "2" "an id never dispatched is refused"
bash "$R" stopped L s1 >/dev/null 2>&1; assert_eq "$?" "2" "an id of another ticket is refused"
assert_eq "$(wc -l < "$board")" "$n0" "and nothing is written"
bash "$R" stopped S s1 'hung "overnight"
second line' >/dev/null 2>&1; assert_eq "$?" "0" "a dispatched id closes"
row="$(tail -n 1 "$board")"
has "$row" '"ticket":"S","event":"returned","persona":"implementer","dispatch_id":"s1","status":"STOPPED","task":"T1","note":"hung \"overnight\" second line"}' "the row carries persona, task and an escaped one-line note"
bash "$R" stopped S s1 >/dev/null 2>&1; assert_eq "$?" "1" "a second stop of the same dispatch is refused"
a '{"ticket":"S","event":"verdict","verdict":"APPROVED","dispatch_id":"s2","mode":"plan"}' >/dev/null
bash "$R" stopped S s2 >/dev/null 2>&1; assert_eq "$?" "1" "a dispatch that already has its verdict is refused"
a '{"ticket":"S","event":"dispatched","dispatch_id":"s3"}' >/dev/null
bash "$R" stopped S s3 >/dev/null 2>&1; has "$(tail -n 1 "$board")" '"persona":"-","dispatch_id":"s3","status":"STOPPED"}' "a dispatch that named no persona closes with persona -"
bash "$R" stopped S >/dev/null 2>&1; [ "$?" != 0 ] && pass || fail "stopped needs a dispatch id"

# 7) reground reads a lane whose last row is a stop as stopped, not as a result to route.
a '{"ticket":"Q","event":"dispatched","persona":"implementer","dispatch_id":"q1"}' >/dev/null
bash "$R" stopped Q q1 >/dev/null 2>&1
rg="$(bash "$R" reground 2>/dev/null)"
has "$rg" 'ticket=Q last=returned:STOPPED persona=implementer -> you stopped it before it finished' "reground says the lane was stopped"
a '{"ticket":"Q2","event":"returned","persona":"implementer","branch":"x"}' >/dev/null
has "$(bash "$R" reground 2>/dev/null)" 'ticket=Q2 last=returned persona=implementer -> route its result' "an ordinary return still routes"
cd /; rm -rf "$d"

# 8) no board: stopped refuses, retries counts 0.
d="$(mktemp_repo)"; cd "$d"
bash "$R" stopped A a1 >/dev/null 2>&1; assert_eq "$?" "2" "no board: stopped refuses"
assert_eq "$(bash "$R" retries A T1 2>&1)" "0" "no board: retries of a task is 0"
cd /; rm -rf "$d"
