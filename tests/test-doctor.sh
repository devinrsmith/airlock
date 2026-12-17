# shellcheck shell=bash
# Behaviour of `airlock doctor` (§7).
#
# Every check is exercised by breaking a real workspace and watching doctor
# notice — and, where it should not repair, watching --fix leave it alone.

TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT

# Run from the temp directory: a stray relative path in a test then lands here
# rather than in the repository (it has happened).
cd "$TMP" || exit 1

export AIRLOCK_DATA_HOME="$TMP/data"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
cat > "$GIT_CONFIG_GLOBAL" <<'EOF'
[user]
	name = Test Developer
	email = dev@example.invalid
[init]
	defaultBranch = main
EOF

AIRLOCK="$REPO_ROOT/bin/airlock"
OUT="$TMP/doctor.out"

# A fresh workspace per case: a doctor test that shares state with the previous
# case reports the previous case's damage.
fresh() { # name -> echoes the workspace root, and nothing else
  local name="$1"
  local src="$TMP/src-$name"   # separate `local`: $name is not set yet in the first
  # Everything is muted: this runs in a command substitution, so a stray line
  # of git chatter would be captured as part of the path.
  {
    git init --quiet -b develop "$src"
    ( cd "$src" || exit 1
      echo one > file.txt
      git add file.txt
      git commit --quiet -m "initial commit" )
    "$AIRLOCK" init "$name" --from-local "$src" --project widget
    "$AIRLOCK" task new "$name" t
  } >/dev/null 2>&1
  printf '%s/ws/%s\n' "$AIRLOCK_DATA_HOME" "$name"
}

doctor() { # args... -> exit code, output in $OUT
  local rc=0
  "$AIRLOCK" doctor "$@" > "$OUT" 2>&1 || rc=$?
  return $rc
}

# --- a healthy workspace --------------------------------------------------

case_begin "clean workspace passes"
WS="$(fresh clean)"
assert_ok "doctor exits 0" doctor clean
assert_contains "$OUT" "0 failure(s)" "no failures"
assert_contains "$OUT" "hub HEAD -> refs/heads/develop" "reports the real HEAD"

# --- repairable drift -----------------------------------------------------

case_begin "a key airlock does not read is reported"
WS="$(fresh unread)"
assert_ok "a clean config passes" doctor unread
printf 'devshell       = off\n' >> "$WS/config"
assert_fails "an unread key fails" doctor unread
assert_contains "$OUT" "config sets 'devshell', which airlock does not read" "names the key"

case_begin "hub guardrails are repaired"
WS="$(fresh guards)"
git -C "$WS/widget.git" config receive.denyDeletes false
assert_fails "drift fails" doctor guards
assert_contains "$OUT" "receive.denyDeletes is not true" "names the guardrail"
assert_ok "--fix repairs" doctor guards --fix
assert_eq "true" "$(git -C "$WS/widget.git" config --get receive.denyDeletes)" "guardrail restored"

case_begin "dangling hub HEAD is repaired from config"
WS="$(fresh head)"
git -C "$WS/widget.git" symbolic-ref HEAD refs/heads/master
assert_fails "dangling HEAD fails" doctor head
assert_contains "$OUT" "does not exist" "explains why"
assert_ok "--fix repairs" doctor head --fix
assert_eq "refs/heads/develop" "$(git -C "$WS/widget.git" symbolic-ref HEAD)" "HEAD restored"

case_begin "a repository origin that is not the relative hub path is repaired"
WS="$(fresh origin)"
git -C "$WS/work_dir/.repo" remote set-url origin "$WS/widget.git"
assert_fails "host-path origin fails" doctor origin
assert_contains "$OUT" "repository origin is not the hub relative to a worktree" "names the problem"
assert_ok "--fix repairs" doctor origin --fix
assert_eq "../../../widget.git" "$(git -C "$WS/work_dir/.repo" remote get-url origin)" "origin restored"

case_begin "missing upstream refspec is repaired"
WS="$(fresh refspec)"
git -C "$WS/work_dir/.repo" config --unset-all remote.origin.fetch 'upstreams'
assert_fails "missing refspec fails" doctor refspec
assert_ok "--fix repairs" doctor refspec --fix
assert_ok "refspec restored" sh -c "git -C '$WS/work_dir/.repo' config --get-all remote.origin.fetch | grep -qF 'refs/remotes/upstreams'"

