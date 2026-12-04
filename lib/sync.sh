# shellcheck shell=bash
# airlock sync — move one branch between the hub and an upstream, fast-forward
# only (D38).
#
# `fetch` refreshes every ref of an upstream into refs/upstream/<remote>/*; this
# is the targeted pair of it. It fetches the one branch, works out which side is
# ahead, and moves the other side up to it: hub to upstream (a push, the
# developer's publishing act, D6) or upstream to hub (a fast-forward of the
# hub's own branch, for work done elsewhere on a branch an agent also pushes).
# Neither side is ever rewritten: when the two have diverged it stops and says
# so, and what to do about it is the developer's, in their own checkout.
#
# Both repositories are the host's: the hub lives in the workspace root (D33),
# so git on it is plain, as in fetch.

sync_usage() {
  cat <<'EOF'
usage: airlock sync <name> <branch> [--remote <remote>] [--to-remote | --from-remote] [--dry-run]

Brings <branch> in step between the workspace's hub and an upstream remote,
whichever way is a fast-forward:

  hub is ahead        push the branch from the hub to the upstream
  upstream is ahead   fast-forward the hub's branch to the upstream's
  same commit         nothing to do
  diverged            refuses; sort it out in your own checkout

A branch that exists on one side only is created on the other.

  --remote <remote>   the upstream (default: the workspace's `upstream`, or the
                      only remote the hub has)
  --to-remote         only ever push; fail if the upstream is ahead
  --from-remote       only ever update the hub; fail if the hub is ahead
  --dry-run           fetch, then say what would move, and move nothing
EOF
}

# Decides what sync would do, from the two tips. Sets
#   SYNC_ACTION   push | pull | current | diverged
#   SYNC_HUB_TIP, SYNC_UP_TIP   the tips ("" when the branch is absent there)
sync_plan() { # hub remote branch
  local hub="$1" remote="$2" branch="$3"
  SYNC_HUB_TIP="$(git -C "$hub" rev-parse --verify --quiet "refs/heads/$branch^{commit}" || true)"
  SYNC_UP_TIP="$(git -C "$hub" rev-parse --verify --quiet "refs/upstream/$remote/$branch^{commit}" || true)"
  if [ -z "$SYNC_HUB_TIP" ] && [ -z "$SYNC_UP_TIP" ]; then
    SYNC_ACTION=none
  elif [ -z "$SYNC_UP_TIP" ]; then
    SYNC_ACTION=push
  elif [ -z "$SYNC_HUB_TIP" ]; then
    SYNC_ACTION=pull
  elif [ "$SYNC_HUB_TIP" = "$SYNC_UP_TIP" ]; then
    SYNC_ACTION=current
  elif git -C "$hub" merge-base --is-ancestor "$SYNC_UP_TIP" "$SYNC_HUB_TIP"; then
    SYNC_ACTION=push
  elif git -C "$hub" merge-base --is-ancestor "$SYNC_HUB_TIP" "$SYNC_UP_TIP"; then
    SYNC_ACTION=pull
  else
    SYNC_ACTION=diverged
  fi
}

