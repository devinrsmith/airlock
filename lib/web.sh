# shellcheck shell=bash
# airlock web — every workspace's hub, read-only, in a browser (D35).
#
# cgit behind lighttpd, run as a systemd --user unit like the hub service (D33)
# and the registry caches (D21). A viewer and nothing more: it keeps no review
# state (D16), serves no git transport, and shows the hubs only — never .repo
# or a worktree, which are the agent's to write (D34).
#
# It listens on 127.0.0.2, not 127.0.0.1. A guest reaches host loopback through
# slirp, but slirp maps the guest's 10.0.2.2 to 127.0.0.1 alone, so a service
# listing every workspace's hub stays out of every guest's reach, where the hub
# service gives each guest its own hub and nothing else.
#
# What it renders was written by agents: commit messages, paths, file contents.
# So no cgit filter runs by default (no highlighting, no README rendering),
# every response forbids scripts, and the unit sees each hub read-only and
# nothing else of the workspaces. Syntax highlighting is the one filter on
# offer, and only when asked for: --highlight at start, cgit's own Pygments
# filter as packaged (D35).

web_usage() {
  cat <<'EOF'
usage: airlock web [start | stop | restart | status] [--highlight | --no-highlight]

  start     start the read-only web view of every workspace's hub
  stop      stop it
  restart   stop it, then start it
  status    whether it runs, and where (the default)

  --highlight     syntax-highlight files, with the filter cgit ships (Pygments).
                  It runs a parser over what agents wrote, which is why it is
                  off unless asked for.
  --no-highlight  turn it off again. With neither, start and restart keep the
                  last choice, and the default is off.

It listens on 127.0.0.2, which guests cannot reach, and shows each workspace
at http://127.0.0.2:<port>/<workspace>/ (airlock path <name> --web). From
another machine, keep the address: ssh -L 127.0.0.2:<port>:127.0.0.2:<port>.
EOF
}

# Not 127.0.0.1: see the top of this file.
web_addr() { printf '%s\n' "${AIRLOCK_WEB_ADDR:-127.0.0.2}"; }
web_port() { printf '%s\n' "${AIRLOCK_WEB_PORT:-5110}"; }
# With a workspace, its page; given "", the index.
web_url()  { printf 'http://%s:%s/%s\n' "$(web_addr)" "$(web_port)" "${1:+$1/}"; }
WEB_UNIT="airlock-web"

# The service's own files: lighttpd.conf, cgitrc, and which workspaces
# directory it serves. All rewritten at every start, so state, not data.
web_home() {
  if [ -n "${AIRLOCK_WEB_HOME:-}" ]; then
    printf '%s\n' "$AIRLOCK_WEB_HOME"
  else
    printf '%s/airlock/web\n' "${XDG_STATE_HOME:-$HOME/.local/state}"
  fi
}

# Whether to highlight: the flag given to start, else what the last start
# recorded, else off. State, like the rest of web_home(), so that the restart
# init and rm cause keeps the choice.
web_highlight_choice() { # on|off|"" -> on or off
  if [ -n "$1" ]; then printf '%s\n' "$1"
  elif [ "$(cat "$(web_home)/highlight" 2>/dev/null)" = on ]; then printf 'on\n'
  else printf 'off\n'
  fi
}

# A package root: from its variable (tests), else built from airlock's nixpkgs
# like the hub's sshd. Not baked into an installed build: the service is
# optional, and cgit's closure is most of 300 MiB.
web_pkg() { # attribute variable
  local root="${!2:-}" nixpkgs
  if [ -z "$root" ]; then
    nixpkgs="$(nixpkgs_ref)" || die "cannot tell which $1 to run: no nixpkgs in ${AIRLOCK_FLAKE_LOCK:-$AIRLOCK_LIB/../flake.lock}"
    command -v nix >/dev/null 2>&1 || die "nix is not on PATH; it is what provides $1 for airlock web"
    root="$(nix build --no-link --print-out-paths "$nixpkgs#$1" | head -1)" \
      || die "could not build $nixpkgs#$1"
  fi
  printf '%s\n' "$root"
}

# Paths go into lighttpd.conf and cgitrc, and into systemd properties, where a
# colon separates a bind's source from its destination.
web_plain_path() { # path
  hub_plain_path "$1"
  case "$1" in
    *:*) die "airlock web cannot serve a path with a colon in it: $1" ;;
  esac
}