case_begin "hub remote with the wrong refspec is repaired"
WS="$(fresh hubremote)"
git -C "$WS/widget.git" remote add upstream "https://example.invalid/w.git"
git -C "$WS/widget.git" config remote.upstream.fetch '+refs/heads/*:refs/remotes/upstream/*'
assert_fails "wrong refspec fails" doctor hubremote
assert_contains "$OUT" "wrong fetch refspec" "names the problem"
assert_ok "--fix repairs" doctor hubremote --fix
assert_eq "+refs/heads/*:refs/upstream/upstream/*" \
  "$(git -C "$WS/widget.git" config --get remote.upstream.fetch)" "refspec restored"

case_begin "extra hub refspecs into the upstream's namespace are left alone"
WS="$(fresh prrefs)"
git -C "$WS/widget.git" remote add upstream "https://example.invalid/w.git"
git -C "$WS/widget.git" config remote.upstream.fetch '+refs/heads/*:refs/upstream/upstream/*'
git -C "$WS/widget.git" config --add remote.upstream.fetch '+refs/pull/*/head:refs/upstream/upstream/pull/*'
assert_ok "pull refspec passes" doctor prrefs
assert_ok "--fix leaves it" doctor prrefs --fix
assert_eq "2" "$(git -C "$WS/widget.git" config --get-all remote.upstream.fetch | wc -l | tr -d ' ')" "both refspecs kept"

case_begin "missing emitted context file is regenerated"
WS="$(fresh ctx)"
rm "$WS/work_dir/CLAUDE.md"
assert_fails "missing context file fails" doctor ctx
assert_ok "--fix regenerates" doctor ctx --fix
assert_file "$WS/work_dir/CLAUDE.md"
assert_contains "$WS/work_dir/CLAUDE.md" "agent/<task>" "regenerated content is right"

case_begin "a task's stale lock is cleared, its live lock is left alone"
WS="$(fresh lock)"
echo $$ > "$WS/tasks/t/lock"              # a live pid, but nothing holds the lock
assert_fails "stale lock fails" doctor lock
assert_contains "$OUT" "stale lock" "names it as stale"
assert_ok "--fix clears it" doctor lock --fix
assert_absent "$WS/tasks/t/lock"
hold_lock "$WS/tasks/t/lock"
assert_ok "live lock is not a failure" doctor lock
assert_contains "$OUT" "a run holds the lock" "reported as held"
assert_ok "--fix leaves it alone" doctor lock --fix
assert_file "$WS/tasks/t/lock"
drop_lock "$WS/tasks/t/lock"

# --- findings doctor must NOT repair --------------------------------------

case_begin "a task's symlinked agent_home is reported and never repaired"
WS="$(fresh symlink)"
rmdir "$WS/tasks/t/agent_home"
ln -s "$TMP/elsewhere" "$WS/tasks/t/agent_home"
mkdir -p "$TMP/elsewhere"
assert_fails "symlink fails" doctor symlink
assert_contains "$OUT" "agent_home is a symlink" "names it"
assert_contains "$OUT" "outside the workspace" "explains the consequence"
assert_fails "--fix does not silence it" doctor symlink --fix
assert_ok "still a symlink" test -L "$WS/tasks/t/agent_home"

case_begin "airlock state inside the share is reported and never repaired"
WS="$(fresh stray)"
cp "$WS/config" "$WS/work_dir/config"
assert_fails "stray state fails" doctor stray
assert_contains "$OUT" "work_dir/config is inside the share" "names the file"
assert_fails "--fix does not remove it" doctor stray --fix
assert_file "$WS/work_dir/config"

# --- crashed-run leftovers ------------------------------------------------

case_begin "a task's leftover store disk warns without failing"
WS="$(fresh leftover)"
mkdir -p "$WS/tasks/t/agent_home-store"
assert_ok "warning does not fail the run" doctor leftover
assert_contains "$OUT" "did not exit cleanly" "explains the leftover"

# --- host and multi-workspace modes ---------------------------------------

case_begin "no argument checks the host and every workspace"
assert_ok "host section present" sh -c "'$AIRLOCK' doctor > '$OUT' 2>&1 || true; grep -q '^host' '$OUT'"
assert_contains "$OUT" "workspace clean" "includes a workspace"

case_begin "unknown workspace is refused"
assert_fails "unknown name" doctor nosuchworkspace
