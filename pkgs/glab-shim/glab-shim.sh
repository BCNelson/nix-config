#!/bin/sh
# glab-shim-marker
# glab wrapper: answers single-MR reads from the MR list endpoint so they don't
# make GitLab run a mergeability check (UserMergeToRef on Gitaly). Everything
# else, and anything it doesn't fully understand, goes to the real glab as is.
#   GLAB_SHIM_OFF=1   pass everything through
#   GLAB_SHIM_LOG     log file (default $XDG_STATE_HOME/glab-shim.log)
#   GLAB_SHIM_REAL    path of the real glab (default: next glab on PATH)
#   GLAB_SHIM_JQ      path of jq (default: /usr/bin/jq, then jq on PATH)
#
# Vendored from Redo's glab-shim snippet (UPSTREAM-README.md). Local changes:
# the log lives under XDG state instead of ~/Library/Logs, and the Nix package
# sets GLAB_SHIM_REAL and GLAB_SHIM_JQ to store paths.

resolve() {
  _p=$1
  while [ -L "$_p" ]; do
    _l=$(readlink "$_p")
    case $_l in /*) _p=$_l ;; *) _p=$(dirname "$_p")/$_l ;; esac
  done
  _d=$(cd -P "$(dirname "$_p")" 2>/dev/null && pwd -P) || return 1
  printf '%s/%s\n' "$_d" "$(basename "$_p")"
}

SELF=$(resolve "$0")
is_real() {
  [ -f "$1" ] && [ -x "$1" ] || return 1
  _r=$(resolve "$1") || return 1
  [ "$_r" = "$SELF" ] && return 1
  # Another copy of this shim is not the real glab.
  head -c 4096 "$_r" 2>/dev/null | grep -q 'glab-shim-marker' && return 1
  return 0
}

REAL=
if [ -n "$GLAB_SHIM_REAL" ]; then
  REAL=$GLAB_SHIM_REAL
else
  set -f; _ifs=$IFS; IFS=:
  for _dir in $PATH /opt/homebrew/bin /usr/local/bin; do
    [ -n "$_dir" ] || continue
    if is_real "$_dir/glab"; then REAL=$_dir/glab; break; fi
  done
  IFS=$_ifs; set +f
fi
if [ -z "$REAL" ]; then
  echo "glab-shim: can't find the real glab (brew install glab)" >&2
  exit 127
fi

[ "$GLAB_SHIM_OFF" = 1 ] && exec "$REAL" "$@"

JQ=
for _j in "$GLAB_SHIM_JQ" /usr/bin/jq "$(command -v jq 2>/dev/null)"; do
  [ -n "$_j" ] && [ -x "$_j" ] && { JQ=$_j; break; }
done
[ -n "$JQ" ] || exec "$REAL" "$@"

LOG=${GLAB_SHIM_LOG:-${XDG_STATE_HOME:-$HOME/.local/state}/glab-shim.log}
log() {
  {
    mkdir -p "$(dirname "$LOG")"
    if [ -f "$LOG" ] && [ "$(wc -c <"$LOG")" -gt 1048576 ]; then mv -f "$LOG" "$LOG.1"; fi
    _pc=$(ps -o comm= -p "$PPID" | sed 's/^ *//')
    _pa=$(ps -o args= -p "$PPID" | cut -c1-200)
    # The parent is often a shell (zsh -c); its parent names the poller.
    _gp=$(ps -o ppid= -p "$PPID" | tr -d ' ')
    _ga=$(ps -o args= -p "$_gp" | cut -c1-200)
    printf '%s rewrite=%s ppid=%s parent=%s parent_args=[%s] grandparent_args=[%s] cmd=[glab %s]\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$PPID" "$_pc" "$_pa" "$_ga" "$2" >>"$LOG"
  } 2>/dev/null
  return 0
}

uri() { printf '%s' "$1" | "$JQ" -sRr @uri; }

# The newest pipeline of MR $2 in project $1, as JSON, or null.
pipeline_of() {
  _pl=$("$REAL" api ${HOST:+--hostname} ${HOST:+"$HOST"} "projects/$1/merge_requests/$2/pipelines?per_page=1" 2>/dev/null |
    "$JQ" -c 'if type == "array" then (.[0] // null) else null end' 2>/dev/null)
  printf '%s\n' "${_pl:-null}"
}