# Every workspace with a hub to show: its name, then its hub.
web_hubs() {
  local dh ws name project
  dh="$(workspaces_home)"
  for ws in "$dh"/*/; do
    [ -d "$ws" ] || continue
    ws="${ws%/}"
    name="$(basename "$ws")"
    [ -f "$ws/config" ] || continue
    project="$(config_get "$ws/config" project)"
    [ -n "$project" ] && [ -d "$ws/$project.git" ] || continue
    ( web_plain_path "$ws/$project.git" ) 2>/dev/null \
      || { warn "workspace $name: its hub's path cannot be served"; continue; }
    printf '%s\t%s\n' "$name" "$ws/$project.git"
  done
}

# No filter is configured: cgit's about- and source-filters run more parsers
# over agent content, and the about-filter emits HTML the agent wrote. No
# snapshots, no git over HTTP, no cache, so the unit writes nothing.
web_write_cgitrc() { # home hubs cgit highlight(on|off)
  local name hub project
  {
    cat <<'EOF'
# Written by airlock web start; regenerated at every start.
root-title=airlock
root-desc=Workspace hubs, read-only
virtual-root=/
css=/cgit.css
css=/airlock-dark.css
logo=/cgit.png
favicon=/favicon.ico
js=
robots=noindex, nofollow
cache-size=0
enable-http-clone=0
snapshots=
enable-git-config=0
enable-index-owner=0
enable-commit-graph=1
enable-log-filecount=1
enable-log-linecount=1
branch-sort=age
EOF
    if [ "$4" = on ]; then
      printf 'source-filter=exec:%s/lib/cgit/filters/syntax-highlighting.py\n' "$3"
    fi
    while IFS=$'\t' read -r name hub; do
      [ -n "$name" ] || continue
      project="$(basename "$hub" .git)"
      printf '\nrepo.url=%s\nrepo.path=%s\nrepo.desc=%s\n' "$name" "$hub" "$project"
    done <<< "$2"
  } > "$1/cgitrc.new"
  mv "$1/cgitrc.new" "$1/cgitrc"
}

# A second stylesheet, after cgit's own, that follows the operating system's
# light/dark setting: it does something only under prefers-color-scheme: dark,
# so a light system gets cgit's stock look. Plain CSS, no script, so the CSP is
# unchanged. Written at every start beside the other generated files. The rules
# are cgit's own dark mode, css: Support for dark mode (2e40a36, after 1.3.1,
# GPL-2.0, Samuel Lidén Borell), verbatim: when the pinned cgit includes it,
# drop this file with its alias, cgitrc line, tests and the D35 note.
web_write_dark_css() { # home
  cat > "$1/airlock-dark.css.new" <<'CSS'
:root { color-scheme: light dark; }
@media only all and (prefers-color-scheme: dark) {
	html, div#cgit { color: #eee; background: #171717; }
	div#cgit a { color: #3af; }
	div#cgit .diffstat-header a { color: #28d; }
	div#cgit table#header td.main a { color: #eee; }
	div#cgit table#header td.sub { color: #999; }
	div#cgit table.tabs { border-bottom-color: #444; }
	div#cgit table.tabs td a { color: #888; }
	div#cgit table.tabs td a.active { color: #fff; background-color: #444; }
	div#cgit div.path { color: #eee; background-color: #333; }
	div#cgit div.content { border-bottom-color: #bbb; }
	div#cgit table.list tr { background: #171717; }
	div#cgit table.list tr.logheader { background: #171717; }
	div#cgit table.list tr:nth-child(even) { background: #171717; }
	div#cgit table.list tr:nth-child(odd) { background: #1f1f1f; }
	div#cgit table.list tr:hover { background: #333; }
	div#cgit table.list tr.nohover { background: #171717; }
	div#cgit table.list tr.nohover:hover { background: #171717; }
	div#cgit table.list tr.nohover-highlight:hover:nth-child(even) { background: #171717; }
	div#cgit table.list tr.nohover-highlight:hover:nth-child(odd) { background: #1f1f1f; }
	div#cgit table.list td.commitgraph .column1 { color: #f55; }
	div#cgit table.list td.commitgraph .column2 { color: #5f5; }
	div#cgit table.list td.commitgraph .column3 { color: #ff5; }
	div#cgit table.list td.commitgraph .column4 { color: #55f; }
	div#cgit table.list td.commitgraph .column5 { color: #f5f; }
	div#cgit table.list td.commitgraph .column6 { color: #5ff; }
	div#cgit table.list td a { color: #eee; }
	div#cgit table.list td a.ls-dir { color: #28d; }
	div#cgit table.list td a:hover { color: #3af; }
	div#cgit table#downloads { border-color: #888; }
	div#cgit table#downloads th { background-color: #333; }
	div#cgit div#blob { border-color: #eee; }
	div#cgit table.blob { border-top-color: #eee; }
	div#cgit table.blob td.hashes,
	div#cgit table.blob td.lines { color: #eee; }
	div#cgit table.blob td.linenumbers { border-right-color: gray; }
	div#cgit table.blob td.linenumbers a,
	div#cgit table.ssdiff td.lineno a { color: gray; }
	div#cgit table.blob td.linenumbers a:hover,
	div#cgit table.ssdiff td.lineno a:hover { color: #eee; }
	div#cgit table.blame div.alt:nth-child(even) { background: #171717; }
	div#cgit table.blame div.alt:nth-child(odd) { background: #1f1f1f; }
	div#cgit table.bin-blob { border-color: #eee; }
	div#cgit table.bin-blob th { border-color: #888; }
	div#cgit table.bin-blob td { border-left-color: #888; }
	div#cgit div.cgit-panel table { border-color: #555; background-color: #282828; }
	div#cgit div.notes { border-color: #661; background-color: #220; }
	div#cgit table.diffstat { border-color: #555; background-color: #282828; }
	div#cgit table.diffstat td span.modechange { color: #c66; }
	div#cgit table.diffstat td.add a { color: #6c6; }
	div#cgit table.diffstat td.del a { color: #c66; }
	div#cgit table.diffstat td.upd a { color: #3af; }
	div#cgit table.diffstat td.graph td.add { background-color: #3a3; }
	div#cgit table.diffstat td.graph td.rem { background-color: #a33; }
	div#cgit div.diffstat-summary { color: #777; }
	div#cgit table.diff td div.head { color: #eee; }
	div#cgit table.diff td div.hunk { color: #28d; }
	div#cgit table.diff td div.add { color: #6c6; }
	div#cgit table.diff td div.del { color: #c66; }
	div#cgit table.list td.reposection { color: #777; }
	div#cgit ul.pager a { color: #888; }
	div#cgit span.age-mins { color: #7f7; }
	div#cgit span.age-hours { color: #7f7; }
	div#cgit span.age-days { color: #9d9; }
	div#cgit span.age-weeks { color: #bbb; }
	div#cgit span.age-months { color: #888; }
	div#cgit span.age-years { color: #666; }
	div#cgit span.insertions { color: #7f7; }
	div#cgit span.deletions { color: #e33; }
	div#cgit div.footer { color: #555; }
	div#cgit div.footer a { color: #555; }
	div#cgit a.branch-deco { color: #fff; background-color: #361; border-color: #3b2; }
	div#cgit a.tag-deco { color: #fff; background-color: #650; border-color: #ba3; }
	div#cgit a.tag-annotated-deco { color: #fff; background-color: #840; border-color: #b96; }
	div#cgit a.remote-deco { color: #fff; background-color: #348; border-color: #67c; }
	div#cgit a.deco { color: #fff; background-color: #922; border-color: #d55; }
	div#cgit a.branch-deco:hover, div#cgit table.list td a.branch-deco:hover,
	div#cgit a.tag-deco:hover, div#cgit table.list td a.tag-deco:hover,
	div#cgit a.tag-annotated-deco:hover, div#cgit table.list td a.tag-annotated-deco:hover,
	div#cgit a.remote-deco:hover, div#cgit table.list td a.remote-deco:hover,
	div#cgit a.deco:hover, div#cgit table.list td a.deco:hover { color: #fff; }
	div#cgit table.stats { border-color: #555; }
	div#cgit table.stats th { background-color: #333; border-color: #555; }
	div#cgit table.stats td { border-color: #555; }
	div#cgit table.stats td.sum { color: #5C7E9B; }
	div#cgit table.vgraph { border-color: #eee; }
	div#cgit table.vgraph th { background-color: #1f1f1f; border-color: black; }
	div#cgit table.vgraph div.bar { background-color: #1f1f1f; }
	div#cgit table.hgraph { border-color: #eee; }
	div#cgit table.hgraph th { background-color: #1f1f1f; border-color: #eee; }
	div#cgit table.hgraph div.bar { background-color: #1f1f1f; }
	div#cgit table.ssdiff td { border-left-color: #555; border-right-color: #555; }
	div#cgit table.ssdiff td.add { color: #eee; background: #353; }
	div#cgit table.ssdiff td.add_dark { color: #eee; background: #030; }
	div#cgit table.ssdiff span.add { background: #030; }
	div#cgit table.ssdiff td.del { color: #eee; background: #533; }
	div#cgit table.ssdiff td.del_dark { color: #eee; background: #411; }
	div#cgit table.ssdiff span.del { background: #300; }
	div#cgit table.ssdiff td.changed { color: #eee; background: #553; }
	div#cgit table.ssdiff td.changed_dark { color: #eee; background: #330; }
	div#cgit table.ssdiff td.lineno { color: #eee; background: #1f1f1f; }
	div#cgit table.ssdiff td.hunk { color: #eee; background: #0D3D64; border-top-color: #555; border-bottom-color: #555; }
	div#cgit table.ssdiff td.head { border-top-color: #555; border-bottom-color: #555; }
	div#cgit table.ssdiff td.head div.head { color: #eee; }
	div#cgit table.ssdiff td.foot { border-top-color: #555; }
}
CSS
  mv "$1/airlock-dark.css.new" "$1/airlock-dark.css"
}

# Everything that is not a static file is cgit. The Host check refuses any name
# that is not loopback, so a web page that rebinds its own name to 127.0.0.2
# gets nothing (an ssh -L tunnel on another port still works). The CSP stops
# scripts outright; inline styles are allowed because cgit draws its diffstat
# bars with them, and with default-src 'none' CSS has nowhere to send anything.
web_write_lighttpd() { # home cgit
  local home="$1" cgit="$2/cgit" f
  {
    cat <<EOF
# Written by airlock web start; regenerated at every start.
server.modules = ( "mod_access", "mod_alias", "mod_setenv", "mod_cgi" )
server.bind = "$(web_addr)"
server.port = $(web_port)
server.document-root = "$cgit"
server.tag = "airlock"
mimetype.assign = ( ".css" => "text/css", ".png" => "image/png", ".ico" => "image/x-icon", ".txt" => "text/plain" )
setenv.set-environment = ( "CGIT_CONFIG" => "$home/cgitrc" )
setenv.set-response-header = (
  "Content-Security-Policy" => "default-src 'none'; style-src 'self' 'unsafe-inline'; img-src 'self'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'",
  "X-Content-Type-Options" => "nosniff",
  "Referrer-Policy" => "no-referrer"
)
\$HTTP["host"] !~ "^(localhost|127\\.[0-9.]+|\\[::1\\])(:[0-9]+)?\$" {
  url.access-deny = ( "" )
}
cgi.assign = ( "cgit.cgi" => "" )
EOF
    printf 'alias.url = ('
    for f in cgit.css cgit.png favicon.ico robots.txt; do
      printf ' "/%s" => "%s/%s",' "$f" "$cgit" "$f"
    done
    printf ' "/airlock-dark.css" => "%s/airlock-dark.css",' "$home"
    printf ' "" => "%s/cgit.cgi" )\n' "$cgit"
  } > "$home/lighttpd.conf.new"
  mv "$home/lighttpd.conf.new" "$home/lighttpd.conf"
}

web_state() {
  systemctl --user is-active "$WEB_UNIT" 2>/dev/null || true
}

web_running() { [ "$(web_state)" = "active" ]; }

# Running, and serving this data directory's workspaces: what a URL printed for
# one of them, or a restart on its behalf, needs. Each start records which.
web_serving() {
  web_running || return 1
  [ "$(cat "$(web_home)/workspaces" 2>/dev/null)" = "$(workspaces_home)" ]
}

web_preflight() {
  local tool
  for tool in systemctl systemd-run; do
    command -v "$tool" >/dev/null 2>&1 \
      || die "airlock web runs as a systemd user unit, and $tool is not on PATH"
  done
  systemctl --user show-environment >/dev/null 2>&1 \
    || die "no systemd user manager is reachable (systemctl --user failed)"
}

web_start() { # [on|off]
  local highlight
  web_preflight
  if web_running; then
    info "web: already running — $(web_url "")"
    [ -z "${1:-}" ] || [ "$1" = "$(web_highlight_choice "")" ] \
      || warn "highlighting is $(web_highlight_choice ""), not $1; restart to change it (airlock web restart --$([ "$1" = on ] || printf 'no-')highlight)"
    return 0
  fi
  local home dh cgit lighttpd hubs name hub n=0
  local -a binds=()
  home="$(web_home)"
  dh="$(workspaces_home)"
  web_plain_path "$home"
  web_plain_path "$dh"
  cgit="$(web_pkg cgit AIRLOCK_CGIT)" || exit 1
  lighttpd="$(web_pkg lighttpd AIRLOCK_LIGHTTPD)" || exit 1
  [ -x "$cgit/cgit/cgit.cgi" ] || die "no cgit/cgit.cgi in $cgit"
  [ -x "$lighttpd/bin/lighttpd" ] || die "no bin/lighttpd in $lighttpd"
  mkdir -p "$home" "$dh"
  chmod 700 "$home"

  highlight="$(web_highlight_choice "${1:-}")"
  if [ "$highlight" = on ] && [ ! -x "$cgit/lib/cgit/filters/syntax-highlighting.py" ]; then
    die "no lib/cgit/filters/syntax-highlighting.py in $cgit, so no highlighting"
  fi
  hubs="$(web_hubs)"
  web_write_cgitrc "$home" "$hubs" "$cgit" "$highlight"
  printf '%s\n' "$highlight" > "$home/highlight"
  web_write_dark_css "$home"
  web_write_lighttpd "$home" "$cgit"
  printf '%s\n' "$dh" > "$home/workspaces"
  "$lighttpd/bin/lighttpd" -tt -f "$home/lighttpd.conf" >/dev/null \
    || die "lighttpd refused its config ($home/lighttpd.conf)"

  # Each hub is bound back read-only over an empty workspaces directory: a
  # workspace root also holds its hub key and config, and work_dir/, none of
  # which cgit has any business reading. So the hubs it can see are fixed
  # here, and init and rm restart a running service (web_sync).
  while IFS=$'\t' read -r name hub; do
    [ -n "$name" ] || continue
    binds+=(-p "BindReadOnlyPaths=$hub")
    n=$((n + 1))
  done <<< "$hubs"

  systemd-run --user --quiet --collect --unit="$WEB_UNIT" --slice=airlock-web \
    --description="airlock web: the hubs, read-only ($(web_url ""))" \
    -p Documentation=https://github.com/devinrsmith/airlock#browsing-the-hubs \
    -p SyslogIdentifier="$WEB_UNIT" \
    -p NoNewPrivileges=yes -p UMask=0077 \
    -p ProtectSystem=strict -p ProtectHome=tmpfs -p PrivateTmp=yes \
    -p RestrictAddressFamilies="AF_INET AF_INET6 AF_UNIX" \
    -p TemporaryFileSystem="$dh:ro" \
    -p BindReadOnlyPaths="$home" \
    "${binds[@]}" \
    -- "$lighttpd/bin/lighttpd" -D -f "$home/lighttpd.conf" >/dev/null \
    || die "systemd-run failed to start airlock web"

  # A port in use, or an address that is not there, makes lighttpd exit at once.
  sleep "${AIRLOCK_WEB_SETTLE:-1}"
  web_running || die "airlock web did not stay up ($(web_state)); see: journalctl --user -u $WEB_UNIT"
  info "web: started — $(web_url "") ($n workspace(s))"
}

web_stop() {
  web_preflight
  if ! web_running; then
    info "web: not running"
    return 0
  fi
  systemctl --user stop "$WEB_UNIT" || die "could not stop $WEB_UNIT"
  info "web: stopped"
}

web_status() {
  local state
  state="$(web_state)"
  printf 'web: %s' "${state:-unknown}"
  [ "$state" != "active" ] || printf ' — %s' "$(web_url "")"
  printf '\n  state  %s\n' "$(web_home)"
  if [ -f "$(web_home)/cgitrc" ]; then
    printf '  hubs   %s workspace(s) at its last start\n' "$(grep -c '^repo\.url=' "$(web_home)/cgitrc")"
    printf '  syntax highlighting  %s\n' "$(web_highlight_choice "")"
  fi
}

# After a workspace comes or goes: a running service sees only the hubs it was
# started with, so restart it. A failure here is a warning; the workspace
# change it follows has already happened.
web_sync() {
  web_serving || return 0
  ( web_stop >/dev/null && web_start >/dev/null ) \
    || warn "airlock web did not restart; the workspaces it shows are out of date (airlock web restart)"
}

cmd_web() {
  local sub="${1:-status}" highlight=""
  [ $# -eq 0 ] || shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --highlight)    highlight=on ;;
      --no-highlight) highlight=off ;;
      *) die "unexpected argument: $1" ;;
    esac
    shift
  done
  case "$sub" in
    start|restart) ;;
    *) [ -z "$highlight" ] || die "--highlight and --no-highlight are for start and restart" ;;
  esac
  case "$sub" in
    -h|--help|help) web_usage ;;
    start)   web_start "$highlight" ;;
    stop)    web_stop ;;
    restart) web_stop; web_start "$highlight" ;;
    status)  web_status ;;
    *)       web_usage >&2; die "unknown web command: $sub" ;;
  esac
}