cmd_sync() {
  local name="" branch="" remote="" want="" dry=0
  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help)       sync_usage; return 0 ;;
      --remote)        remote="${2-}"; [ -n "$remote" ] || die "--remote needs a name"; shift 2 ;;
      --to-remote)   [ "$want" != "pull" ] || die "--to-remote and --from-remote are mutually exclusive"; want=push; shift ;;
      --from-remote) [ "$want" != "push" ] || die "--to-remote and --from-remote are mutually exclusive"; want=pull; shift ;;
      --dry-run)       dry=1; shift ;;
      -*)              die "unknown option: $1" ;;
      *)
        if [ -z "$name" ]; then name="$1"
        elif [ -z "$branch" ]; then branch="$1"
        else die "unexpected argument: $1"; fi
        shift ;;
    esac
  done
  [ -n "$name" ] && [ -n "$branch" ] || { sync_usage >&2; die "a workspace and a branch are required"; }
  validate_workspace_name "$name"
  # Never read as an option, and a name git accepts as a branch.
  case "$branch" in -*) die "not a branch name: $branch" ;; esac
  git check-ref-format --branch "$branch" >/dev/null 2>&1 || die "not a branch name: $branch"
  ws_open "$name"

  local remotes
  remotes="$(git -C "$WS_HUB" remote 2>/dev/null || true)"
  [ -n "$remotes" ] || die "workspace $name has no upstream remotes configured"
  if [ -z "$remote" ]; then
    # The workspace's own upstream, else the only remote there is.
    remote="$(config_get "$WS_CONFIG" upstream)"
    if ! printf '%s\n' "$remotes" | grep -qx -- "$remote"; then
      [ "$(printf '%s\n' "$remotes" | wc -l)" = "1" ] \
        || die "which upstream? --remote <remote> (configured: $(printf '%s' "$remotes" | tr '\n' ' '))"
      remote="$remotes"
    fi
  else
    printf '%s\n' "$remotes" | grep -qx -- "$remote" \
      || die "no such upstream remote: $remote (configured: $(printf '%s' "$remotes" | tr '\n' ' '))"
  fi

  # Only this branch, into the namespace fetch uses, so it is seen by agents
  # as upstreams/<remote>/<branch> exactly as a full fetch would leave it. A
  # branch the remote lacks is not an error: sync creates it there.
  local tracking="refs/upstream/$remote/$branch"
  info "fetching $branch from $remote ($(git -C "$WS_HUB" remote get-url "$remote"))"
  if git -C "$WS_HUB" ls-remote --exit-code --heads "$remote" "refs/heads/$branch" >/dev/null 2>&1; then
    git -C "$WS_HUB" fetch --quiet "$remote" "+refs/heads/$branch:$tracking" \
      || die "fetching $branch from $remote failed"
  else
    # Not there (or unreachable, which the push would say): forget a stale ref.
    git -C "$WS_HUB" update-ref -d "$tracking" 2>/dev/null || true
  fi

  sync_plan "$WS_HUB" "$remote" "$branch"
  case "$SYNC_ACTION" in
    none)     die "no branch $branch in the hub or on $remote" ;;
    diverged) die "$branch has diverged: the hub is at ${SYNC_HUB_TIP:0:12} and $remote at ${SYNC_UP_TIP:0:12}, and neither contains the other.
  Nothing was changed. Fetch the hub into your own checkout, rebase or merge there,
  and push the result to the hub; then run sync again." ;;
    current)  info "$branch is already in step with $remote (${SYNC_HUB_TIP:0:12})"; return 0 ;;
  esac
  if [ -n "$want" ] && [ "$want" != "$SYNC_ACTION" ]; then
    case "$SYNC_ACTION" in
      push) die "$branch is ahead in the hub, not on $remote: nothing to bring from the upstream (drop --from-remote to push it)" ;;
      pull) die "$branch is ahead on $remote, not in the hub: nothing to push (drop --to-remote to update the hub)" ;;
    esac
  fi

  # What the destination will not receive: LFS objects travel by their own
  # transfer, which the hub does not serve (D25), so only pointers move.
  if lfs_used_at "$WS_HUB" "$SYNC_HUB_TIP" ${SYNC_UP_TIP:+"$SYNC_UP_TIP"} 2>/dev/null; then
    warn "this repository uses Git LFS: sync moves commits and pointers, not LFS objects (D25)"
  fi

  case "$SYNC_ACTION" in
    push)
      if [ -z "$SYNC_UP_TIP" ]; then
        info "$branch: hub -> $remote, new branch at ${SYNC_HUB_TIP:0:12}"
      else
        info "$branch: hub -> $remote, ${SYNC_UP_TIP:0:12}..${SYNC_HUB_TIP:0:12} ($(git -C "$WS_HUB" rev-list --count "$SYNC_UP_TIP..$SYNC_HUB_TIP") commit(s))"
      fi
      [ "$dry" = "0" ] || { info "dry run: nothing pushed"; return 0; }
      # No +, no --force: whatever the remote cannot fast-forward it refuses,
      # even if the branch moved since the fetch above.
      git -C "$WS_HUB" push --quiet "$remote" "$SYNC_HUB_TIP:refs/heads/$branch" \
        || die "pushing $branch to $remote failed; the hub is unchanged"
      git -C "$WS_HUB" update-ref "$tracking" "$SYNC_HUB_TIP"
      info "pushed $branch to $remote"
      ;;
    pull)
      if [ -z "$SYNC_HUB_TIP" ]; then
        info "$branch: $remote -> hub, new branch at ${SYNC_UP_TIP:0:12}"
      else
        info "$branch: $remote -> hub, ${SYNC_HUB_TIP:0:12}..${SYNC_UP_TIP:0:12} ($(git -C "$WS_HUB" rev-list --count "$SYNC_HUB_TIP..$SYNC_UP_TIP") commit(s))"
      fi
      [ "$dry" = "0" ] || { info "dry run: the hub is unchanged"; return 0; }
      # The old value is the one planned from (empty: the branch must not exist): a push from an agent that landed
      # meanwhile makes this fail rather than be overwritten.
      git -C "$WS_HUB" update-ref -m "airlock sync: fast-forward from $remote" \
          "refs/heads/$branch" "$SYNC_UP_TIP" "$SYNC_HUB_TIP" \
        || die "the hub's $branch moved while syncing; run sync again"
      info "updated the hub's $branch from $remote"
      ;;
  esac
}
