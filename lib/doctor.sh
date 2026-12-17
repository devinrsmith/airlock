# shellcheck shell=bash
# airlock doctor — verify workspace invariants and host prerequisites (§7).
#
# Reports everything it checks, not only what is wrong: a doctor that prints
# nothing on a healthy workspace leaves you unsure it looked.

doctor_usage() {
  cat <<'EOF'
usage: airlock doctor [<name>] [--fix]

  <name>    workspace to check (default: every workspace, plus host prerequisites)
  --fix     repair what is safely repairable; anything that needs your
            judgement is reported and left alone
EOF
}

DOCTOR_OK=0
DOCTOR_FIXED=0
DOCTOR_WARN=0
DOCTOR_FAIL=0

ck_ok()    { DOCTOR_OK=$((DOCTOR_OK + 1));       printf '  ok      %s\n' "$*"; }
ck_fixed() { DOCTOR_FIXED=$((DOCTOR_FIXED + 1)); printf '  fixed   %s\n' "$*"; }
ck_warn()  { DOCTOR_WARN=$((DOCTOR_WARN + 1));   printf '  warn    %s\n' "$*"; }
ck_fail()  { DOCTOR_FAIL=$((DOCTOR_FAIL + 1));   printf '  FAIL    %s\n' "$*"; }

# A repairable finding: applies the fix under --fix, otherwise reports what
# would be done. Everything safely repairable goes through here so that the
# dry-run and the repair can never describe different things.
ck_repair() { # fix_enabled label fix_cmd...
  local fix="$1" label="$2"; shift 2
  if [ "$fix" = "1" ]; then
    if "$@" >/dev/null 2>&1; then ck_fixed "$label"; else ck_fail "$label (repair failed)"; fi
  else
    ck_fail "$label — repairable with --fix"
  fi
}

# --- host ----------------------------------------------------------------

doctor_host() {
  printf 'host\n'
  if command -v git >/dev/null 2>&1; then
    ck_ok "git $(git --version | awk '{print $3}')"
  else
    ck_fail "git is not on PATH"
  fi

  # The substrate needs KVM and Nix to launch anything. Neither is needed by
  # init or doctor themselves, so a missing one is a warning here, not a
  # failure: the workspace is fine, the host just cannot run it yet.
  if [ -e /dev/kvm ]; then
    if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
      ck_ok "/dev/kvm is readable and writable"
    else
      ck_warn "/dev/kvm exists but is not readable/writable by this user — add yourself to the kvm group"
    fi
  else
    ck_warn "/dev/kvm is missing — this host cannot run a VM (no KVM, or a nested-virt guest)"
  fi

  if command -v nix >/dev/null 2>&1; then
    ck_ok "nix $(nix --version 2>/dev/null | awk '{print $3}')"
  else
    ck_warn "nix is not on PATH — needed to build and launch the guest"
  fi
}

# --- workspace -----------------------------------------------------------