with_pipeline() { "$JQ" -c --argjson p "$2" '. + {head_pipeline: $p, pipeline: $p}' <<EOF
$1
EOF
}

# glab mr view <iid|!iid|url|branch> [-R repo] [-F text|json] [--jq expr]
mr_view() {
  shift 2
  ARG= REPO= FMT=text JQX= HOST= PROJ=
  while [ $# -gt 0 ]; do
    case $1 in
      -R|--repo) [ $# -ge 2 ] || return 1; REPO=$2; shift 2 ;;
      --repo=*) REPO=${1#--repo=}; shift ;;
      -R?*) REPO=${1#-R}; shift ;;
      -F|--output) [ $# -ge 2 ] || return 1; FMT=$2; shift 2 ;;
      --output=*) FMT=${1#--output=}; shift ;;
      -F?*) FMT=${1#-F}; shift ;;
      --jq) [ $# -ge 2 ] || return 1; JQX=$2; shift 2 ;;
      --jq=*) JQX=${1#--jq=}; shift ;;
      -*) return 1 ;; # --web, --comments, -s, -p, --resolved, ...: real glab
      *) [ -z "$ARG" ] || return 1; ARG=$1; shift ;;
    esac
  done
  case $FMT in text|json) ;; *) return 1 ;; esac

  # An MR URL names its project (and host) itself.
  case $ARG in
    http://*/-/merge_requests/*|https://*/-/merge_requests/*)
      [ -z "$REPO" ] || return 1
      REPO=${ARG%%/-/merge_requests/*}
      ARG=${ARG##*/-/merge_requests/}; ARG=${ARG%%[/?#]*} ;;
  esac
  ARG=${ARG#!}

  if [ -n "$REPO" ]; then
    _r=$REPO
    case $_r in
      http://*|https://*) _r=${_r#*://}; HOST=${_r%%/*}; _r=${_r#*/} ;;
      ssh://*) _r=${_r#ssh://}; _r=${_r#*@}; HOST=${_r%%/*}; HOST=${HOST%%:*}; _r=${_r#*/} ;;
      *@*:*) _r=${_r#*@}; HOST=${_r%%:*}; _r=${_r#*:} ;;
    esac
    _r=${_r%/}; _r=${_r%.git}
    [ -n "$_r" ] || return 1
    PROJ=$(uri "$_r")
  else
    PROJ=:id
  fi

  case $ARG in
    '') _b=$(git rev-parse --abbrev-ref HEAD 2>/dev/null) || return 1
        [ -n "$_b" ] && [ "$_b" != HEAD ] || return 1
        _q="source_branch=$(uri "$_b")&state=opened" ;;
    *[!0-9]*) _q="source_branch=$(uri "$ARG")&state=opened" ;;
    *) _q="iids[]=$ARG&scope=all&state=all" ;;
  esac

  log mr-view "$ORIG"
  _out=$("$REAL" api ${HOST:+--hostname} ${HOST:+"$HOST"} "projects/$PROJ/merge_requests?$_q") || exit $?
  _mr=$(printf '%s' "$_out" | "$JQ" -c 'if type == "array" then (.[0] // empty) else empty end') || exit 1
  if [ -z "$_mr" ]; then
    case $ARG in
      ''|*[!0-9]*) echo "glab-shim: no open merge request for branch \"${ARG:-$_b}\"" >&2 ;;
      *) echo "glab-shim: merge request !$ARG not found (404)" >&2 ;;
    esac
    exit 1
  fi
  _iid=$(printf '%s' "$_mr" | "$JQ" -r .iid)
  _mr=$(with_pipeline "$_mr" "$(pipeline_of "$PROJ" "$_iid")")

  if [ -n "$JQX" ]; then
    printf '%s\n' "$_mr" | "$JQ" -r "$JQX"
  elif [ "$FMT" = json ]; then
    printf '%s\n' "$_mr" | "$JQ" .
  else
    printf '%s\n' "$_mr" | "$JQ" -r '
      "title:\t\(.title)",
      "state:\t\(.state)\(if .draft then " (draft)" else "" end)",
      "author:\t\(.author.username // "")",
      "branch:\t\(.source_branch) -> \(.target_branch)",
      "merge:\t\(.detailed_merge_status // .merge_status)  conflicts=\(.has_conflicts)  auto_merge=\(.merge_when_pipeline_succeeds)",
      "pipeline:\t\(if .head_pipeline then "#\(.head_pipeline.id) \(.head_pipeline.status) \(.head_pipeline.web_url)" else "none" end)",
      "labels:\t\((.labels // []) | map(if type == "object" then .name else . end) | join(", "))",
      "url:\t\(.web_url)",
      "",
      (.description // "")'
  fi
  exit 0
}

