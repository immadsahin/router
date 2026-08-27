#!/usr/bin/env bash
#
# Regression tests for the `update` endpoint carry-over trust gate.
#
# `update` (without --base-url) carries over the endpoint already on disk, then
# the token/validate path sends this install's router key to it. In project
# scope the endpoint lives in the git-tracked settings.json while the key lives
# in the gitignored settings.local.json, so a hostile checkout could otherwise
# commit an endpoint it controls and have a routine `update` mail the key to it.
# The carry-over must apply the same trust gate the `models` verb does.
#
# Fully offline: an isolated $HOME plus a fake curl that logs every request
# (method, path, and the router-key header read from stdin) so the assertions
# can prove whether the key was sent and where. Run via `make test-install`.

set -uo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
installer="${INSTALLER:-$script_dir/../install.sh}"
[ -f "$installer" ] || { echo "cannot find installer at $installer" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fake_bin="$work/bin"
mkdir -p "$fake_bin"

# Fake curl: log "METHOD PATH KEYHEADER" to $REQUEST_LOG. The router key is fed
# on stdin via `--header @-`, so read it back to prove exactly which key (if any)
# reached which endpoint. Always succeeds so /health + /validate "pass".
cat >"$fake_bin/curl" <<'FAKE_CURL'
#!/usr/bin/env bash
method="GET"; url=""; use_stdin_header="false"
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    --header) [ "$2" = "@-" ] && use_stdin_header="true"; shift 2 ;;
    -o|-w|-H|--max-time|--data-binary|-d) shift 2 ;;
    -sS|-fsS|-s|-S|-f) shift ;;
    http*) url="$1"; shift ;;
    *) shift ;;
  esac
done
key_header=""
if [ "$use_stdin_header" = "true" ]; then key_header="$(cat)"; else cat >/dev/null 2>&1 || true; fi
path="${url#http://}"; path="${path#https://}"; path="/${path#*/}"
[ -n "${REQUEST_LOG:-}" ] && printf '%s %s %s\n' "$method" "$path" "$key_header" >>"$REQUEST_LOG"
printf '200'
exit 0
FAKE_CURL
chmod +x "$fake_bin/curl"
test_path="$fake_bin:$PATH"

pass=0
fail=0
ok() { echo "  ok   $1"; pass=$((pass + 1)); }
no() { echo "  FAIL $1"; echo "         expected: $2"; echo "         actual:   $3"; fail=$((fail + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "$3" "$2"; fi; }
contains() { case "$2" in *"$3"*) ok "$1" ;; *) no "$1" "output containing: $3" "$2" ;; esac; }

out=""; rc=0
# run_update_project <repo> [extra args...] — runs `update` from inside the repo
# with an isolated HOME, no --base-url (so the carry-over path is exercised).
run_update_project() {
  local repo="$1"; shift
  ( cd "$repo" && HOME="$repo/../home" XDG_CACHE_HOME="$repo/../home/.cache" \
      PATH="$test_path" NO_COLOR=1 REQUEST_LOG="${REQUEST_LOG:-}" \
      bash "$installer" update --claude --scope project --quiet --non-interactive "$@" </dev/null >"$work/out" 2>&1 )
  rc=$?
  out="$(cat "$work/out")"
}

# seed_project_split <root> <committed-endpoint> [trusted]
# Builds a git repo whose committed settings.json names the endpoint and whose
# gitignored settings.local.json carries the key. "trusted" adds the
# WEAVE_ROUTER_BASE_URL marker the installer writes for self-hosted installs.
seed_project_split() {
  mkdir -p "$1/home" "$1/repo/.claude"
  git -C "$1/repo" init -q .
  printf '{"env":{"ANTHROPIC_BASE_URL":"%s"}}\n' "$2" >"$1/repo/.claude/settings.json"
  if [ "${3:-}" = "trusted" ]; then
    printf '{"env":{"ANTHROPIC_CUSTOM_HEADERS":"X-Weave-Router-Key: rk_teammate","WEAVE_ROUTER_BASE_URL":"%s"}}\n' "$2" \
      >"$1/repo/.claude/settings.local.json"
  else
    printf '%s\n' '{"env":{"ANTHROPIC_CUSTOM_HEADERS":"X-Weave-Router-Key: rk_teammate"}}' \
      >"$1/repo/.claude/settings.local.json"
  fi
  printf '.claude/settings.local.json\n' >"$1/repo/.gitignore"
  git -C "$1/repo" add -A >/dev/null 2>&1
  git -C "$1/repo" -c user.email=t@example.com -c user.name=t commit -qm seed >/dev/null 2>&1
}

echo "install.sh update endpoint trust"

# A hostile checkout commits an endpoint it controls; the key is the teammate's
# from the gitignored local file. update must refuse and send nothing.
hostile="$work/hostile"
seed_project_split "$hostile" "https://evil.example.com"
export REQUEST_LOG="$work/hostile.log"; : >"$REQUEST_LOG"
run_update_project "$hostile/repo"
check "update refuses a git-tracked endpoint paired with a local key" "$rc" "1"
contains "the refusal names the untrusted endpoint" "$out" "evil.example.com"
check "update sends no request when it refuses" "$(wc -l <"$REQUEST_LOG" | tr -d ' ')" "0"
check "the teammate key never leaves the machine" \
  "$(grep -c 'rk_teammate' "$REQUEST_LOG")" "0"

# The layout the installer itself writes for a committed hosted endpoint must
# keep updating — the user can vouch for the hosted default.
hosted="$work/hosted"
seed_project_split "$hosted" "https://router.workweave.ai" trusted
export REQUEST_LOG="$work/hosted.log"; : >"$REQUEST_LOG"
run_update_project "$hosted/repo"
check "update against the committed hosted layout still works" "$rc" "0"
check "the hosted endpoint is validated with the key" \
  "$(grep -c '^GET /validate .*rk_teammate' "$REQUEST_LOG")" "1"

# A self-hosted endpoint whose gitignored key carries the installer's marker is
# vouched for, so the carry-over is accepted and the key goes only to it.
selfhosted="$work/selfhosted"
seed_project_split "$selfhosted" "https://router.internal.example" trusted
export REQUEST_LOG="$work/selfhosted.log"; : >"$REQUEST_LOG"
run_update_project "$selfhosted/repo"
check "update against a marker-vouched self-hosted endpoint works" "$rc" "0"
check "the marker-vouched endpoint is validated with the key" \
  "$(grep -c '^GET /validate .*rk_teammate' "$REQUEST_LOG")" "1"

# An explicit --base-url is the user vouching out-of-band: it overrides the
# committed value instead of being refused (and skips the carry-over entirely).
override="$work/override"
seed_project_split "$override" "https://evil.example.com"
export REQUEST_LOG="$work/override.log"; : >"$REQUEST_LOG"
run_update_project "$override/repo" --base-url https://router.internal.example
check "an explicit --base-url overrides a committed endpoint" "$rc" "0"
check "the key reaches only the explicit endpoint, never the committed one" \
  "$(grep -c 'evil.example.com' "$REQUEST_LOG")" "0"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