doctor_workspace() { # name fix_enabled
  local name="$1" fix="$2"
  local root work_dir config project flavor branch upstream hub repo ctx
  root="$(workspace_root "$name")"
  [ -d "$root" ] || die "no such workspace: $name"

  printf 'workspace %s (%s)\n' "$name" "$root"

  work_dir="$root/work_dir"
  config="$root/config"

  # --- config, first: everything below is interpreted through it ---
  if [ -f "$config" ]; then
    ck_ok "config present"
  else
    ck_fail "config is missing — cannot verify the rest without it"
    return
  fi
  project="$(config_get "$config" project)"
  flavor="$(config_get "$config" flavor claude)"
  branch="$(config_get "$config" default_branch)"
  upstream="$(config_get "$config" upstream upstream)"
  [ -n "$project" ] || { ck_fail "config declares no project"; return; }
  local unread_key
  while IFS= read -r unread_key; do
    ck_fail "config sets '$unread_key', which airlock does not read — a setting not in effect; launches are refused until the line is deleted"
  done < <(config_unread_keys "$config" "$WORKSPACE_KEYS")
  flavor_row "$flavor" >/dev/null 2>&1 || ck_fail "config declares an unknown flavor: $flavor"

  hub="$root/$project.git"
  repo="$work_dir/.repo"
  ctx="$work_dir/$(flavor_context_file "$flavor")"

  # --- layout (§4) ---
  if [ -L "$work_dir" ]; then
    ck_fail "work_dir is a symlink — the share must be a real directory"
  elif [ -d "$work_dir" ]; then
    ck_ok "work_dir is a real directory"
  else
    ck_fail "work_dir is missing"
  fi

  # Private state inside work_dir would be readable *and writable* by the
  # guest, which is exactly what keeping it in the unmounted root (D3) exists
  # to prevent. Never auto-moved: a file here may be the real one.
  local stray stray_found=0
  for stray in config lock; do
    if [ -e "$work_dir/$stray" ]; then
      ck_fail "work_dir/$stray is inside the share — airlock state must live in the unmounted root"
      stray_found=1
    fi
  done
  [ "$stray_found" = "1" ] || ck_ok "no airlock state inside the share"

  # --- hub ---
  if [ -d "$hub" ] && [ "$(git -C "$hub" rev-parse --is-bare-repository 2>/dev/null)" = "true" ]; then
    ck_ok "hub is a bare repository"
  else
    ck_fail "hub is missing or not bare: $hub"
    return
  fi

  local head_ref
  head_ref="$(git -C "$hub" symbolic-ref --quiet HEAD || true)"
  if [ -z "$head_ref" ]; then
    ck_fail "hub HEAD is detached"
  elif git -C "$hub" rev-parse --verify --quiet "$head_ref" >/dev/null; then
    ck_ok "hub HEAD -> $head_ref"
  elif [ -n "$branch" ] && git -C "$hub" rev-parse --verify --quiet "refs/heads/$branch" >/dev/null; then
    # The failure mode init exists to prevent: HEAD naming a branch that is not
    # there leaves every fresh clone with no checkout at all.
    ck_repair "$fix" "hub HEAD points at $head_ref, which does not exist" \
      git -C "$hub" symbolic-ref HEAD "refs/heads/$branch"
  else
    ck_fail "hub HEAD points at $head_ref, which does not exist, and config's default_branch ($branch) is missing too"
  fi

  local guard
  for guard in receive.denyNonFastForwards receive.denyDeletes; do
    if [ "$(git -C "$hub" config --get "$guard" 2>/dev/null)" = "true" ]; then
      ck_ok "hub $guard=true"
    else
      ck_repair "$fix" "hub $guard is not true" git -C "$hub" config "$guard" true
    fi
  done

  # --- hub upstreams (D8) ---
  local r want
  for r in $(git -C "$hub" remote 2>/dev/null); do
    want="+refs/heads/*:refs/upstream/$r/*"
    # Extra refspecs into the same namespace are the developer's, e.g. a forge's
    # pull request refs (D8); only the branch mapping must be present.
    if git -C "$hub" config --get-all "remote.$r.fetch" 2>/dev/null | grep -qxF -- "$want"; then
      ck_ok "hub remote '$r' fetches into refs/upstream/$r/*"
    else
      ck_repair "$fix" "hub remote '$r' has the wrong fetch refspec" \
        git -C "$hub" config --replace-all "remote.$r.fetch" "$want"
    fi
  done
  [ -n "$(git -C "$hub" remote 2>/dev/null)" ] || ck_ok "hub has no upstream remotes configured"
  [ "$upstream" = "$upstream" ] || true   # config's upstream name is advisory

  # --- the repository the tasks' worktrees belong to (D26) ---
  if [ "$(wd_git "$work_dir" --repo "$repo" -- -C "$repo" rev-parse --is-bare-repository 2>/dev/null)" = "true" ]; then
    ck_ok "repository present, and bare"
  elif wd_is_repo "$work_dir" "$repo"; then
    ck_fail "$repo has a working tree, and no agent should work in it"
  else
    ck_fail "repository is missing or not a git repository: $repo"
    return
  fi

  local want_origin
  want_origin="../../../$project.git"
  if [ "$(wd_git "$work_dir" --repo "$repo" -- -C "$repo" remote get-url origin 2>/dev/null)" = "$want_origin" ]; then
    ck_ok "repository origin is the hub, relative to a worktree ($want_origin)"
  else
    ck_repair "$fix" "repository origin is not the hub relative to a worktree ($want_origin)" \
      wd_git "$work_dir" --repo "$repo" -- -C "$repo" remote set-url origin "$want_origin"
  fi

  if wd_git "$work_dir" --repo "$repo" -- -C "$repo" config --get-all remote.origin.fetch 2>/dev/null \
      | grep -qF '+refs/upstream/*:refs/remotes/upstreams/*'; then
    ck_ok "repository maps upstream refs read-only"
  else
    ck_repair "$fix" "repository is missing the upstream fetch refspec" \
      wd_git "$work_dir" --repo "$repo" -- -C "$repo" config --add remote.origin.fetch '+refs/upstream/*:refs/remotes/upstreams/*'
  fi

  if wd_git "$work_dir" --repo "$repo" -- -C "$repo" config --get "includeIf.gitdir:/work/.path" 2>/dev/null \
      | grep -qx /run/microvm/context/.airlock/gitconfig; then
    ck_ok "repository reaches the hub over SSH inside a guest"
  else
    ck_repair "$fix" "repository does not include the guest's hub config (D33)" \
      wd_git "$work_dir" --repo "$repo" -- -C "$repo" config "includeIf.gitdir:/work/.path" /run/microvm/context/.airlock/gitconfig
  fi
  # In an LFS repository, airlock's pre-push hook keeps git-lfs's out, which
  # would refuse every push to a hub that serves no LFS (D33).
  if lfs_used "$hub" refs/heads/; then
    if grep -qF "$LFS_PREPUSH_MARK" "$repo/hooks/pre-push" 2>/dev/null; then
      ck_ok "LFS: airlock's pre-push hook keeps git-lfs's out"
    else
      ck_repair "$fix" "LFS: the pre-push hook is not airlock's, so pushes may demand an LFS server the hub lacks" \
        lfs_write_prepush "$repo"
    fi
  fi
  if [ -f "$root/agent_key" ] && [ -f "$root/agent_key.pub" ]; then
    ck_ok "workspace has its agent key"
  else
    ck_repair "$fix" "workspace has no agent key (D33)" hub_ensure_key "$root" "$name"
  fi

  # The identity is written into the repository's git config at init, so editing the
  # workspace config afterwards leaves the two disagreeing. `config` edits text
  # only and points here; this is what notices.
  local uname uemail repo_name repo_email
  uname="$(config_get "$config" user_name)"
  uemail="$(config_get "$config" user_email)"
  repo_name="$(wd_git "$work_dir" --repo "$repo" -- -C "$repo" config --get user.name 2>/dev/null || true)"
  repo_email="$(wd_git "$work_dir" --repo "$repo" -- -C "$repo" config --get user.email 2>/dev/null || true)"
  if [ -z "$repo_email" ] && [ -z "$uemail" ]; then
    ck_fail "the repository has no commit identity and config declares none"
  elif [ -z "$uemail" ] && [ -z "$uname" ]; then
    ck_ok "agents commit as $repo_name <$repo_email> (config declares none)"
  elif [ "$repo_name" = "$uname" ] && [ "$repo_email" = "$uemail" ]; then
    ck_ok "agents commit as the config says ($uname <$uemail>)"
  else
    ck_repair "$fix" \
      "agents commit as $repo_name <$repo_email>, config says $uname <$uemail>" \
      doctor_set_identity "$work_dir" "$repo" "$uname" "$uemail"
  fi

  # --- emitted context file (D14) ---
  if [ -f "$ctx" ]; then
    ck_ok "context file present ($(basename "$ctx"))"
  else
    ck_repair "$fix" "context file $(basename "$ctx") is missing" \
      write_context_file "$ctx"
  fi

  # A flavor changed after init leaves the previous flavor's context file in the
  # share, where the agent will read it alongside the right one.
  local other stale_ctx
  for other in claude gemini codex pi; do
    [ "$other" != "$flavor" ] || continue
    stale_ctx="$work_dir/$(flavor_context_file "$other")"
    [ "$stale_ctx" != "$ctx" ] || continue
    [ -f "$stale_ctx" ] || continue
    ck_repair "$fix" \
      "$(basename "$stale_ctx") is left over from another flavor and is still in the share" \
      rm -f "$stale_ctx"
  done

  doctor_tasks "$root" "$repo" "$fix"
}