# glab api [--hostname h] [-X GET] [-i] [--output json] projects/<p>/merge_requests/<iid>
api_get_mr() {
  shift
  _path= _inc= HOST=
  while [ $# -gt 0 ]; do
    case $1 in
      -X|--method) [ $# -ge 2 ] || return 1; _m=$2; shift 2
                   [ "$_m" = GET ] || [ "$_m" = get ] || return 1 ;;
      --method=*|-X?*) _m=${1#--method=}; _m=${_m#-X}; shift
                   [ "$_m" = GET ] || [ "$_m" = get ] || return 1 ;;
      --hostname) [ $# -ge 2 ] || return 1; HOST=$2; shift 2 ;;
      --hostname=*) HOST=${1#--hostname=}; shift ;;
      -i|--include) _inc=1; shift ;;
      --output) [ "$2" = json ] || return 1; shift 2 ;;
      --output=json) shift ;;
      -*) return 1 ;; # fields, headers, --paginate, --input, --silent, ...: real glab
      *) [ -z "$_path" ] || return 1; _path=$1; shift ;;
    esac
  done
  _path=${_path#/}; _path=${_path#api/v4/}
  case $_path in projects/*/merge_requests/*) ;; *) return 1 ;; esac
  _p=${_path#projects/}; _p=${_p%%/merge_requests/*}
  _iid=${_path#projects/"$_p"/merge_requests/}
  case $_p in ''|*/*|*'?'*) return 1 ;; esac
  case $_iid in ''|*[!0-9]*) return 1 ;; esac # subpaths and ?query: real glab

  log api-mr "$ORIG"
  _lp="projects/$_p/merge_requests?iids[]=$_iid&scope=all&state=all"
  if [ -n "$_inc" ]; then
    _out=$("$REAL" api --include ${HOST:+--hostname} ${HOST:+"$HOST"} "$_lp")
    _rc=$?
    if [ $_rc -ne 0 ]; then printf '%s\n' "$_out"; exit $_rc; fi
    _hdr=$(printf '%s\n' "$_out" | awk '{ l = $0; sub(/\r$/, "", l); if (l == "") exit; print }')
    _body=$(printf '%s\n' "$_out" | awk 'f { print } !f { l = $0; sub(/\r$/, "", l); if (l == "") f = 1 }')
  else
    _body=$("$REAL" api ${HOST:+--hostname} ${HOST:+"$HOST"} "$_lp") || exit $?
  fi
  _mr=$(printf '%s' "$_body" | "$JQ" -c 'if type == "array" then (.[0] // empty) else empty end') || exit 1
  if [ -z "$_mr" ]; then
    [ -n "$_inc" ] && printf 'HTTP/2.0 404 Not Found\r\nContent-Type: application/json\r\n\r\n'
    printf '{"message":"404 Not found"}'
    [ -n "$_inc" ] && echo
    echo "glab: 404 Not found (HTTP 404)" >&2
    exit 1
  fi
  _mr=$(with_pipeline "$_mr" "$(pipeline_of "$_p" "$_iid")")
  if [ -n "$_inc" ]; then
    # Paging and length headers describe the list, not this answer.
    printf '%s\n' "$_hdr" | awk '{ n = tolower($0); sub(/:.*/, "", n) }
      n !~ /^(content-length|link|x-total|x-total-pages|x-page|x-per-page|x-next-page|x-prev-page)$/'
    printf '\r\n%s\n' "$_mr"
  else
    printf '%s' "$_mr"
  fi
  exit 0
}

ORIG=$*
case $1 in
  mr) case $2 in view|show) mr_view "$@" ;; esac ;;
  api) api_get_mr "$@" ;;
esac
exec "$REAL" "$@"
