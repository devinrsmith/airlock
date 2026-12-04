# shellcheck shell=bash
# airlock sync: one branch, hub <-> upstream, fast-forward only (D38).

TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
cd "$TMP" || exit 1

export AIRLOCK_DATA_HOME="$TMP/data"
export GIT_CONFIG_GLOBAL="$TMP/gitconfig"
export GIT_CONFIG_NOSYSTEM=1
cat > "$GIT_CONFIG_GLOBAL" <<'EOF2'
[user]
	name = Test Developer
	email = dev@example.invalid
[init]
	defaultBranch = main
EOF2
AIRLOCK="$REPO_ROOT/bin/airlock"
OUT="$TMP/out"
run() { local rc=0; "$AIRLOCK" "$@" > "$OUT" 2>&1 || rc=$?; return $rc; }

# The upstream: a bare repository seeded with main. The hub is made from it,
# so it has the remote "upstream", as any hub from --from-remote does.
git init --quiet -b main "$TMP/seed"
( cd "$TMP/seed" && echo one > f && git add f && git commit --quiet -m one )
git clone --quiet --bare "$TMP/seed" "$TMP/up.git"
"$AIRLOCK" init demo --from-remote "$TMP/up.git" --project widget >/dev/null 2>&1
HUB="$AIRLOCK_DATA_HOME/ws/demo/widget.git"

# Two clones to make commits with: one of the hub (what an agent pushes from),
# one of the upstream (what other work is done in).
git clone --quiet "$HUB" "$TMP/viahub"
git clone --quiet "$TMP/up.git" "$TMP/viaup"
commit() { # clone file message
  ( cd "$1" && echo "$3" >> "$2" && git add "$2" && git commit --quiet -m "$3" )
}
tip() { git -C "$1" rev-parse --verify --quiet "$2" || echo none; }

case_begin "hub ahead: the branch is pushed to the upstream"
( cd "$TMP/viahub" && git checkout --quiet -b agent/x ) && commit "$TMP/viahub" f two
git -C "$TMP/viahub" push --quiet origin agent/x
assert_ok "sync" run sync demo agent/x
assert_contains "$OUT" "hub -> upstream" "says which way"
assert_eq "$(tip "$HUB" refs/heads/agent/x)" "$(tip "$TMP/up.git" refs/heads/agent/x)" "the upstream has the hub's tip"
assert_eq "$(tip "$HUB" refs/heads/agent/x)" "$(tip "$HUB" refs/upstream/upstream/agent/x)" "and the hub's view of it is current"

case_begin "nothing to do when they agree"
assert_ok "sync" run sync demo agent/x
assert_contains "$OUT" "already in step" "says so"

case_begin "hub ahead by more: a fast-forward push"
commit "$TMP/viahub" f three
git -C "$TMP/viahub" push --quiet origin agent/x
assert_ok "dry run" run sync demo agent/x --dry-run
assert_contains "$OUT" "1 commit(s)" "counts what would move"
assert_eq "two" "$(git -C "$TMP/up.git" log -1 --format=%s agent/x)" "dry run moved nothing"
assert_ok "sync" run sync demo agent/x
assert_eq "three" "$(git -C "$TMP/up.git" log -1 --format=%s agent/x)" "pushed"

case_begin "upstream ahead: the hub's branch is fast-forwarded"
git -C "$TMP/viaup" fetch --quiet origin
git -C "$TMP/viaup" checkout --quiet -b agent/x origin/agent/x
commit "$TMP/viaup" f four
git -C "$TMP/viaup" push --quiet origin agent/x
before="$(tip "$HUB" refs/heads/agent/x)"
assert_ok "dry run" run sync demo agent/x --dry-run
assert_eq "$before" "$(tip "$HUB" refs/heads/agent/x)" "dry run leaves the hub alone"
assert_fails "--to-remote refuses when there is nothing to push" run sync demo agent/x --to-remote
assert_contains "$OUT" "nothing to push" "why"
assert_ok "sync" run sync demo agent/x
assert_contains "$OUT" "upstream -> hub" "says which way"
assert_eq "four" "$(git -C "$HUB" log -1 --format=%s agent/x)" "the hub has it"
assert_eq "$(tip "$TMP/up.git" refs/heads/agent/x)" "$(tip "$HUB" refs/heads/agent/x)" "same tip"

case_begin "a branch only the upstream has is created in the hub"
( cd "$TMP/viaup" && git checkout --quiet -b other main ) && commit "$TMP/viaup" g five
git -C "$TMP/viaup" push --quiet origin other
assert_eq "none" "$(tip "$HUB" refs/heads/other)" "not in the hub yet"
assert_ok "sync" run sync demo other
assert_eq "$(tip "$TMP/up.git" refs/heads/other)" "$(tip "$HUB" refs/heads/other)" "created"

case_begin "--from-remote refuses when the hub is ahead"
git -C "$TMP/viahub" pull --quiet --ff-only origin agent/x
commit "$TMP/viahub" f six
git -C "$TMP/viahub" push --quiet origin agent/x
up_before="$(tip "$TMP/up.git" refs/heads/agent/x)"
assert_fails "refuses" run sync demo agent/x --from-remote
assert_contains "$OUT" "nothing to bring" "why"
assert_eq "$up_before" "$(tip "$TMP/up.git" refs/heads/agent/x)" "the upstream is unchanged"
assert_fails "both flags" run sync demo agent/x --to-remote --from-remote

case_begin "diverged: nothing moves, and the message says so"
git -C "$TMP/viaup" checkout --quiet agent/x
git -C "$TMP/viaup" pull --quiet origin agent/x 2>/dev/null || true
git -C "$TMP/viaup" reset --quiet --hard "$up_before"
commit "$TMP/viaup" f elsewhere
git -C "$TMP/viaup" push --quiet origin agent/x
hub_before="$(tip "$HUB" refs/heads/agent/x)"
up_before="$(tip "$TMP/up.git" refs/heads/agent/x)"
assert_fails "sync" run sync demo agent/x
assert_contains "$OUT" "diverged" "says so"
assert_eq "$hub_before" "$(tip "$HUB" refs/heads/agent/x)" "the hub is unchanged"
assert_eq "$up_before" "$(tip "$TMP/up.git" refs/heads/agent/x)" "the upstream is unchanged"
assert_fails "either direction" run sync demo agent/x --to-remote
assert_fails "either direction" run sync demo agent/x --from-remote

case_begin "a refused push leaves the hub as it was"
git -C "$HUB" config remote.upstream.pushurl "$TMP/nowhere.git"
git -C "$TMP/viahub" checkout --quiet -b agent/y main
commit "$TMP/viahub" g y1
git -C "$TMP/viahub" push --quiet origin agent/y
assert_fails "unreachable upstream" run sync demo agent/y
assert_contains "$OUT" "pushing agent/y to upstream failed" "says so"
git -C "$HUB" config --unset remote.upstream.pushurl

case_begin "bad arguments"
assert_fails "no branch" run sync demo
assert_fails "no such branch anywhere" run sync demo nonesuch
assert_contains "$OUT" "no branch nonesuch" "says so"
assert_fails "an option as a branch" run sync demo --nonesuch
assert_fails "not a branch name" run sync demo 'a..b'
assert_fails "no such remote" run sync demo agent/x --remote nope
assert_contains "$OUT" "no such upstream remote" "says so"
assert_fails "no such workspace" run sync nope agent/x