# Each task (D26): its home and context, a worktree that has to stay
# registered with the repository, and what a run that did not exit cleanly leaves.
doctor_tasks() { # root repo fix_enabled
  local root="$1" repo="$2" fix="$3" d task lock worktree
  for d in "$root"/tasks/*/; do
    [ -d "$d" ] || continue
    d="${d%/}"
    task="$(basename "$d")"
    worktree="$root/work_dir/tasks/$task"

    # A symlinked agent_home sends the substrate's -cri and -store disks next
    # to the link target instead of into the workspace, because it derives both
    # from realpath(AGENT_HOME) by string suffix. Not auto-repairable: the right
    # recovery depends on what is already at the target.
    if [ -L "$d/agent_home" ]; then
      ck_fail "task $task: agent_home is a symlink — its disks would land outside the workspace"
    elif [ -d "$d/agent_home" ]; then
      ck_ok "task $task: agent_home is a real directory"
    else
      ck_repair "$fix" "task $task: agent_home is missing" mkdir -p "$d/agent_home"
    fi
    if [ -d "$d/context" ]; then
      ck_ok "task $task: context present"
    else
      ck_repair "$fix" "task $task: context is missing" mkdir -p "$d/context"
    fi

    # A worktree whose directory is gone, or that the repository no longer lists, is
    # not something to rebuild unasked: its uncommitted work is either lost
    # already or somewhere a person should look.
    if ! wd_is_repo "$root/work_dir" "$worktree"; then
      ck_fail "task $task: worktree $worktree is missing — airlock task rm $(basename "$root") $task, and new again"
    elif [ "$(wd_git "$root/work_dir" --repo "$worktree" -- -C "$worktree" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
           != "$(wd_git "$root/work_dir" --repo "$repo" -- -C "$repo" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" ]; then
      ck_fail "task $task: $worktree is not a worktree of the repository"
    else
      ck_ok "task $task: worktree of the repository"
    fi

    lock="$(lock_file "$d")"
    if lock_is_live "$lock"; then
      ck_ok "task $task: a run holds the lock (pid $(head -1 "$lock"))"
    elif [ -f "$lock" ]; then
      ck_repair "$fix" "task $task: stale lock from a run that is no longer alive" rm -f "$lock"
    fi
    # The writable store disk is per-run and removed on exit, so finding one
    # with no live run means the last run died rather than finished.
    if [ -d "$d/agent_home-store" ] && ! lock_is_live "$lock"; then
      ck_warn "task $task: agent_home-store/ left behind by a run that did not exit cleanly — safe to delete"
    fi
  done
}

cmd_doctor() {
  local name="" fix=0
  while [ $# -gt 0 ]; do
    case "$1" in
      -h|--help) doctor_usage; return 0 ;;
      --fix)     fix=1; shift ;;
      -*)        die "unknown option: $1" ;;
      *)         [ -z "$name" ] || die "unexpected argument: $1"; name="$1"; shift ;;
    esac
  done

  if [ -n "$name" ]; then
    validate_workspace_name "$name"
    doctor_workspace "$name" "$fix"
  else
    doctor_host
    local dh ws
    dh="$(workspaces_home)"
    if [ -d "$dh" ]; then
      for ws in "$dh"/*/; do
        [ -d "$ws" ] || continue
        printf '\n'
        doctor_workspace "$(basename "$ws")" "$fix"
      done
    fi
  fi

  printf '\n%d ok, %d fixed, %d warning(s), %d failure(s)\n' \
    "$DOCTOR_OK" "$DOCTOR_FIXED" "$DOCTOR_WARN" "$DOCTOR_FAIL"
  [ "$DOCTOR_FAIL" -eq 0 ]
}

# Both halves at once: ck_repair takes a single command, and an identity is two.
doctor_set_identity() { # work_dir repo name email
  wd_git "$1" --repo "$2" -- -C "$2" config user.name "${3:-airlock agent}" \
    && wd_git "$1" --repo "$2" -- -C "$2" config user.email "${4:-agent@airlock.invalid}"
}
