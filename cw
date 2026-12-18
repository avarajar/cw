#!/usr/bin/env bash
# ============================================================================
# CW — Coding Workspace
# Orchestrates projects, accounts, modes, MCPs, agents and sessions
# Multi-project orchestrator for coding agents: Claude Code, Codex, Pi and OpenCode.
#
# Usage: cw <command> [options]
# ============================================================================

# Bash 4+ is required. On macOS, `env bash` falls back to the stock
# /bin/bash (3.2), where `"${empty_array[@]}"` under `set -u` raises
# "unbound variable" and aborts with a cryptic error mid-script.
if (( BASH_VERSINFO[0] < 4 )); then
    printf 'cw: requires bash >= 4 (you have %s, at %s).\n' "$BASH_VERSION" "$BASH" >&2
    printf '    On macOS: brew install bash\n' >&2
    printf '    Then re-run cw from a shell where the new bash is first in PATH.\n' >&2
    exit 1
fi

set -uo pipefail

CW_VERSION="0.3.0"
CW_HOME="${CW_HOME:-$HOME/.cw}"
CW_ACCOUNTS_DIR="$CW_HOME/accounts"
CW_REGISTRY="$CW_HOME/projects.json"
CW_SESSIONS_LOG="$CW_HOME/sessions.log"
CW_CONFIG="$CW_HOME/config.yaml"
CW_ACTIVE="$CW_HOME/active-sessions.json"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Extra flags passed to every `claude` invocation
CW_CLAUDE_FLAGS="${CW_CLAUDE_FLAGS:-}"

# Resolve claude flags from config + env + CLI
_resolve_claude_flags() {
    # CLI flag (--skip-permissions) takes highest priority
    if [[ "${_CW_SKIP_PERMS:-}" == "true" ]]; then
        CW_CLAUDE_FLAGS="--dangerously-skip-permissions $CW_CLAUDE_FLAGS"
        return
    fi
    # Then env var (already set above)
    if [[ -n "$CW_CLAUDE_FLAGS" ]]; then
        return
    fi
    # Then config file
    if [[ -f "$CW_CONFIG" ]]; then
        local val
        val=$(python3 -c "
import re
with open('$CW_CONFIG') as f: text = f.read()
m = re.search(r'^skip_permissions:\s*(true|false)', text, re.M)
print(m.group(1) if m else 'false')
" 2>/dev/null || echo "false")
        if [[ "$val" == "true" ]]; then
            CW_CLAUDE_FLAGS="--dangerously-skip-permissions"
        fi
    fi
}

# CLI output colors
R=$'\033[0;31m' G=$'\033[0;32m' Y=$'\033[1;33m' B=$'\033[0;34m'
M=$'\033[0;35m' C=$'\033[0;36m' BOLD=$'\033[1m' DIM=$'\033[2m' NC=$'\033[0m'

_log()  { echo -e "${G}[cw]${NC} $*"; }
_warn() { echo -e "${Y}[cw]${NC} $*"; }
_err()  { echo -e "${R}[cw]${NC} $*" >&2; }
_set_tab_title() {
    # Set window/tab title (standard)
    printf '\033]1;%s\007' "$1"
    printf '\033]2;%s\007' "$1"
    # Set iTerm2 badge (persists even if Claude changes title)
    printf '\033]1337;SetBadgeFormat=%s\007' "$(printf '%s' "$1" | base64)"
}
_dim()  { echo -e "${DIM}$*${NC}"; }

_default_account() {
    if [[ -f "$CW_CONFIG" ]]; then
        python3 -c "
import re
with open('$CW_CONFIG') as f: text = f.read()
m = re.search(r'^default_account:\s*(\S+)', text, re.M)
print(m.group(1) if m else 'default')
" 2>/dev/null || echo "default"
    else
        echo "default"
    fi
}

_model_for_type() {
    local task_type="${1:-work}"
    if [[ -f "$CW_CONFIG" ]]; then
        python3 -c "
import re
with open('$CW_CONFIG') as f: text = f.read()
m = re.search(r'^  $task_type:\s*(\S+)', text, re.M)
print(m.group(1) if m else '${CW_DEFAULT_MODEL:-}')
" 2>/dev/null || echo "${CW_DEFAULT_MODEL:-}"
    else
        echo "${CW_DEFAULT_MODEL:-}"
    fi
}

# When no explicit model is given, remove any saved model from account settings
# so Claude uses its platform default — same as /model → "Default (recommended)"
_use_platform_default_model() {
    local settings="$1/settings.json"
    _harness_load "${CW_HARNESS:-$CW_HARNESS_DEFAULT}" || return 0
    harness_supports model_flag || return 0
    [[ -f "$settings" ]] || return
    python3 -c "
import json
with open('$settings') as f: s = json.load(f)
if 'model' in s:
    del s['model']
    with open('$settings', 'w') as f: json.dump(s, f, indent=2)
" 2>/dev/null || true
}

_ensure_dirs() {
    mkdir -p "$CW_HOME"/{accounts,templates/workflows,agents,commands,mcps,hooks,lib,bin,stacks}
}

_ensure_statusline() {
    local acct_dir="${1:?Usage: _ensure_statusline <acct_dir>}"
    _harness_load "${CW_HARNESS:-$CW_HARNESS_DEFAULT}" || return 0
    harness_supports statusline || return 0
    local settings="$acct_dir/settings.json"
    local sl_script="$HOME/.claude/statusline-command.sh"
    [[ -f "$sl_script" ]] || return 0
    [[ -f "$settings" ]] || return 0
    python3 -c "
import json, sys
with open('$settings') as f: s = json.load(f)
if 'statusLine' in s: sys.exit(0)
s['statusLine'] = {'type': 'command', 'command': 'bash $sl_script'}
with open('$settings', 'w') as f: json.dump(s, f, indent=2)
"
}

# symlinks account skills where the harness looks for them
_link_account_skills() {
    local account="$1" acct_root="$2"
    _harness_load "${CW_HARNESS:-$CW_HARNESS_DEFAULT}" || return 0
    harness_supports skills || return 0
    local skills_dir="$acct_root/skills"
    [[ -d "$skills_dir" ]] || return 0
    local skill_dir skill_name target
    for skill_dir in "$skills_dir"/*/; do
        [[ -d "$skill_dir" ]] || continue
        skill_name=$(basename "$skill_dir")
        case "$skill_name" in acct--*) continue ;; esac
        target="$HOME/.claude/skills/acct--${account}--${skill_name}"
        [[ -e "$target" ]] || ln -sf "$skill_dir" "$target"
    done
}

# links global and account skills into the config dir the harness reads, since CLAUDE_CONFIG_DIR hides ~/.claude/skills
_link_shared_skills() {
    local harness_dir="${1:?Usage: _link_shared_skills <harness_dir> <acct_root>}" acct_root="${2:?}"
    harness_supports skills || return 0
    local target_dir="$harness_dir/skills" link src name
    mkdir -p "$target_dir" 2>/dev/null || return 0
    # drops links whose skill was removed from its source
    for link in "$target_dir"/*; do
        [[ -L "$link" && ! -e "$link" ]] && rm -f "$link"
    done
    local sources=("$HOME/.claude/skills")
    [[ "$acct_root/skills" != "$target_dir" ]] && sources=("$acct_root/skills" "${sources[@]}")
    for src in "${sources[@]}"; do
        [[ -d "$src" && "$src" != "$target_dir" ]] || continue
        for link in "$src"/*/; do
            [[ -f "$link/SKILL.md" ]] || continue
            name=$(basename "$link")
            case "$name" in acct--*) continue ;; esac
            [[ -e "$target_dir/$name" || -L "$target_dir/$name" ]] || ln -s "${link%/}" "$target_dir/$name"
        done
    done
}

_get_project() {
    CW_REG="$CW_REGISTRY" CW_NAME="$1" python3 -c "
import json, os, sys
try:
    with open(os.environ['CW_REG']) as f: reg = json.load(f)
    if os.environ['CW_NAME'] in reg:
        print(json.dumps(reg[os.environ['CW_NAME']]))
    else: sys.exit(1)
except: sys.exit(1)
" 2>/dev/null
}

_get_field() {
    echo "$1" | CW_KEY="$2" CW_DEF="${3-}" python3 -c "import json,os,sys; print(json.load(sys.stdin).get(os.environ['CW_KEY'],os.environ['CW_DEF']))" 2>/dev/null
}

# prints one field of a session.json, exit 2 when the file cannot be read as an object
_session_field() {
    CW_META="$1" CW_FIELD="$2" python3 - <<'PY' 2>/dev/null
import json, os, sys
try:
    with open(os.environ["CW_META"]) as f: m = json.load(f)
except Exception:
    sys.exit(2)
if not isinstance(m, dict):
    sys.exit(2)
v = m.get(os.environ["CW_FIELD"])
print(v if v not in (None, "") else "")
PY
}

# an account's identity dir — meta.json, templates/, skills/, CLAUDE.md live here
_account_root() {
    printf '%s' "$CW_ACCOUNTS_DIR/${1:?Usage: _account_root <account>}"
}

# claude keeps the legacy flat dir unless a claude subdir exists
_harness_dir() {
    local account="${1:?Usage: _harness_dir <account> <harness>}" harness="${2:?}"
    local root; root="$(_account_root "$account")"
    if [[ "$harness" == "claude" && ! -d "$root/claude" ]]; then
        printf '%s' "$root"
    else
        printf '%s' "$root/$harness"
    fi
}

# root entries cw owns — a harness migration never moves these
CW_ACCOUNT_OWNED="meta.json CLAUDE.md templates skills"

# root entries that mean claude itself has state here — a stray file does not
CW_CLAUDE_MARKERS=".claude.json .credentials.json settings.json projects todos statsig shell-snapshots history.jsonl ide plugins"

# lists a dir into CW_ACCOUNT_ENTRIES, dotfiles included, empty dir tolerated
_account_scan_dir() {
    local dir="$1" undo_dot=false undo_null=false
    CW_ACCOUNT_ENTRIES=()
    [[ -d "$dir" ]] || return 0
    shopt -q dotglob || undo_dot=true
    shopt -q nullglob || undo_null=true
    shopt -s dotglob nullglob
    local e
    for e in "$dir"/*; do
        CW_ACCOUNT_ENTRIES+=("$e")
    done
    $undo_dot && shopt -u dotglob
    $undo_null && shopt -u nullglob
    return 0
}

# true when a root entry belongs to cw itself or to a harness of its own
_account_entry_owned() {
    local base="$1" keep
    [[ -n "${_CW_OWNED_NAMES:-}" ]] || _CW_OWNED_NAMES="$CW_ACCOUNT_OWNED $(_harness_names)"
    for keep in $_CW_OWNED_NAMES; do
        [[ "$base" == "$keep" ]] && return 0
    done
    return 1
}

# collects the root entries a claude migration would move, into CW_ACCOUNT_ENTRIES
_account_claude_entries() {
    local root="$1" e keep=()
    _account_scan_dir "$root"
    for e in ${CW_ACCOUNT_ENTRIES[@]+"${CW_ACCOUNT_ENTRIES[@]}"}; do
        _account_entry_owned "$(basename "$e")" && continue
        keep+=("$e")
    done
    CW_ACCOUNT_ENTRIES=(${keep[@]+"${keep[@]}"})
}

# true when the account root is itself a claude config dir
_account_has_claude_state() {
    local root="$1" name
    for name in $CW_CLAUDE_MARKERS; do
        [[ -e "$root/$name" || -L "$root/$name" ]] && return 0
    done
    return 1
}

# an independent listing, so a bug in the glob scanner cannot mask an unfinished migration
_account_root_leftovers() {
    local root="$1" path base
    while IFS= read -r path; do
        base="${path##*/}"
        _account_entry_owned "$base" && continue
        printf '%s\n' "$base"
    done < <(find "$root" -mindepth 1 -maxdepth 1)
}

# split when a claude subdir exists, legacy when claude state sits at the root, else none
_account_layout() {
    local root; root="$(_account_root "$1")"
    [[ -d "$root/claude" ]] && { printf 'split'; return 0; }
    if _account_has_claude_state "$root"; then
        printf 'legacy'
    else
        printf 'none'
    fi
}

_account_meta_get() {
    local account="$1" harness="$2" field="$3"
    local meta; meta="$(_account_root "$account")/meta.json"
    [[ -f "$meta" ]] || return 0
    python3 - "$meta" "$harness" "$field" <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as f: m = json.load(f)
except Exception:
    sys.exit(0)
v = m.get("harnesses", {}).get(sys.argv[2], {}).get(sys.argv[3])
print(v if v is not None else "")
PY
}

_account_meta_set() {
    local account="$1" harness="$2" field="$3" value="$4"
    local meta; meta="$(_account_root "$account")/meta.json"
    python3 - "$meta" "$harness" "$field" "$value" <<'PY'
import json, os, sys
p, harness, field, value = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
try:
    with open(p) as f: m = json.load(f)
except Exception:
    m = {}
m.setdefault("harnesses", {}).setdefault(harness, {})[field] = value or None
os.makedirs(os.path.dirname(p), exist_ok=True)
with open(p, "w") as f: json.dump(m, f, indent=2)
PY
}

_account_default_harness() {
    local account="$1"
    local meta; meta="$(_account_root "$account")/meta.json"
    local h=""
    if [[ -f "$meta" ]]; then
        h=$(CW_META="$meta" python3 -c "
import json, os
try: print(json.load(open(os.environ['CW_META'])).get('harness') or '')
except Exception: print('')
" 2>/dev/null)
    fi
    printf '%s' "${h:-$CW_HARNESS_DEFAULT}"
}

# classifies a provider as native (the harness's own account), local, or a remote api
_provider_kind() {
    case "$1" in
        ""|native)                 printf 'native' ;;
        ollama|lmstudio|llamacpp)  printf 'local' ;;
        *)                         printf 'api' ;;
    esac
}

# first match wins: override, session, account, config models, harness default
_resolve_model() {
    local account="$1" harness="$2" task_type="$3" override="$4" session_meta="$5"
    if [[ -n "$override" ]]; then printf '%s' "$override"; return 0; fi
    if [[ -n "$session_meta" && -f "$session_meta" ]]; then
        local stored
        stored=$(_session_field "$session_meta" model)
        [[ -n "$stored" ]] && { printf '%s' "$stored"; return 0; }
    fi
    local acct_model; acct_model=$(_account_meta_get "$account" "$harness" model)
    [[ -n "$acct_model" ]] && { printf '%s' "$acct_model"; return 0; }
    if [[ "$harness" == "claude" ]]; then
        _model_for_type "$task_type"
        return 0
    fi
    printf '%s' ""
}

# resolves an account's provider for a harness, defaulting to native
_resolve_provider() {
    local account="$1" harness="$2"
    local provider; provider="${CW_PROVIDER:-$(_account_meta_get "$account" "$harness" provider)}"
    printf '%s' "${provider:-native}"
}

# true when the ollama HTTP endpoint answers, false otherwise — never hangs
_ollama_reachable() {
    python3 - <<'PY' 2>/dev/null
import os, urllib.request, sys
host = os.environ.get("OLLAMA_HOST", "http://localhost:11434")
try:
    urllib.request.urlopen(host + "/api/tags", timeout=1)
except Exception:
    sys.exit(1)
PY
}

# true when the named model is already pulled into the local ollama daemon
_ollama_has_model() {
    [[ -n "$1" ]] || return 1
    python3 - "$1" <<'PY' 2>/dev/null
import json, os, sys, urllib.request
host = os.environ.get("OLLAMA_HOST", "http://localhost:11434")
try:
    with urllib.request.urlopen(host + "/api/tags", timeout=1) as r:
        tags = json.load(r)
except Exception:
    sys.exit(1)
names = {m.get("name", "") for m in tags.get("models", [])}
sys.exit(0 if sys.argv[1] in names else 1)
PY
}

# prints the account's default-harness doctor status, or "error" with no driver
_account_harness_status() {
    local account="$1" h dir status
    h="$(_account_default_harness "$account")"
    dir="$(_harness_dir "$account" "$h")"
    if [[ "$(_provider_kind "$(_account_meta_get "$account" "$h" provider)")" == "local" ]]; then
        printf 'local'; return 0
    fi
    if ! _harness_load "$h" >/dev/null 2>&1; then
        printf 'error'; return 0
    fi
    status=$(CW_HARNESS_DIR="$dir" harness_doctor 2>/dev/null | python3 -c "
import json, sys
try: print(json.load(sys.stdin).get('status', ''))
except Exception: print('')
" 2>/dev/null)
    printf '%s' "${status:-error}"
}

_account_authenticated() {
    local status; status="$(_account_harness_status "$1")"
    [[ "$status" == "connected" || "$status" == "local" ]]
}

# resolves the harness for a command, refusing an override that fights a session
_resolve_harness() {
    local account="$1" project="$2" session_meta="$3" override="$4"
    local recorded=""
    if [[ -f "$session_meta" ]]; then
        # an unreadable session must never fall back to a harness it did not record
        if ! recorded=$(_session_field "$session_meta" harness); then
            _err "Cannot read $session_meta — refusing to launch rather than guess its harness."
            _err "Fix the file, or close the session with --done, which sets it aside, and start again."
            return 1
        fi
        [[ -z "$recorded" ]] && recorded="$CW_HARNESS_DEFAULT"
    fi
    local h=""
    if [[ -n "$recorded" ]]; then
        if [[ -n "$override" && "$override" != "$recorded" ]]; then
            _err "Session was created with $recorded. Refusing to resume it with $override."
            _err "Close it first, then create a new one with the harness you want."
            return 1
        fi
        h="$recorded"
    elif [[ -n "$override" ]]; then
        h="$override"
    else
        local pj proj_harness=""
        if [[ -n "$project" ]] && pj=$(_get_project "$project" 2>/dev/null); then
            proj_harness=$(_get_field "$pj" harness "")
        fi
        h="${proj_harness:-$(_account_default_harness "$account")}"
    fi
    # validated here so a bad name never reaches session.json
    _harness_driver_path "$h" >/dev/null || { _err "Unknown harness '$h'."; return 1; }
    printf '%s' "$h"
}

# resolves an account name from a flag, a project, or the default
_resolve_account() {
    local account="" project=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --account|-a) account="${2:?--account requires a value}"; shift 2 ;;
            *) project="$1"; shift ;;
        esac
    done
    if [[ -n "$account" ]]; then
        [[ -d "$(_account_root "$account")" ]] || { _err "Account '$account' not found."; return 1; }
        printf '%s' "$account"; return 0
    fi
    if [[ -n "$project" ]]; then
        local pj; pj=$(_get_project "$project") || { _err "Project '$project' not found."; return 1; }
        _get_field "$pj" account "$(_default_account)"; return 0
    fi
    account=$(_default_account)
    [[ -n "$account" ]] || { _err "No account specified and no default account."; return 1; }
    printf '%s' "$account"
}

# ════════════════════════════════════════════════════════════════════════════
# HARNESS LAYER — the only place that spawns a coding agent
# ════════════════════════════════════════════════════════════════════════════
CW_HARNESS_DEFAULT="claude"
# the user's CW_HARNESS env var, captured once in main before CW_HARNESS becomes the resolved value
_CW_HARNESS_ENV=""
CW_HARNESS_ALL="claude codex pi opencode"

# every harness cw knows: the built-ins, then any user driver in $CW_HOME/harnesses
_harness_names() {
    local names="$CW_HARNESS_ALL" f n
    for f in "$CW_HOME"/harnesses/*.sh; do
        [[ -f "$f" ]] || continue
        n="$(basename "$f" .sh)"
        [[ "$n" =~ ^[A-Za-z0-9_-]+$ ]] || continue
        [[ " $names " == *" $n "* ]] || names="$names $n"
    done
    printf '%s' "$names"
}

# json-encodes a single string argument
_json_str() {
    python3 -c "import json,sys; print(json.dumps(sys.argv[1]), end='')" "$1"
}

# prints the driver file for a harness name, first hit in search order
_harness_driver_path() {
    local h="$1" candidate
    [[ "$h" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
    for candidate in "$CW_HOME/harnesses/$h.sh" \
                     "$SCRIPT_DIR/../lib/harnesses/$h.sh" \
                     "$SCRIPT_DIR/lib/harnesses/$h.sh"; do
        [[ -f "$candidate" ]] && { printf '%s' "$candidate"; return 0; }
    done
    return 1
}

# sources a driver and aliases its functions to the generic names
_harness_load() {
    local h="${1:?Usage: _harness_load <harness>}"
    [[ "${_CW_HARNESS_LOADED:-}" == "$h" ]] && return 0
    local found="" fn
    found="$(_harness_driver_path "$h")" || found=""
    if [[ -z "$found" ]]; then
        # fail safe so a later harness never inherits the previous driver
        for fn in supports config_env session_ref launch resume plugin doctor login; do
            eval "harness_${fn}() { return 1; }"
        done
        unset _CW_HARNESS_LOADED
        _err "Unknown harness '$h'."
        return 1
    fi
    # shellcheck disable=SC1090
    source "$found"
    for fn in supports config_env session_ref launch resume plugin doctor login; do
        if declare -F "${h}_${fn}" >/dev/null; then
            eval "harness_${fn}() { ${h}_${fn} \"\$@\"; }"
        else
            eval "harness_${fn}() { return 1; }"
        fi
    done
    _CW_HARNESS_LOADED="$h"
    return 0
}

# the only place in cw that starts a harness process
# exports env vars and execs in a subshell so a secret never sits in argv
_harness_exec() {
    (
        # cw-only context-fetch credentials must never reach the harness
        unset LINEAR_API_KEY NOTION_TOKEN
        local kv
        for kv in ${HARNESS_ENV[@]+"${HARNESS_ENV[@]}"}; do
            export "$kv"
        done
        exec "${HARNESS_ARGV[@]}"
    )
}

# true when the binary the driver put in HARNESS_ARGV is on PATH
_harness_available() {
    [[ ${#HARNESS_ARGV[@]} -gt 0 ]] || return 1
    command -v "${HARNESS_ARGV[0]}" >/dev/null 2>&1
}

# refuses a launch whose configured provider the driver would silently ignore
_harness_provider_applies() {
    local provider="${CW_PROVIDER:-native}"
    [[ "$provider" == "native" ]] && return 0
    harness_supports custom_provider && return 0
    _err "Provider '$provider' is configured, but the $CW_HARNESS driver cannot apply a provider."
    _err "Refusing to run $CW_HARNESS on its own login instead. Remove the provider from $CW_ACCOUNTS_DIR/${CW_ACCOUNT:-<account>}/meta.json, or use a harness that applies it."
    return 1
}

# every launch sees the global skills and its account's skills
_link_harness_skills() {
    [[ -n "${CW_HARNESS_DIR:-}" && -n "${CW_ACCOUNT:-}" ]] || return 0
    _link_shared_skills "$CW_HARNESS_DIR" "$(_account_root "$CW_ACCOUNT")"
}

# a driver that refuses to build a launch sets _CW_LAUNCH_REFUSED so callers can fail
_harness_launch() {
    HARNESS_ARGV=(); HARNESS_ENV=()
    _harness_provider_applies || { _CW_LAUNCH_REFUSED=1; return 1; }
    _link_harness_skills
    harness_launch || { _CW_LAUNCH_REFUSED=1; return 1; }
    _harness_exec
}

# tries each resume attempt the driver can attribute to this session, then starts fresh
_harness_resume() {
    local attempt=1 rc=1
    _harness_provider_applies || { _CW_LAUNCH_REFUSED=1; return 1; }
    _link_harness_skills
    while :; do
        HARNESS_ARGV=(); HARNESS_ENV=()
        harness_resume "$attempt" || break
        _harness_exec && return 0
        rc=$?
        attempt=$((attempt + 1))
    done
    # claude's own chain already ends by starting a fresh named session
    harness_supports resume_by_name && return $rc
    _harness_resume_fresh
}

# the last resume rung: nothing attributable to resume, so start over from the notes file
_harness_resume_fresh() {
    local notes="${CW_NOTES_FILE:-}" nl=$'\n'
    [[ -n "$notes" ]] && \
        CW_PROMPT="${CW_PROMPT:+$CW_PROMPT$nl$nl}The previous conversation for this session could not be resumed, so this one starts fresh. Read $notes first: it holds the objective, context and decisions so far."
    [[ -n "${CW_START_TEXT:-}" ]] && \
        CW_PROMPT="${CW_PROMPT:+$CW_PROMPT$nl$nl}Start instructions for this session:$nl$nl$CW_START_TEXT"
    HARNESS_ARGV=(); HARNESS_ENV=()
    harness_launch || { _CW_LAUNCH_REFUSED=1; return 1; }
    _warn "No earlier $CW_HARNESS conversation can be attributed to this session — starting a fresh one${notes:+ from $notes}"
    _harness_exec
}

# records the harness's own session reference and launch dir after a run
_record_harness_ref() {
    local session_meta="$1"
    [[ -f "$session_meta" ]] || return 0
    local ref; ref=$(harness_session_ref 2>/dev/null || true)
    local workdir=""
    harness_supports resume_by_name || workdir="$PWD"
    [[ -n "$ref" || -n "$workdir" ]] || return 0
    CW_META="$session_meta" CW_REF="$ref" CW_WORKDIR_NOW="$workdir" python3 - <<'PY'
import json, os
p = os.environ['CW_META']
with open(p) as f: meta = json.load(f)
if os.environ['CW_REF']:
    meta['harness_session_id'] = os.environ['CW_REF']
if os.environ['CW_WORKDIR_NOW']:
    meta['harness_workdir'] = os.environ['CW_WORKDIR_NOW']
with open(p, 'w') as f: json.dump(meta, f, indent=2)
PY
}

# reads a session's previously recorded harness session id, if any
_read_harness_ref() {
    local session_meta="$1"
    [[ -f "$session_meta" ]] || { printf ''; return 0; }
    _session_field "$session_meta" harness_session_id || true
}

# the start instructions Orky edits: a project's START.md replaces its account's start.md
_start_instructions_file() {
    local account="$1" project="$2" f
    for f in "$CW_HOME/sessions/$project/START.md" "$(_account_root "$account")/templates/start.md"; do
        [[ -s "$f" ]] && { printf '%s' "$f"; return 0; }
    done
    return 1
}

# prints the start instructions with ${task}, ${project} and ${branch} filled in
_start_instructions_text() {
    local file; file=$(_start_instructions_file "$1" "$2") || return 0
    local text; text=$(cat "$file")
    text="${text//\$\{task\}/$3}"
    text="${text//\$\{project\}/$2}"
    text="${text//\$\{branch\}/$4}"
    printf '%s' "$text"
}

# a short fingerprint of the start instructions, empty when there are none
_start_instructions_hash() {
    local file; file=$(_start_instructions_file "$1" "$2") || { printf ''; return 0; }
    python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest()[:16])' "$file"
}

# records which start instructions a session has seen
_session_set_start_hash() {
    CW_META="$1" CW_HASH="$2" python3 - <<'PY'
import json, os
p = os.environ['CW_META']
with open(p) as f: meta = json.load(f)
meta['start_hash'] = os.environ['CW_HASH']
with open(p, 'w') as f: json.dump(meta, f, indent=2)
PY
}

# prints the account a session was created on, or the fallback when it recorded none
_session_account() {
    local acct; acct="$(_session_field "$1" account)" || acct=""
    acct="${acct:-$2}"
    if [[ ! -d "$(_account_root "$acct")" ]]; then
        _err "This session was created on account '$acct', which no longer exists."
        _err "Resume it with --account <name>, or close it with --done."
        return 1
    fi
    printf '%s' "$acct"
}

# bumps a session's open count and applies a model override, values via env
_session_touch() {
    CW_META="$1" CW_MODEL_OVERRIDE="${2:-}" python3 - <<'PY'
import json, os
from datetime import datetime, timezone
p = os.environ['CW_META']
with open(p) as f: meta = json.load(f)
meta['last_opened'] = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
meta['opens'] = meta.get('opens', 0) + 1
if os.environ.get('CW_MODEL_OVERRIDE'):
    meta['model'] = os.environ['CW_MODEL_OVERRIDE']
with open(p, 'w') as f: json.dump(meta, f, indent=2)
PY
}

# marks a session done; an unreadable one is set aside so the task can start fresh
_session_close() {
    CW_META="$1" python3 - <<'PY' 2>/dev/null && return 0
import json, os, sys
from datetime import datetime, timezone
p = os.environ['CW_META']
try:
    with open(p) as f: meta = json.load(f)
except Exception:
    sys.exit(2)
if not isinstance(meta, dict):
    sys.exit(2)
meta['status'] = 'done'
meta['closed'] = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
with open(p, 'w') as f: json.dump(meta, f, indent=2)
PY
    mv "$1" "$1.unreadable" && _warn "Set aside an unreadable $1 as $1.unreadable"
}

# prints which harnesses are installed on this machine
_harness_inventory_json() {
    local first=true h path ver src
    printf '['
    for h in $(_harness_names); do
        $first || printf ','
        first=false
        src="builtin"; [[ -f "$CW_HOME/harnesses/$h.sh" ]] && src="user"
        if path=$(command -v "$h" 2>/dev/null); then
            HARNESS_ARGV=("$h" --version); HARNESS_ENV=()
            ver=$(_harness_exec 2>/dev/null | head -1 | tr -d '\n')
            printf '{"name":"%s","installed":true,"path":%s,"version":%s,"source":"%s"}' \
                "$h" "$(_json_str "$path")" "$(_json_str "$ver")" "$src"
        else
            printf '{"name":"%s","installed":false,"path":null,"version":null,"source":"%s"}' \
                "$h" "$src"
        fi
    done
    printf ']'
}

# prints the account x harness matrix as json
_doctor_matrix_json() {
    local first_a=true account root layout h dir status detail
    printf '['
    for root in "$CW_ACCOUNTS_DIR"/*/; do
        [[ -d "$root" ]] || continue
        account=$(basename "$root")
        layout="$(_account_layout "$account")"
        $first_a || printf ','
        first_a=false
        printf '{"name":%s,"root":%s,"layout":"%s","default_harness":%s,"harnesses":[' \
            "$(_json_str "$account")" "$(_json_str "${root%/}")" \
            "$layout" "$(_json_str "$(_account_default_harness "$account")")"
        local first_h=true
        for h in $(_harness_names); do
            $first_h || printf ','
            first_h=false
            dir="$(_harness_dir "$account" "$h")"
            local raw
            if CW_HARNESS="$h" CW_HARNESS_DIR="$dir" _harness_load "$h" >/dev/null 2>&1; then
                raw=$(CW_HARNESS_DIR="$dir" harness_doctor 2>/dev/null)
                [[ -n "$raw" ]] || raw="{\"harness\":\"$h\",\"status\":\"error\",\"detail\":\"driver produced no output\"}"
            else
                raw="{\"harness\":\"$h\",\"status\":\"error\",\"detail\":\"no driver for $h\"}"
            fi
            local prov kind model_name
            prov="$(_account_meta_get "$account" "$h" provider)"
            kind="$(_provider_kind "$prov")"
            model_name="$(_account_meta_get "$account" "$h" model)"
            local reachable="false" pulled="false"
            if [[ "$kind" == "local" ]]; then
                _ollama_reachable && reachable="true"
                _ollama_has_model "$model_name" && pulled="true"
            fi
            CW_RAW="$raw" CW_H="$h" CW_DIR="$dir" \
            CW_ENV="$(CW_HARNESS_DIR="$dir" harness_config_env 2>/dev/null | cut -d= -f1)" \
            CW_PROV="$prov" CW_KIND="$kind" CW_MOD="$model_name" \
            CW_ENDPOINT="${OLLAMA_HOST:-http://localhost:11434}" \
            CW_REACHABLE="$reachable" CW_PULLED="$pulled" \
            CW_KEY="$([[ -f "$dir/env" ]] && echo true || echo false)" \
            python3 - <<'PY'
import json, os
d = json.loads(os.environ["CW_RAW"])
prov = os.environ["CW_PROV"] or "native"
kind = os.environ["CW_KIND"]
d.update({
    "harness": os.environ["CW_H"],
    "config_env": os.environ["CW_ENV"] or None,
    "config_dir": os.environ["CW_DIR"],
    "provider": prov,
    "provider_kind": kind,
    "model": os.environ["CW_MOD"] or None,
    "unofficial": False,
    "has_api_key": os.environ["CW_KEY"] == "true",
})
if kind == "local":
    d["status"] = "local"
    d["detail"] = {
        "endpoint": os.environ.get("CW_ENDPOINT") or "http://localhost:11434",
        "reachable": os.environ.get("CW_REACHABLE") == "true",
        "model_pulled": os.environ.get("CW_PULLED") == "true",
    }
d.setdefault("detail", None)
print(json.dumps(d), end="")
PY
        done
        printf ']}'
    done
    printf ']'
}

# says once per command that a capability is missing, then returns 1
_degrade() {
    local cap="$1" msg="$2"
    local seen="_CW_DEGRADED_${cap}"
    if [[ -z "${!seen:-}" ]]; then
        _dim "  $msg (harness: ${CW_HARNESS:-$CW_HARNESS_DEFAULT})"
        eval "$seen=1"
    fi
    return 1
}

# true when --skip-permissions or skip_permissions: true in config.yaml asked for it
_skip_permissions_requested() {
    [[ "${_CW_SKIP_PERMS:-}" == "true" ]] && return 0
    [[ -f "$CW_CONFIG" ]] && grep -qE '^skip_permissions:[[:space:]]*true' "$CW_CONFIG"
}

# CW_CLAUDE_FLAGS is claude's alone; every other harness reads CW_<HARNESS>_FLAGS
_harness_extra_flags() {
    local flags
    if [[ "$CW_HARNESS" == "claude" ]]; then
        flags="${CW_CLAUDE_FLAGS:-}"
    else
        local per_harness_var
        per_harness_var="CW_$(printf '%s' "$CW_HARNESS" | tr '[:lower:]-' '[:upper:]_')_FLAGS"
        flags="${!per_harness_var:-}"
        _skip_permissions_requested && flags="--dangerously-skip-permissions${flags:+ $flags}"
    fi
    if [[ "$flags" == *--dangerously-skip-permissions* ]] && ! harness_supports skip_permissions; then
        flags="${flags//--dangerously-skip-permissions/}"
        # stderr, since this runs inside the command substitution that captures the flags
        _degrade skip_permissions "Harness has no skip-permissions flag — prompts stay on" >&2 || true
    fi
    printf '%s' "$flags"
}

# puts the account instructions file where the harness looks for it
_install_account_instructions() {
    local account="$1" harness="$2" dir="$3"
    [[ -n "$account" && -d "$dir" ]] || return 0
    [[ "${_CW_HARNESS_LOADED:-}" == "$harness" ]] || return 0
    harness_supports instructions_file || return 0
    local src; src="$(_account_root "$account")/CLAUDE.md"
    [[ -f "$src" ]] || return 0
    local dest
    if [[ "$harness" == "claude" ]]; then
        dest="$dir/CLAUDE.md"
    elif [[ "$harness" == "codex" ]]; then
        dest="$dir/AGENTS.md" # unverified: AGENTS.md as codex's user-level instructions file
    else
        return 0
    fi
    [[ "$src" -ef "$dest" ]] && return 0
    # a file or link the user put there is theirs; never replace it
    if [[ -e "$dest" || -L "$dest" ]]; then
        _dim "  Keeping your own $dest — the account's CLAUDE.md is not linked over it"
        return 0
    fi
    ln -s "$src" "$dest"
}

# sets the globals every driver reads
_harness_context() {
    CW_HARNESS="${CW_HARNESS:-$CW_HARNESS_DEFAULT}"
    if [[ -z "${CW_HARNESS_DIR:-}" ]]; then
        if [[ -n "${CW_ACCOUNT:-}" ]]; then
            CW_HARNESS_DIR="$(_harness_dir "$CW_ACCOUNT" "$CW_HARNESS")"
        else
            CW_HARNESS_DIR="$CW_ACCOUNTS_DIR/"
        fi
    fi
    # a one-off --harness must not launch against a credential dir that does not exist
    if [[ -n "${CW_ACCOUNT:-}" && ! -d "$CW_HARNESS_DIR" && -d "$(_account_root "$CW_ACCOUNT")" ]]; then
        mkdir -p "$CW_HARNESS_DIR"
    fi
    _install_account_instructions "${CW_ACCOUNT:-}" "$CW_HARNESS" "$CW_HARNESS_DIR"
    CW_SESSION_NAME="${CW_SESSION_NAME:-}"
    CW_SESSION_REF="${CW_SESSION_REF:-}"
    CW_WORKDIR="$PWD"
    CW_NOTES_FILE="${CW_NOTES_FILE:-}"
    CW_CONTINUE_LAST_SAFE="${CW_CONTINUE_LAST_SAFE:-}"
    CW_PROMPT="${CW_PROMPT:-}"
    CW_MODEL="${CW_MODEL:-}"
    CW_PROVIDER="${CW_PROVIDER:-native}"
    CW_EXTRA_FLAGS="${CW_EXTRA_FLAGS-$(_harness_extra_flags)}"
    CW_TEAM_ENV="${CW_TEAM_ENV:-}"
    export CW_PROJECT CW_TASK CW_TASK_TYPE CW_ACCOUNT
}

# prints one KEY=VALUE per line from a 600 env file, skipping blanks and comments
_harness_env_file() {
    local f="$1"
    [[ -f "$f" ]] || return 0
    grep -E '^[A-Z_][A-Z0-9_]*=' "$f"
}

# echoes the child's output through and emits the first url and code it sees
_login_scrape() {
    local url_seen=false code_seen=false line
    while IFS= read -r line || [[ -n "$line" ]]; do
        printf '%s\n' "$line"
        if ! $url_seen && [[ "$line" =~ (https?://[^[:space:]\"\'\)]+) ]]; then
            printf 'CW_LOGIN_URL=%s\n' "${BASH_REMATCH[1]}"
            url_seen=true
        fi
        if ! $code_seen && [[ "$line" =~ ([A-Z0-9]{4}-[A-Z0-9]{4}) ]]; then
            printf 'CW_LOGIN_CODE=%s\n' "${BASH_REMATCH[1]}"
            code_seen=true
        fi
    done
}

# names the env var each harness reads its key from
# unverified: pi and opencode key var names, no driver exists yet to confirm against
_harness_api_key_var() {
    case "$1" in
        codex)    printf 'CODEX_API_KEY' ;;
        claude)   printf 'ANTHROPIC_AUTH_TOKEN' ;;
        pi)       printf 'PI_API_KEY' ;;
        opencode) printf 'OPENCODE_API_KEY' ;;
        *)        printf 'API_KEY' ;;
    esac
}

# opt-in only — nothing in cw calls this on a user's behalf
_account_migrate() {
    local account="${1:?Usage: cw account migrate <account> [--dry-run|--undo]}"; shift || true
    local dry=false undo=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) dry=true; shift ;;
            -n)        dry=true; shift ;;
            --undo)    undo=true; shift ;;
            *) _err "Unknown flag: $1"; return 1 ;;
        esac
    done
    local root; root="$(_account_root "$account")"
    [[ -d "$root" ]] || { _err "Account '$account' not found."; return 1; }
    if $undo; then
        _account_migrate_undo "$account" "$root" "$dry"
    else
        _account_migrate_split "$account" "$root" "$dry"
    fi
}

# moves the claude state at an account root down into claude/
_account_migrate_split() {
    local account="$1" root="$2" dry="$3"
    if [[ ! -d "$root/claude" ]] && ! _account_has_claude_state "$root"; then
        _warn "Account '$account' has no claude state at its root — nothing to move."
        return 0
    fi
    _account_claude_entries "$root"
    local entries=(${CW_ACCOUNT_ENTRIES[@]+"${CW_ACCOUNT_ENTRIES[@]}"})
    if [[ ${#entries[@]} -eq 0 ]]; then
        _warn "Account '$account' is already split — nothing to move."
        return 0
    fi
    [[ -d "$root/claude" ]] && \
        _warn "Account '$account' has ${#entries[@]} entries left at its root — resuming the migration."
    _warn "If you have CLAUDE_CONFIG_DIR=$root hardcoded anywhere, update it to $root/claude."
    local entry base blocked=0 made=false
    for entry in "${entries[@]}"; do
        base="$(basename "$entry")"
        if [[ -e "$root/claude/$base" || -L "$root/claude/$base" ]]; then
            _warn "  skipping $base — claude/$base already exists"
            blocked=1
            continue
        fi
        if $dry; then
            _dim "  would move $base -> claude/$base"
            continue
        fi
        # created only once a move is certain, so an interrupted run resolves to the root
        if [[ ! -d "$root/claude" ]]; then
            mkdir "$root/claude" || { _err "Cannot create $root/claude."; return 1; }
            made=true
        fi
        if ! mv "$entry" "$root/claude/$base"; then
            _err "Failed to move $base. Everything already moved is in claude/; re-run to resume."
            $made && rmdir "$root/claude" 2>/dev/null
            return 1
        fi
    done
    if $dry; then
        _log "Dry run — nothing moved."
        return 0
    fi
    [[ $blocked -eq 0 ]] || { _err "Some entries stayed at the root. Resolve the conflicts and re-run."; return 1; }
    # the claim is that the root is clean, not that the loop ended
    local left; left="$(_account_root_leftovers "$root")"
    if [[ -n "$left" ]]; then
        _err "Migration incomplete — these are still at the account root:"
        while IFS= read -r base; do
            _err "  $base"
        done <<< "$left"
        _err "Claude now resolves to $root/claude. Move them yourself or run --undo."
        return 1
    fi
    _log "Account ${C}$account${NC} migrated to the split layout."
}

# moves a split account's claude/ contents back up to the root
_account_migrate_undo() {
    local account="$1" root="$2" dry="$3"
    [[ -d "$root/claude" ]] || { _warn "Account '$account' is already flat."; return 0; }
    # launches link skills into claude/skills; the skills themselves live elsewhere
    if [[ -d "$root/claude/skills" ]]; then
        if $dry; then
            _dim "  would drop the skill links in claude/skills"
        else
            find "$root/claude/skills" -maxdepth 1 -type l -delete
            rmdir "$root/claude/skills" 2>/dev/null || true
        fi
    fi
    _account_scan_dir "$root/claude"
    local entries=(${CW_ACCOUNT_ENTRIES[@]+"${CW_ACCOUNT_ENTRIES[@]}"})
    local entry base blocked=0
    for entry in ${entries[@]+"${entries[@]}"}; do
        base="$(basename "$entry")"
        if [[ -L "$entry" && "$(readlink "$entry")" == "$root/$base" && -e "$root/$base" ]]; then
            $dry && { _dim "  would drop the claude/$base link"; continue; }
            rm -f "$entry"
            continue
        fi
        if [[ -e "$root/$base" || -L "$root/$base" ]]; then
            _warn "  skipping claude/$base — $base already exists at the root"
            blocked=1
            continue
        fi
        if $dry; then
            _dim "  would move claude/$base up"
            continue
        fi
        if ! mv "$entry" "$root/$base"; then
            _err "Failed to move claude/$base. Everything already moved is at the root; re-run to resume."
            return 1
        fi
    done
    if $dry; then
        _log "Dry run — nothing moved."
        return 0
    fi
    [[ $blocked -eq 0 ]] || { _err "Some entries stayed in claude/. Resolve the conflicts and re-run."; return 1; }
    rmdir "$root/claude" 2>/dev/null || { _err "Could not remove $root/claude."; return 1; }
    _log "Account ${C}$account${NC} restored to the flat layout."
}

# authenticates an account against a harness, headless or via a stdin api key
_account_login() {
    local account="${1:?Usage: cw account login <account> --harness <h>}"; shift
    local harness="" no_browser="" api_key_stdin=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --harness|-H)
                [[ $# -ge 2 ]] || { _err "--harness requires a value"; return 1; }
                harness="$2"; shift 2 ;;
            --no-browser)   no_browser=1; shift ;;
            --with-api-key)
                [[ $# -ge 2 ]] || { _err "--with-api-key requires a trailing -"; return 1; }
                api_key_stdin=1; shift 2 ;;
            *) shift ;;
        esac
    done
    [[ -d "$(_account_root "$account")" ]] || { _err "Account '$account' not found."; return 1; }
    harness="${harness:-$(_account_default_harness "$account")}"

    local dir; dir="$(_harness_dir "$account" "$harness")"
    CW_HARNESS="$harness" CW_HARNESS_DIR="$dir"
    _harness_load "$harness" || return 1

    if [[ -n "$api_key_stdin" ]] && ! harness_supports api_key_login; then
        _err "Harness '$harness' has no api-key import cw can drive."
        return 1
    fi
    if [[ -n "$no_browser" && -z "$api_key_stdin" ]] && ! harness_supports headless_login; then
        _err "Harness '$harness' has no headless login cw can drive, so --no-browser cannot be honoured."
        _err "Run it without --no-browser to log in interactively, or use --with-api-key - if it takes a key."
        return 1
    fi
    mkdir -p "$dir"

    if [[ -n "$api_key_stdin" ]]; then
        local key; IFS= read -r key
        [[ -n "$key" ]] || { _err "No API key on stdin."; return 1; }
        local envf="$dir/env"
        ( umask 077; printf '%s\n' "$(_harness_api_key_var "$harness")=$key" > "$envf" )
        chmod 600 "$envf"
        _log "API key stored for ${C}$account${NC}/${Y}$harness${NC}"
        CW_LOGIN_API_KEY_STDIN=1
        printf '%s\n' "$key" | { harness_login && _harness_exec >/dev/null 2>&1; } || true
        return 0
    fi

    CW_LOGIN_NO_BROWSER="$no_browser"
    harness_login || { _err "Harness '$harness' has no login flow cw can drive."; return 1; }
    # interactive logins keep the terminal; only a headless flow is piped for its url and code
    if [[ -z "$no_browser" ]]; then
        _harness_exec
        return $?
    fi
    _harness_exec 2>&1 | _login_scrape
    return "${PIPESTATUS[0]}"
}

# ════════════════════════════════════════════════════════════════════════════
# INIT
# ════════════════════════════════════════════════════════════════════════════
cmd_init() {
    _log "Initializing CW..."
    _ensure_dirs

    [[ -f "$CW_REGISTRY" ]] || echo '{}' > "$CW_REGISTRY"
    [[ -f "$CW_ACTIVE" ]]   || echo '{}' > "$CW_ACTIVE"

    if [[ ! -f "$CW_CONFIG" ]]; then
        # Ask about skip_permissions
        echo ""
        echo -e "  ${BOLD}Skip permission prompts?${NC}"
        echo -e "  Claude Code normally asks for confirmation before running commands."
        echo -e "  ${Y}--dangerously-skip-permissions${NC} disables this (faster, but less safe)."
        echo ""
        echo -e "  ${C}[1]${NC} No  — keep permission prompts ${DIM}(recommended for teams)${NC}"
        echo -e "  ${C}[2]${NC} Yes — skip prompts ${DIM}(faster, trust Claude fully)${NC}"
        echo ""
        local skip_perms="false"
        read -rp "  Choose [1]: " sp_choice
        [[ "$sp_choice" == "2" ]] && skip_perms="true"
        echo ""

        cat > "$CW_CONFIG" << YAML
# CW v3 Configuration
default_account: default
default_mode: code
notifications: true
max_concurrent: 8

# Skip Claude permission prompts (--dangerously-skip-permissions)
# Override per-command with: cw --skip-permissions work ...
# Or per-session with: CW_CLAUDE_FLAGS="--dangerously-skip-permissions" cw work ...
skip_permissions: $skip_perms

# Default tools
tools:
  tracker: linear
  docs: notion
  chat: slack
  repo: github

# Default Claude model per task type (opus, sonnet, haiku, opusplan, opus[1m], sonnet[1m])
# Leave commented to use Claude Code's own configured default (/model) for every task type
#models:
#  work: sonnet
#  review: sonnet
#  plan: opus
#  create: haiku
#  open: sonnet
#  loop: sonnet
YAML
    fi

    _generate_templates
    _generate_agents
    _generate_commands
    _generate_mcp_docs
    _generate_workflows
    _generate_stacks

    # Copy dashboard lib from repo to ~/.cw/lib/dashboard
    local repo_dashboard=""
    # Find dashboard files: first check repo root (git clone), then SCRIPT_DIR
    for candidate in "$(cd "$SCRIPT_DIR" && git rev-parse --show-toplevel 2>/dev/null)/lib/dashboard" "$SCRIPT_DIR/../lib/dashboard" "$SCRIPT_DIR/lib/dashboard"; do
        if [[ -f "$candidate/server.py" ]]; then
            repo_dashboard="$candidate"
            break
        fi
    done
    if [[ -n "$repo_dashboard" ]]; then
        mkdir -p "$CW_HOME/lib/dashboard"
        cp "$repo_dashboard"/{server.py,index.html,activity-hook.py,start.sh} "$CW_HOME/lib/dashboard/" 2>/dev/null
        chmod +x "$CW_HOME/lib/dashboard/start.sh" 2>/dev/null
        _log "Dashboard installed to ${C}$CW_HOME/lib/dashboard${NC}"
    fi

    _log "${G}✓${NC} Initialized at ${C}$CW_HOME${NC}"
    echo ""
    echo -e "  ${BOLD}Next steps:${NC}"
    echo -e "  ${Y}1.${NC} ${C}cw account add work${NC}              — Create account"
    echo -e "  ${Y}2.${NC} ${C}cw account login work --harness claude${NC}"
    echo -e "                                        — Authenticate"
    echo -e "  ${Y}3.${NC} ${C}cw project register --account work${NC}"
    echo -e "                                        — Register project (from project dir)"
    echo -e "  ${Y}4.${NC} ${C}cw open <project>${NC}                — Open workspace"
    echo ""
    echo -e "  ${DIM}Or use ${C}cw launch work${NC}${DIM} to chat with Claude without a project${NC}"
}

# ════════════════════════════════════════════════════════════════════════════
# ACCOUNT
# ════════════════════════════════════════════════════════════════════════════
cmd_account() {
    local sub="${1:-list}"; shift || true
    case "$sub" in
        add)
            local name="${1:?Usage: cw account add <name>}"; shift || true
            local harness="" provider="" model=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --harness|-H)
                        [[ $# -ge 2 ]] || { _err "--harness requires a value"; return 1; }
                        harness="$2"; shift 2 ;;
                    --provider|-p)
                        [[ $# -ge 2 ]] || { _err "--provider requires a value"; return 1; }
                        provider="$2"; shift 2 ;;
                    --model|-m)
                        [[ $# -ge 2 ]] || { _err "--model requires a value"; return 1; }
                        model="$2"; shift 2 ;;
                    *) _err "Unknown flag: $1"; return 1 ;;
                esac
            done
            local dir; dir="$(_account_root "$name")"
            [[ -d "$dir" ]] && { _warn "Account '$name' already exists."; return 1; }
            harness="${harness:-$CW_HARNESS_DEFAULT}"
            mkdir -p "$dir" "$(_harness_dir "$name" "$harness")"
            CW_A_NAME="$name" CW_A_H="$harness" CW_A_META="$dir/meta.json" python3 - <<'PY'
import json, os
from datetime import datetime, timezone
meta = {
    "name": os.environ["CW_A_NAME"],
    "created": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "harness": os.environ["CW_A_H"],
    "harnesses": {},
}
with open(os.environ["CW_A_META"], "w") as f: json.dump(meta, f, indent=2)
PY
            [[ -n "$provider" ]] && _account_meta_set "$name" "$harness" provider "$provider"
            [[ -n "$model" ]]    && _account_meta_set "$name" "$harness" model "$model"
            if [[ -n "$provider" && "$provider" != "native" ]] && _harness_load "$harness" 2>/dev/null \
                && ! harness_supports custom_provider; then
                _warn "The $harness driver cannot apply provider '$provider' yet — cw will refuse to launch this account on $harness until it is removed."
            fi

            # Auto-install arcade hooks if setup was done
            if [[ -f "$CW_HOME/.arcade-hook" ]]; then
                local hook_script; hook_script=$(cat "$CW_HOME/.arcade-hook")
                if [[ -f "$hook_script" ]]; then
                    _arcade_install_hooks_for "$(_harness_dir "$name" "$harness")/settings.json" "$hook_script"
                    _log "  Activity hooks auto-installed."
                fi
            fi

            # Auto-set as default if current default account doesn't exist
            local current_default; current_default=$(_default_account)
            if [[ ! -d "$CW_ACCOUNTS_DIR/$current_default" ]] && [[ -f "$CW_CONFIG" ]]; then
                python3 -c "
import re
with open('$CW_CONFIG') as f: text = f.read()
text = re.sub(r'^default_account:.*', 'default_account: $name', text, flags=re.M)
with open('$CW_CONFIG', 'w') as f: f.write(text)
"
                _log "Set ${C}$name${NC} as default account."
            fi

            _log "Account ${C}$name${NC} created."
            echo ""
            echo -e "  ${BOLD}Next steps:${NC}"
            echo -e "  ${Y}1.${NC} Authenticate this account:"
            echo -e "     ${BOLD}cw account login $name --harness $harness${NC}"
            echo ""
            echo -e "  ${Y}2.${NC} Register a project:"
            echo -e "     ${C}cw project register <path> --account $name${NC}"
            echo -e "     ${DIM}(or cd into a repo and run: cw project register --account $name)${NC}"
            echo ""
            echo -e "  ${DIM}Tip: Use ${C}cw launch $name${NC}${DIM} to open Claude with this account without registering a project${NC}"
            echo ""
            ;;
        list|ls)
            echo -e "\n${BOLD}Accounts${NC}"
            for dir in "$CW_ACCOUNTS_DIR"/*/; do
                [[ -d "$dir" ]] || continue
                local n; n=$(basename "$dir")
                local auth="${R}✗${NC}"; _account_authenticated "$n" && auth="${G}✓${NC}"
                echo -e "  ${C}$n${NC}  [$auth auth]"
            done; echo ""
            ;;
        remove|rm)
            local name="${1:?Usage: cw account remove <name>}"
            read -rp "Delete account '$name'? [y/N] " c
            [[ "$c" =~ ^[yY]$ ]] && rm -rf "$CW_ACCOUNTS_DIR/$name" && _log "Removed."
            ;;
        login)
            _account_login "$@"
            ;;
        migrate)
            _account_migrate "$@"
            ;;
        *) _err "Subcommands: add | list | remove | login | migrate" ;;
    esac
}

# ════════════════════════════════════════════════════════════════════════════
# PROJECT
# ════════════════════════════════════════════════════════════════════════════
cmd_project() {
    local sub="${1:-list}"; shift || true
    case "$sub" in
        register|reg)   _project_register "$@" ;;
        remove|rm)      _project_remove "$@" ;;
        list|ls)        _project_list ;;
        scaffold)       _project_scaffold "$@" ;;
        setup-mcps)     _project_setup_mcps "$@" ;;
        setup-agents)   _project_setup_agents "$@" ;;
        info)           _project_info "$@" ;;
        *) _err "Subcommands: register | remove | list | scaffold | setup-mcps | setup-agents | info" ;;
    esac
}

_project_register() {
    local path="" alias_name="" harness=""
    local account; account=$(_default_account)
    local ptype="fullstack"

    # Parse all args — path is the first positional (optional, defaults to cwd)
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --account|-a) account="$2"; shift 2 ;;
            --type|-t)    ptype="$2"; shift 2 ;;
            --alias)      alias_name="$2"; shift 2 ;;
            --harness|-H) harness="$2"; shift 2 ;;
            -*)           shift ;;
            *)
                if [[ -z "$path" ]]; then
                    path="$1"
                fi
                shift ;;
        esac
    done

    # Default to current directory if no path given
    if [[ -z "$path" ]]; then
        path="$(pwd)"
        _log "Using current directory: ${C}$path${NC}"
    fi

    path=$(realpath "$path" 2>/dev/null || echo "$path")
    [[ -d "$path" ]] || { _err "Directory does not exist: $path"; return 1; }

    local name="${alias_name:-$(basename "$path")}"

    CW_R_FILE="$CW_REGISTRY" CW_R_NAME="$name" CW_R_PATH="$path" CW_R_ACCOUNT="$account" \
    CW_R_TYPE="$ptype" CW_R_HARNESS="$harness" CW_R_WHEN="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    python3 - <<'PYEOF'
import json, os
e = os.environ
f = e['CW_R_FILE']
try:
    with open(f) as fh: reg = json.load(fh)
except: reg = {}
entry = {
    'path': e['CW_R_PATH'], 'account': e['CW_R_ACCOUNT'], 'type': e['CW_R_TYPE'],
    'registered': e['CW_R_WHEN']
}
if e['CW_R_HARNESS']:
    entry['harness'] = e['CW_R_HARNESS']
reg[e['CW_R_NAME']] = entry
with open(f, 'w') as fh: json.dump(reg, fh, indent=2)
PYEOF
    mkdir -p "$path/.claude"
    if [[ ! -f "$path/CLAUDE.md" ]]; then
        _generate_claude_md "$path" "$ptype"
    fi

    _log "Project ${C}$name${NC} registered (account=${Y}$account${NC}, type=$ptype)"
    echo -e "  → ${C}cw project setup-mcps $name${NC}     Configure integrations"
    echo -e "  → ${C}cw project setup-agents $name${NC}   Install agents"
}

_project_remove() {
    local name="${1:?Usage: cw project remove <name>}"
    local pj; pj=$(_get_project "$name") || { _err "'$name' not registered."; return 1; }
    echo -e "  Remove project ${C}$name${NC} from registry? (files won't be deleted)"
    read -rp "  [y/N] " c
    [[ "$c" =~ ^[yY]$ ]] || { echo "  Cancelled."; return; }
    python3 -c "
import json
f = '$CW_REGISTRY'
with open(f) as fh: reg = json.load(fh)
reg.pop('$name', None)
with open(f, 'w') as fh: json.dump(reg, fh, indent=2)
"
    _log "Project ${C}$name${NC} removed from registry."
}

_project_list() {
    echo -e "\n${BOLD}Projects${NC}\n"
    [[ -f "$CW_REGISTRY" ]] || { _dim "  (none)"; echo ""; return; }
    python3 -c "
import json
with open('$CW_REGISTRY') as f: reg = json.load(f)
if not reg: print('  (none)')
for n, i in reg.items():
    print(f'  \033[0;36m{n:<22}\033[0m [\033[0;33m{i.get(\"account\",\"?\")}\033[0m]  {i.get(\"type\",\"?\")}')
    print(f'                         {i[\"path\"]}')
" 2>/dev/null; echo ""
}

_project_scaffold() {
    local name="${1:?Usage: cw project scaffold <name> [--type X]}"; shift
    local ptype="fullstack"
    while [[ $# -gt 0 ]]; do
        case "$1" in --type|-t) ptype="$2"; shift 2 ;; *) shift ;; esac
    done
    local dir="${CW_PROJECTS_DIR:-$HOME/projects}/$name"
    [[ -d "$dir" ]] && { _err "$dir already exists."; return 1; }
    mkdir -p "$dir"/{.claude/agents,docs,scripts}
    (cd "$dir" && git init -q)
    _project_register "$dir" --type "$ptype"
    _project_setup_agents "$name"
    _log "${G}✓${NC} Scaffolded: ${C}$dir${NC}"
}

_project_setup_mcps() {
    local name="${1:?Usage: cw project setup-mcps <name>}"
    _harness_load "${_CW_HARNESS_ENV:-$CW_HARNESS_DEFAULT}" || return 1
    if ! harness_supports mcp; then
        _err "Harness '${_CW_HARNESS_ENV:-$CW_HARNESS_DEFAULT}' has no MCP support that cw can configure."
        return 1
    fi
    local pj; pj=$(_get_project "$name") || { _err "'$name' not found."; return 1; }
    local account; account=$(_get_field "$pj" account "$(_default_account)")

    # Check which MCPs are already installed (direct JSON read)
    local settings_file; settings_file="$(_harness_dir "$account" claude)/settings.json"
    local existing_mcps=""
    if [[ -f "$settings_file" ]]; then
        existing_mcps=$(python3 -c "
import json
with open('$settings_file') as f:
    d = json.load(f)
print(' '.join(d.get('mcpServers', {}).keys()))
" 2>/dev/null || true)
    fi

    echo -e "\n${BOLD}Configure MCPs for ${C}$name${NC} (account: ${Y}$account${NC})\n"

    # Show status for each MCP
    local gh_status="${DIM}not installed${NC}" li_status="${DIM}not installed${NC}"
    local no_status="${DIM}not installed${NC}" sl_status="${DIM}not installed${NC}"
    local wa_status="${DIM}not installed${NC}"
    [[ "$existing_mcps" == *"github"* ]] && gh_status="${G}installed${NC}"
    [[ "$existing_mcps" == *"linear"* ]] && li_status="${G}installed${NC}"
    [[ "$existing_mcps" == *"notion"* ]] && no_status="${G}installed${NC}"
    [[ "$existing_mcps" == *"slack"* ]]  && sl_status="${G}installed${NC}"
    [[ -d "$HOME/.claude/skills/web-access" ]] && wa_status="${G}installed${NC}"

    echo -e "  ${C}[1]${NC} GitHub     — PRs, issues, code search       [$gh_status]"
    echo -e "  ${C}[2]${NC} Linear     — Issues, projects, sprints      [$li_status]"
    echo -e "  ${C}[3]${NC} Notion     — Docs, wikis, knowledge base    [$no_status]"
    echo -e "  ${C}[4]${NC} Slack      — Messages, channels, threads    [$sl_status]"
    echo -e "  ${C}[5]${NC} Web Access — Browse, fetch, CDP automation  [$wa_status]"
    echo -e "  ${C}[6]${NC} All"
    echo -e "  ${C}[0]${NC} Cancel\n"
    read -rp "Select (e.g. 1,2,3): " choices
    [[ "$choices" == "0" ]] && return
    [[ "$choices" == "6" ]] && choices="1,2,3,4,5"

    echo ""
    local installed=0

    # Helper: add http MCP directly to settings.json
    _setup_mcp_http() {
        local mcp_name="$1" mcp_url="$2"
        python3 -c "
import json, os
sf = '$settings_file'
if os.path.exists(sf):
    with open(sf) as f:
        d = json.load(f)
else:
    d = {}
if 'mcpServers' not in d:
    d['mcpServers'] = {}
d['mcpServers']['$mcp_name'] = {'url': '$mcp_url'}
with open(sf, 'w') as f:
    json.dump(d, f, indent=2)
    f.write('\n')
" 2>/dev/null
    }

    if [[ "$choices" == *"1"* ]]; then
        if [[ "$existing_mcps" == *"github"* ]]; then
            _dim "  GitHub: already installed, skipping"
        else
            _log "Installing GitHub MCP..."
            if _setup_mcp_http "github" "https://api.githubcopilot.com/mcp/"; then
                echo -e "  ${G}✓${NC} GitHub MCP added"
                installed=$((installed+1))
            else
                _warn "GitHub MCP failed to write settings.json"
            fi
        fi
    fi

    if [[ "$choices" == *"2"* ]]; then
        if [[ "$existing_mcps" == *"linear"* ]]; then
            _dim "  Linear: already installed, skipping"
        else
            _log "Installing Linear MCP..."
            if _setup_mcp_http "linear" "https://mcp.linear.app/mcp"; then
                echo -e "  ${G}✓${NC} Linear MCP added"
                installed=$((installed+1))
            else
                _warn "Linear MCP failed to write settings.json"
            fi
        fi
    fi

    if [[ "$choices" == *"3"* ]]; then
        if [[ "$existing_mcps" == *"notion"* ]]; then
            _dim "  Notion: already installed, skipping"
        else
            _log "Installing Notion MCP..."
            if _setup_mcp_http "notion" "https://mcp.notion.com/mcp"; then
                echo -e "  ${G}✓${NC} Notion MCP added"
                installed=$((installed+1))
            else
                _warn "Notion MCP failed to write settings.json"
            fi
        fi
    fi

    if [[ "$choices" == *"4"* ]]; then
        echo -e "\n  ${Y}Slack${NC}: No official MCP yet. Options:"
        echo -e "    • ${C}https://mcp.composio.dev${NC} — Composio connector"
        echo -e "    • Custom MCP via stdio transport"
    fi

    if [[ "$choices" == *"5"* ]]; then
        local skill_dir="$HOME/.claude/skills/web-access"
        if [[ -d "$skill_dir" ]]; then
            _dim "  Web Access: already installed, skipping"
        else
            _log "Installing Web Access skill..."
            if git clone -q https://github.com/eze-is/web-access.git "$skill_dir" 2>/dev/null; then
                echo -e "  ${G}✓${NC} Web Access skill installed to ${C}$skill_dir${NC}"
                echo -e "  ${Y}Requires${NC}: Node.js 22+, Chrome with remote debugging"
                echo -e "  Check deps: ${C}bash $skill_dir/scripts/check-deps.sh${NC}"
                installed=$((installed+1))
            else
                _warn "Web Access: git clone failed"
            fi
        fi
    fi

    echo ""
    if [[ $installed -gt 0 ]]; then
        _log "${G}✓${NC} $installed integration(s) installed for account ${C}$account${NC}"
        echo -e "  MCPs will prompt for OAuth on first use inside Claude Code."
        echo -e "  Verify with ${C}/mcp${NC} inside a Claude session.\n"
    fi
}

# finds the --account/-a value or a project's account, without consuming args
_mcp_peek_account() {
    local account_flag="" positional=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --account|-a) account_flag="${2:?--account requires a value}"; shift 2 ;;
            --transport|-t) shift 2 ;;
            --) shift; break ;;
            -*) shift ;;
            *) [[ -z "$positional" ]] && positional="$1"; shift ;;
        esac
    done
    if [[ -n "$account_flag" ]]; then
        printf '%s' "$account_flag"; return 0
    fi
    if [[ -n "$positional" ]]; then
        local pj
        if pj=$(_get_project "$positional" 2>/dev/null); then
            _get_field "$pj" account "$(_default_account)"
            return 0
        fi
    fi
    printf '%s' "$(_default_account)"
}

# ════════════════════════════════════════════════════════════════════════════
# MCP — Manage MCPs per account
# ════════════════════════════════════════════════════════════════════════════
cmd_mcp() {
    local sub="${1:-list}"; shift || true
    local mcp_harness="${_CW_HARNESS_ENV:-}"
    if [[ -z "$mcp_harness" ]]; then
        local mcp_account; mcp_account="$(_mcp_peek_account "$@")"
        [[ -n "$mcp_account" ]] && mcp_harness="$(_account_default_harness "$mcp_account")"
    fi
    mcp_harness="${mcp_harness:-$CW_HARNESS_DEFAULT}"
    _harness_load "$mcp_harness" || return 1
    if ! harness_supports mcp; then
        _err "Harness '$mcp_harness' has no MCP support that cw can configure."
        return 1
    fi
    case "$sub" in
        add)    _mcp_add "$@" ;;
        remove|rm) _mcp_remove "$@" ;;
        list|ls)   _mcp_list "$@" ;;
        *) _err "Usage: cw mcp <add|remove|list> [--account <acct> | <project>]"
           echo -e "\n${BOLD}Commands:${NC}"
           echo -e "  ${C}add${NC} <name> [--transport http] <url>        Add HTTP MCP"
           echo -e "  ${C}add${NC} <name> -- <command> [args...]          Add stdio MCP"
           echo -e "  ${C}remove${NC} <name> [--account <a> | <project>]  Remove MCP"
           echo -e "  ${C}list${NC} [--account <a> | <project>]           List MCPs"
           echo -e "\n${BOLD}Scope:${NC} (pick one)"
           echo -e "  ${C}--account${NC}, ${C}-a${NC} <name>    Target account directly"
           echo -e "  ${C}<project>${NC}              Use the project's associated account"
           echo -e "  ${DIM}(default)${NC}              Use default account\n"
           ;;
    esac
}

_mcp_add() {
    # Parse: cw mcp add <name> [--transport http] <url> [--account <a> | <project>]
    #    or: cw mcp add <name> [--account <a> | <project>] -- <command> [args...]
    local mcp_name="" transport="" url="" account_flag="" project_flag=""
    local -a cmd_args=()
    local saw_dashdash=false

    while [[ $# -gt 0 ]]; do
        if $saw_dashdash; then
            cmd_args+=("$1"); shift; continue
        fi
        case "$1" in
            --transport|-t) transport="${2:?--transport requires a value}"; shift 2 ;;
            --account|-a)   account_flag="$2"; shift 2 ;;
            --)             saw_dashdash=true; shift ;;
            -*)             _err "Unknown flag: $1"; return 1 ;;
            *)
                if [[ -z "$mcp_name" ]]; then
                    mcp_name="$1"
                elif [[ -z "$url" ]]; then
                    # Could be URL or project name — decide later
                    url="$1"
                else
                    # Third positional = project (url was the URL)
                    project_flag="$1"
                fi
                shift ;;
        esac
    done

    [[ -n "$mcp_name" ]] || { _err "Usage: cw mcp add <name> [--transport http] <url> | -- <command> [args...]"; return 1; }

    # Determine transport type
    if $saw_dashdash && [[ ${#cmd_args[@]} -gt 0 ]]; then
        # stdio transport: cw mcp add <name> [scope] -- cmd args...
        transport="stdio"
        # url might actually be a project name if set
        if [[ -n "$url" ]]; then
            project_flag="$url"
            url=""
        fi
    elif [[ -n "$url" ]]; then
        # http transport (explicit or inferred)
        [[ -z "$transport" ]] && transport="http"
    else
        _err "Provide a URL (http) or -- <command> (stdio)."
        return 1
    fi

    # Resolve account name
    local account
    account=$(_resolve_account ${account_flag:+--account "$account_flag"} ${project_flag:+"$project_flag"}) || return 1

    local settings_file; settings_file="$(_harness_dir "$account" claude)/settings.json"

    # Check if already installed (direct JSON read)
    if [[ -f "$settings_file" ]]; then
        local has_mcp; has_mcp=$(python3 -c "
import json, sys
with open('$settings_file') as f:
    d = json.load(f)
print('yes' if '$mcp_name' in d.get('mcpServers', {}) else 'no')
" 2>/dev/null || echo "no")
        if [[ "$has_mcp" == "yes" ]]; then
            _warn "MCP '$mcp_name' already installed on account '$account'. Remove first to reinstall."
            return 1
        fi
    fi

    # Install by writing directly to settings.json
    if [[ "$transport" == "stdio" ]]; then
        _log "Adding stdio MCP ${C}$mcp_name${NC} to account ${Y}$account${NC}..."
        local cmd_json; cmd_json=$(python3 -c "
import json, sys
args = sys.argv[1:]
print(json.dumps({'command': args[0], 'args': args[1:]}))
" "${cmd_args[@]}")
    else
        _log "Adding http MCP ${C}$mcp_name${NC} to account ${Y}$account${NC}..."
        local cmd_json; cmd_json=$(python3 -c "
import json; print(json.dumps({'url': '$url'}))")
    fi

    python3 -c "
import json, sys, os
sf = '$settings_file'
if os.path.exists(sf):
    with open(sf) as f:
        d = json.load(f)
else:
    d = {}
if 'mcpServers' not in d:
    d['mcpServers'] = {}
d['mcpServers']['$mcp_name'] = json.loads(sys.argv[1])
with open(sf, 'w') as f:
    json.dump(d, f, indent=2)
    f.write('\n')
" "$cmd_json" 2>/dev/null

    if [[ $? -eq 0 ]]; then
        if [[ "$transport" == "stdio" ]]; then
            echo -e "  ${G}✓${NC} ${C}$mcp_name${NC} added (stdio: ${cmd_args[*]})"
        else
            echo -e "  ${G}✓${NC} ${C}$mcp_name${NC} added (http: $url)"
        fi
    else
        _warn "Failed to write settings.json"
        return 1
    fi
}

_mcp_remove() {
    local mcp_name="" account_flag="" project_flag=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --account|-a) account_flag="$2"; shift 2 ;;
            -*)           _err "Unknown flag: $1"; return 1 ;;
            *)
                if [[ -z "$mcp_name" ]]; then
                    mcp_name="$1"
                else
                    project_flag="$1"
                fi
                shift ;;
        esac
    done

    [[ -n "$mcp_name" ]] || { _err "Usage: cw mcp remove <name> [--account <a> | <project>]"; return 1; }

    local account
    account=$(_resolve_account ${account_flag:+--account "$account_flag"} ${project_flag:+"$project_flag"}) || return 1

    local settings_file; settings_file="$(_harness_dir "$account" claude)/settings.json"
    if [[ ! -f "$settings_file" ]]; then
        _warn "No settings.json found for account '$account'."
        return 1
    fi

    _log "Removing MCP ${C}$mcp_name${NC} from account ${Y}$account${NC}..."
    local result; result=$(python3 -c "
import json
sf = '$settings_file'
with open(sf) as f:
    d = json.load(f)
mcps = d.get('mcpServers', {})
if '$mcp_name' not in mcps:
    print('not_found')
else:
    del mcps['$mcp_name']
    d['mcpServers'] = mcps
    with open(sf, 'w') as f:
        json.dump(d, f, indent=2)
        f.write('\n')
    print('ok')
" 2>/dev/null)

    if [[ "$result" == "ok" ]]; then
        echo -e "  ${G}✓${NC} ${C}$mcp_name${NC} removed"
    else
        _warn "MCP '$mcp_name' not found on account '$account'."
        echo -e "  Check with: ${C}cw mcp list --account $account${NC}"
        return 1
    fi
}

_mcp_list() {
    local account_flag="" project_flag=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --account|-a) account_flag="${2:?--account requires a value}"; shift 2 ;;
            -*)           _err "Unknown flag: $1"; return 1 ;;
            *)            project_flag="$1"; shift ;;
        esac
    done

    local account
    account=$(_resolve_account ${account_flag:+--account "$account_flag"} ${project_flag:+"$project_flag"}) || return 1

    echo -e "\n${BOLD}MCPs for account ${Y}$account${NC}\n"
    local settings_file; settings_file="$(_harness_dir "$account" claude)/settings.json"
    if [[ ! -f "$settings_file" ]]; then
        _dim "  No MCPs installed."
        echo -e "\n  Add one: ${C}cw mcp add <name> --account $account -- <command> [args]${NC}"
        echo -e "       or: ${C}cw mcp add <name> --account $account <url>${NC}\n"
        return
    fi

    local output; output=$(python3 -c "
import json
with open('$settings_file') as f:
    d = json.load(f)
mcps = d.get('mcpServers', {})
if not mcps:
    exit(1)
for name, cfg in mcps.items():
    if 'url' in cfg:
        print(f'  {name}: {cfg[\"url\"]} (HTTP)')
    elif 'command' in cfg:
        args = ' '.join(cfg.get('args', []))
        cmd = cfg['command']
        print(f'  {name}: {cmd} {args} (stdio)')
    else:
        print(f'  {name}: (unknown config)')
" 2>/dev/null)

    if [[ -z "$output" ]]; then
        _dim "  No MCPs installed."
        echo -e "\n  Add one: ${C}cw mcp add <name> --account $account -- <command> [args]${NC}"
        echo -e "       or: ${C}cw mcp add <name> --account $account <url>${NC}\n"
    else
        echo "$output"
        echo ""
    fi
}

_project_setup_agents() {
    local name="${1:?Usage: cw project setup-agents <name>}"
    local pj; pj=$(_get_project "$name") || { _err "'$name' not found."; return 1; }
    local path; path=$(_get_field "$pj" path "")

    local agents_dir="$path/.claude/agents"
    local cmds_dir="$path/.claude/commands"
    mkdir -p "$agents_dir" "$cmds_dir"

    local ac=0 cc=0
    for f in "$CW_HOME/agents"/*.md; do
        [[ -f "$f" ]] || continue
        local n; n=$(basename "$f")
        [[ -f "$agents_dir/$n" ]] || { cp "$f" "$agents_dir/$n"; ac=$((ac+1)); }
    done
    for f in "$CW_HOME/commands"/*.md; do
        [[ -f "$f" ]] || continue
        local n; n=$(basename "$f")
        [[ -f "$cmds_dir/$n" ]] || { cp "$f" "$cmds_dir/$n"; cc=$((cc+1)); }
    done

    _log "${G}✓${NC} $ac agents + $cc commands → ${C}$path/.claude/${NC}"
}

_project_info() {
    local name="${1:?Usage: cw project info <name>}"
    local pj; pj=$(_get_project "$name") || { _err "'$name' not found."; return 1; }
    python3 -c "
import json, os
info = json.loads('''$pj''')
path = info['path']
print(f'\n\033[1m{\"$name\"}\033[0m')
print(f'  Path:     {path}')
print(f'  Account:  {info.get(\"account\",\"?\")}')
print(f'  Type:     {info.get(\"type\",\"?\")}')
ag = os.path.join(path,'.claude','agents')
if os.path.isdir(ag):
    a = [f[:-3] for f in os.listdir(ag) if f.endswith('.md')]
    print(f'  Agents:   {len(a)} — {\", \".join(a)}')
cm = os.path.join(path,'.claude','commands')
if os.path.isdir(cm):
    c = [f[:-3] for f in os.listdir(cm) if f.endswith('.md')]
    print(f'  Commands: {len(c)} — {\", \".join(c)}')
print(f'  CLAUDE.md: {\"✓\" if os.path.isfile(os.path.join(path,\"CLAUDE.md\")) else \"✗\"}')
print()
" 2>/dev/null
}

# ════════════════════════════════════════════════════════════════════════════
# OPEN — Open Claude in a project
# ════════════════════════════════════════════════════════════════════════════
cmd_open() {
    local name="${1:?Usage: cw open <project> [--mode X] [--account X] [--context X]}"; shift
    local account="" context="" harness_override=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --account|-a) account="$2"; shift 2 ;;
            --harness|-H) harness_override="$2"; shift 2 ;;
            *) shift ;;
        esac
    done

    local pj; pj=$(_get_project "$name") || { _err "'$name' not found."; return 1; }
    local path; path=$(_get_field "$pj" path "")
    [[ -d "$path" ]] || { _err "Path does not exist: $path"; return 1; }

    account="${account:-$(_get_field "$pj" account "$(_default_account)")}"
    local harness; harness=$(_resolve_harness "$account" "$name" "" "${harness_override:-$_CW_HARNESS_ENV}") || return 1
    CW_HARNESS="$harness"
    local acct_dir; acct_dir="$(_harness_dir "$account" "$CW_HARNESS")"
    _log "Opening ${C}$name${NC}  account=${M}$account${NC}"
    _ensure_statusline "$acct_dir"

    local model; model="$(_resolve_model "$account" "$harness" open "" "")"
    [[ -n "$model" ]] || _use_platform_default_model "$acct_dir"
    local provider; provider="$(_resolve_provider "$account" "$harness")"

    cd "$path"
    _set_tab_title "$name"
    CW_ACCOUNT="$account" CW_HARNESS_DIR="$acct_dir" CW_TASK_TYPE="open"
    CW_PROJECT="$name" CW_TASK="" CW_SESSION_NAME="" CW_PROMPT="" CW_MODEL="$model" CW_PROVIDER="$provider"
    _harness_load "$CW_HARNESS" || return 1
    _harness_context
    _harness_launch || { [[ -n "${_CW_LAUNCH_REFUSED:-}" ]] && return 1; }

    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) OPEN $name account=$account" >> "$CW_SESSIONS_LOG"
}




# ════════════════════════════════════════════════════════════════════════════
# LAUNCH — Quick agent session with an account
# ════════════════════════════════════════════════════════════════════════════
cmd_launch() {
    local account="${1:-$(_default_account)}"; shift || true
    [[ -d "$(_account_root "$account")" ]] || { _err "Account '$account' does not exist."; return 1; }
    CW_HARNESS="${_CW_HARNESS_ENV:-$CW_HARNESS_DEFAULT}"
    local dir; dir="$(_harness_dir "$account" "$CW_HARNESS")"
    local label="$CW_HARNESS"; [[ "$label" == "claude" ]] && label="Claude"
    _log "Launching $label (${C}$account${NC})..."
    _ensure_statusline "$dir"
    # claude takes every argument verbatim; the other drivers ignore them, so --model becomes their override
    local override=""
    if [[ "$CW_HARNESS" != "claude" ]]; then
        local -a rest=()
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --model)   [[ -n "${2:-}" ]] || { _err "--model requires a value."; return 1; }
                           override="$2"; shift 2 ;;
                --model=*) override="${1#--model=}"; shift ;;
                *)         rest+=("$1"); shift ;;
            esac
        done
        set -- ${rest[@]+"${rest[@]}"}
    fi
    local model; model="$(_resolve_model "$account" "$CW_HARNESS" launch "$override" "")"
    [[ -n "$model" ]] || _use_platform_default_model "$dir"
    local provider; provider="$(_resolve_provider "$account" "$CW_HARNESS")"
    CW_ACCOUNT="$account" CW_HARNESS_DIR="$dir" CW_TASK_TYPE="launch" CW_MODEL="$model" CW_PROVIDER="$provider"
    CW_PASSTHRU_ARGV=("$@")
    CW_EXTRA_FLAGS=""
    _harness_load "$CW_HARNESS" || return 1
    _harness_context
    _harness_launch
    local rc=$?
    unset CW_PASSTHRU_ARGV
    return $rc
}

# ════════════════════════════════════════════════════════════════════════════
# REVIEW — PR review with persistent session (no worktree)
# ════════════════════════════════════════════════════════════════════════════
cmd_review() {
    local name="" pr="" done_flag=false cont_flag=false list_flag=false account_override="" model_override="" harness_override=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --pr)      pr="$2"; shift 2 ;;
            --done)    done_flag=true; shift ;;
            --continue) cont_flag=true; shift ;;
            --list)    list_flag=true; shift ;;
            --account|-a) account_override="$2"; shift 2 ;;
            --model|-m) model_override="$2"; shift 2 ;;
            --harness|-H) harness_override="$2"; shift 2 ;;
            -*)        shift ;;
            *)         
                if [[ -z "$name" ]]; then
                    name="$1"
                elif [[ -z "$pr" ]]; then
                    pr="$1"
                fi
                shift ;;
        esac
    done

    # ── List active reviews ─────────────────────────────────────────────
    if $list_flag; then
        _spaces_list "$name" "review"
        return
    fi

    [[ -z "$name" ]] && { _err "Usage: cw review <project> <PR>"; return 1; }

    local pj; pj=$(_get_project "$name") || { _err "'$name' not found."; return 1; }
    local path; path=$(_get_field "$pj" path "")
    local account; account=${account_override:-$(_get_field "$pj" account "$(_default_account)")}

    [[ -z "$pr" ]] && { _err "Missing PR. Usage: cw review $name 123"; return 1; }

    # Parse PR URL if provided
    if [[ "$pr" == http* ]]; then
        local pr_url="$pr"
        if [[ "$pr" == *github.com* ]]; then
            pr=$(echo "$pr" | grep -oE '[0-9]+$')
        elif [[ "$pr" == *linear.app* ]]; then
            pr=$(echo "$pr" | grep -oE '[A-Z]+-[0-9]+' | head -1)
        fi
        _log "URL detected → PR=${C}$pr${NC}"
    fi

    local sessions_dir="$CW_HOME/sessions/$name"
    local session_dir="$sessions_dir/review-pr-$pr"
    local session_meta="$session_dir/session.json"
    local notes_file="$session_dir/REVIEW_NOTES.md"

    # ── Done: close review session ───────────────────────────────────────
    if $done_flag; then
        _log "Closing review: ${C}$name${NC} PR #${Y}$pr${NC}"
        if [[ -f "$session_dir/session.json" ]]; then
            _session_close "$session_dir/session.json"
        fi
        _log "${G}Review PR #$pr closed${NC}"
        echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) DONE $name review=pr-$pr" >> "$CW_SESSIONS_LOG"
        return
    fi

    local is_new=true
    [[ -f "$session_meta" ]] && is_new=false

    # If session exists but is done, reset it before resolving the harness
    if ! $is_new; then
        local session_status
        session_status=$(_session_field "$session_meta" status)
        if [[ "$session_status" == "done" ]]; then
            _log "Previous review for PR #${Y}$pr${NC} was closed — starting fresh"
            rm -f "$session_meta"
            is_new=true
        fi
    fi

    local harness; harness=$(_resolve_harness "$account" "$name" "$session_meta" "${harness_override:-$_CW_HARNESS_ENV}") || return 1
    CW_HARNESS="$harness"
    if ! $is_new && [[ -z "$account_override" && "$harness" != "claude" ]]; then
        account="$(_session_account "$session_meta" "$account")" || return 1
    fi
    local acct_dir; acct_dir="$(_harness_dir "$account" "$CW_HARNESS")"
    _ensure_statusline "$acct_dir"

    local model; model="$(_resolve_model "$account" "$harness" review "$model_override" "$session_meta")"
    [[ -n "$model" ]] || _use_platform_default_model "$acct_dir"
    local provider; provider="$(_resolve_provider "$account" "$harness")"

    # ── Create or resume review ──────────────────────────────────────────
    mkdir -p "$session_dir"

    if $is_new; then
        _log "New review: ${C}$name${NC} PR #${Y}$pr${NC}"
        _dim "  Model: ${model:-$harness default}"

        # Save session metadata
        CW_S_PROJECT="$name" CW_S_PR="$pr" CW_S_ACCOUNT="$account" CW_S_MODEL="$model" \
        CW_S_NOTES="$notes_file" CW_S_HARNESS="$harness" CW_S_PROVIDER="$provider" \
        CW_S_META="$session_meta" python3 - <<'PYEOF'
import json, os
from datetime import datetime, timezone
e = os.environ
meta = {
    'project': e['CW_S_PROJECT'],
    'pr': e['CW_S_PR'],
    'type': 'review',
    'account': e['CW_S_ACCOUNT'],
    'model': e['CW_S_MODEL'],
    'notes': e['CW_S_NOTES'],
    'harness': e['CW_S_HARNESS'],
    'harness_session_id': '',
    'provider': e['CW_S_PROVIDER'],
    'status': 'active',
    'created': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    'last_opened': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    'opens': 1
}
with open(e['CW_S_META'], 'w') as f:
    json.dump(meta, f, indent=2)
PYEOF
        _log "Session created: ${C}$session_dir${NC}"

        _link_account_skills "$account" "$(_account_root "$account")"

        # Create review notes
        {
            echo "# Review: PR #$pr"
            echo "**Project:** $name"
            echo "**Created:** $(date +%Y-%m-%d)"
            echo ""
            echo "## PR Summary"
            echo "<!-- Claude fills this during review -->"
            echo ""
            echo "## Findings"
            echo "<!-- Issues found, suggestions -->"
            echo ""
            echo "## Status"
            echo "- [ ] Reviewed"
            echo ""
            echo "## Notes"
            echo "<!-- Additional comments -->"
        } > "$notes_file"

    else
        # Existing review - update metadata
        _log "Resuming review: ${C}$name${NC} PR #${Y}$pr${NC}"
        _dim "  Model: ${model:-$harness default}"
        _session_touch "$session_meta" "$model_override"
    fi

    # ── Run Claude ────────────────────────────────────────────────────
    cd "$path"
    _set_tab_title "PR#$pr - $name"
    if ! $is_new; then
        # Re-review: check if previously requested changes were addressed
        local pr_fetch_instructions=""
        if command -v gh &>/dev/null; then
            pr_fetch_instructions="Fetch the latest state of the PR:
   \`gh pr view $pr --json reviews,comments\`
   \`gh pr diff $pr\`
   \`gh api repos/{owner}/{repo}/pulls/$pr/reviews\`
   \`gh api repos/{owner}/{repo}/pulls/$pr/comments\`"
        else
            pr_fetch_instructions="Fetch the latest review comments and requested changes using the GitHub MCP tools (get_pull_request_reviews, get_pull_request_comments, get_pull_request). If no GitHub MCP is available, check REVIEW_NOTES.md for your previous findings."
            _harness_load "$CW_HARNESS" && ! harness_supports mcp && \
                pr_fetch_instructions="gh is not installed and this harness has no GitHub MCP, so check REVIEW_NOTES.md for your previous findings and use git to inspect the latest commits on the PR branch."
        fi

        local recheck_prompt="This is a follow-up review of PR #$pr for project $name.

1. Read $notes_file to recall your previous findings.
2. $pr_fetch_instructions
3. For each previously requested change, verify if it was addressed in the latest diff:
   - Compare the current diff against your previous findings
   - Check the relevant files for each requested change
4. Report:
   - Resolved: which requested changes were fixed
   - Still pending: which ones are not addressed yet
   - New issues: anything new introduced in the latest commits
5. Update $notes_file with the follow-up findings.

IMPORTANT — DO NOT post comments to GitHub yet. Present your findings to me first:
- Show a summary: what was resolved, what's still pending, any new issues
- Classify new issues as: critical | major | minor | nit
- Show your updated verdict: APPROVE | REQUEST CHANGES | NEEDS DISCUSSION
- Then ASK me: 'Which levels should I post? (e.g. critical+major / all / none / edit)'

Only after I confirm, post as inline review comments on specific lines.
IMPORTANT: When posting comments to GitHub, DO NOT include severity labels (critical/major/minor/nit) in the comment text. Write each comment as a natural, helpful review comment — just the issue and suggested fix, no tags or prefixes.
Use: \`gh api repos/{owner}/{repo}/pulls/$pr/reviews -f event=<APPROVE|REQUEST_CHANGES|COMMENT> -f body='<summary>' -f comments='[{\"path\":\"<file>\",\"line\":<line>,\"body\":\"<comment>\"}]'\`

If I say 'none', do not post. If I say 'edit', let me modify before posting."

        local session_name="$account/$name/review-pr-$pr"
        local prompt_file="$session_dir/recheck_prompt.txt"
        printf '%s' "$recheck_prompt" > "$prompt_file"
        CW_PROJECT="$name" CW_TASK="pr-$pr" CW_TASK_TYPE="review" CW_ACCOUNT="$account"
        CW_HARNESS_DIR="$acct_dir" CW_SESSION_NAME="$session_name" CW_MODEL="$model" CW_PROVIDER="$provider"
        CW_PROMPT="$(cat "$prompt_file")"
        CW_SESSION_REF="$(_read_harness_ref "$session_meta")"
        # reviews run in the shared project root, so "the last conversation here" is never ours
        CW_NOTES_FILE="$notes_file" CW_CONTINUE_LAST_SAFE=""
        _harness_load "$CW_HARNESS" || return 1
        _harness_context
        _harness_resume || { [[ -n "${_CW_LAUNCH_REFUSED:-}" ]] && return 1; }
        _record_harness_ref "$session_meta"
    else
        # Build review prompt: project skill > global skill > default
        # Search order:
        #   1. .claude/skills/review-pr/SKILL.md  (project skill)
        #   2. .claude/skills/code-review*/SKILL.md (project skill, alt name)
        #   3. ~/.claude/skills/code-reviewer/SKILL.md (user global skill)
        #   4. ~/.cw/commands/review-pr.md (CW global command)
        #   5. built-in default
        local review_skill="" skill_source=""
        local _skill_file=""
        # 1. Project skills (.claude/skills/)
        for _name in code-review review-pr review code-reviewer; do
            if [[ -f "$path/.claude/skills/$_name/SKILL.md" ]]; then
                _skill_file="$path/.claude/skills/$_name/SKILL.md"
                skill_source="project skill ($_name)"
                break
            fi
        done
        # 2. User global skills (~/.claude/skills/)
        if [[ -z "$_skill_file" ]]; then
            for _name in code-review code-reviewer review-pr review; do
                if [[ -f "$HOME/.claude/skills/$_name/SKILL.md" ]]; then
                    _skill_file="$HOME/.claude/skills/$_name/SKILL.md"
                    skill_source="global skill ($_name)"
                    break
                fi
            done
        fi
        # 3. CW commands fallback (~/.cw/commands/)
        if [[ -z "$_skill_file" ]] && [[ -f "$CW_HOME/commands/review-pr.md" ]]; then
            _skill_file="$CW_HOME/commands/review-pr.md"
            skill_source="CW command"
        fi
        [[ -n "$_skill_file" ]] && review_skill=$(cat "$_skill_file")
        [[ -n "$skill_source" ]] && _dim "  Using $skill_source"

        # Detect gh CLI for PR details
        local pr_detail_instructions=""
        if command -v gh &>/dev/null; then
            pr_detail_instructions="Fetch PR details: \`gh pr view $pr --json title,body,files,additions,deletions,commits\`
   And the diff: \`gh pr diff $pr\`"
        else
            pr_detail_instructions="Fetch PR details using the GitHub MCP tools (get_pull_request, list_pull_request_files). If no GitHub MCP is available, use git commands only."
            _harness_load "$CW_HARNESS" && ! harness_supports mcp && \
                pr_detail_instructions="gh is not installed and this harness has no GitHub MCP, so use git commands only to inspect the PR branch."
        fi

        local review_prompt="Review PR #$pr for project $name.

Read $notes_file first for context.

1. $pr_detail_instructions
2. Review every changed file thoroughly."

        if [[ -n "$review_skill" ]]; then
            review_prompt="$review_prompt

Use these review instructions:
$review_skill"
        else
            review_prompt="$review_prompt

Review for: correctness, security, performance, tests, naming, error handling.
For each finding: File:Line, Severity, Issue, Suggested fix."
        fi

        review_prompt="$review_prompt

3. Fill in $notes_file with your findings.

IMPORTANT — DO NOT post comments to GitHub yet. Present your findings to me first:
- Classify each finding as: critical | major | minor | nit
- Group findings by severity in the summary table (file, line, severity, issue)
- Show counts per severity level
- Show your overall verdict: APPROVE | REQUEST CHANGES | NEEDS DISCUSSION
- Then ASK me: 'Which levels should I post? (e.g. critical+major / all / none / edit)'

Only after I confirm, post the review using inline comments on specific lines.
IMPORTANT: When posting comments to GitHub, DO NOT include severity labels (critical/major/minor/nit) in the comment text. Write each comment as a natural, helpful review comment — just the issue and suggested fix, no tags or prefixes.
Use: \`gh api repos/{owner}/{repo}/pulls/$pr/reviews -f event=<APPROVE|REQUEST_CHANGES|COMMENT> -f body='<summary>' -f comments='[{\"path\":\"<file>\",\"line\":<line>,\"body\":\"<comment>\"}]'\`

If I say 'none', do not post. If I say 'edit', let me modify the findings before posting."

        local session_name="$account/$name/review-pr-$pr"
        local prompt_file="$session_dir/init_prompt.txt"
        printf '%s' "$review_prompt" > "$prompt_file"
        CW_PROJECT="$name" CW_TASK="pr-$pr" CW_TASK_TYPE="review" CW_ACCOUNT="$account"
        CW_HARNESS_DIR="$acct_dir" CW_SESSION_NAME="$session_name" CW_MODEL="$model" CW_PROVIDER="$provider"
        CW_PROMPT="$(cat "$prompt_file")" CW_NOTES_FILE="$notes_file"
        _harness_load "$CW_HARNESS" || return 1
        _harness_context
        _harness_launch || { [[ -n "${_CW_LAUNCH_REFUSED:-}" ]] && return 1; }
        _record_harness_ref "$session_meta"
    fi

    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) REVIEW $name pr=$pr account=$account" >> "$CW_SESSIONS_LOG"
}

# ════════════════════════════════════════════════════════════════════════════
# LOOP — recurring/self-paced Claude session via /loop (no worktree)
# ════════════════════════════════════════════════════════════════════════════
cmd_loop() {
    local name="" prompt="" slug="" interval="" done_flag=false list_flag=false account_override="" model_override="" harness_override=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --every|-e)   interval="$2"; shift 2 ;;
            --name)       slug="$2"; shift 2 ;;
            --done)       done_flag=true; shift ;;
            --list)       list_flag=true; shift ;;
            --account|-a) account_override="$2"; shift 2 ;;
            --model|-m)   model_override="$2"; shift 2 ;;
            --harness|-H) harness_override="$2"; shift 2 ;;
            -*)           shift ;;
            *)
                if [[ -z "$name" ]]; then
                    name="$1"
                elif [[ -z "$prompt" ]]; then
                    prompt="$1"
                fi
                shift ;;
        esac
    done

    # ── List active loops ────────────────────────────────────────────────
    if $list_flag; then
        _spaces_list "$name" "loop"
        return
    fi

    [[ -z "$name" ]] && { _err "Usage: cw loop <project> \"<prompt>\" [--every 30m]"; return 1; }

    local pj; pj=$(_get_project "$name") || { _err "'$name' not found."; return 1; }
    local path; path=$(_get_field "$pj" path "")
    local account; account=${account_override:-$(_get_field "$pj" account "$(_default_account)")}

    # ── Done: close loop session (second positional = slug) ─────────────
    if $done_flag; then
        slug="${slug:-$prompt}"
        [[ -z "$slug" ]] && { _err "Usage: cw loop $name <slug> --done"; return 1; }
        if [[ ! "$slug" =~ ^[a-z0-9]([a-z0-9-]{0,28}[a-z0-9])?$ ]]; then
            _err "Invalid loop name '$slug'. Use lowercase letters, numbers, hyphens (max 30 chars)."
            return 1
        fi
        local session_dir="$CW_HOME/sessions/$name/loop-$slug"
        _log "Closing loop: ${C}$name${NC} ${Y}$slug${NC}"
        if [[ -f "$session_dir/session.json" ]]; then
            _session_close "$session_dir/session.json"
        fi
        _log "${G}Loop $slug closed${NC}"
        echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) DONE $name loop=$slug" >> "$CW_SESSIONS_LOG"
        return
    fi

    [[ -z "$prompt" ]] && { _err "Missing prompt. Usage: cw loop $name \"run tests and fix breakage\" --every 30m"; return 1; }

    # ── Validate interval ────────────────────────────────────────────────
    if [[ -n "$interval" ]] && [[ ! "$interval" =~ ^[0-9]+[smh]$ ]]; then
        _err "Invalid interval '$interval'. Use forms like 30s, 5m, 2h."
        return 1
    fi

    # ── Derive slug from prompt when not given ──────────────────────────
    if [[ -z "$slug" ]]; then
        slug=$(printf '%s' "$prompt" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-' | cut -c1-30)
        slug="${slug#-}"; slug="${slug%-}"
    fi
    [[ -z "$slug" ]] && { _err "Could not derive a session name from the prompt. Pass --name <slug>."; return 1; }
    if [[ ! "$slug" =~ ^[a-z0-9]([a-z0-9-]{0,28}[a-z0-9])?$ ]]; then
        _err "Invalid loop name '$slug'. Use lowercase letters, numbers, hyphens (max 30 chars)."
        return 1
    fi

    local sessions_dir="$CW_HOME/sessions/$name"
    local session_dir="$sessions_dir/loop-$slug"
    local session_meta="$session_dir/session.json"
    local notes_file="$session_dir/LOOP_NOTES.md"

    local is_new=true
    [[ -f "$session_meta" ]] && is_new=false

    # If session exists but is done, reset it before resolving the harness
    if ! $is_new; then
        local session_status
        session_status=$(_session_field "$session_meta" status)
        if [[ "$session_status" == "done" ]]; then
            _log "Previous loop ${Y}$slug${NC} was closed — starting fresh"
            rm -f "$session_meta"
            is_new=true
        fi
    fi

    local harness; harness=$(_resolve_harness "$account" "$name" "$session_meta" "${harness_override:-$_CW_HARNESS_ENV}") || return 1
    CW_HARNESS="$harness"
    if ! $is_new && [[ -z "$account_override" && "$harness" != "claude" ]]; then
        account="$(_session_account "$session_meta" "$account")" || return 1
    fi
    # /loop is a Claude Code command; sending it to another harness would do nothing useful
    _harness_load "$CW_HARNESS" || return 1
    if ! harness_supports slash_commands; then
        _err "cw loop drives Claude Code's /loop command, which $harness does not have."
        _err "Run it on claude with --harness claude, or use cw work / cw review with $harness."
        return 1
    fi
    local acct_dir; acct_dir="$(_harness_dir "$account" "$CW_HARNESS")"
    _ensure_statusline "$acct_dir"
    local provider; provider="$(_resolve_provider "$account" "$harness")"

    mkdir -p "$session_dir"

    local model; model="$(_resolve_model "$account" "$harness" loop "$model_override" "$session_meta")"
    [[ -n "$model" ]] || _use_platform_default_model "$acct_dir"

    if $is_new; then
        _log "New loop: ${C}$name${NC} ${Y}$slug${NC} (${interval:-self-paced})"
        _dim "  Model: ${model:-$harness default}"

        # Save session metadata (env vars → python, no quote injection)
        CW_L_PROJECT="$name" CW_L_SLUG="$slug" CW_L_ACCOUNT="$account" CW_L_MODEL="$model" \
        CW_L_PROMPT="$prompt" CW_L_INTERVAL="$interval" CW_L_NOTES="$notes_file" CW_L_META="$session_meta" \
        CW_L_HARNESS="$harness" CW_L_PROVIDER="$provider" \
        python3 - <<'PYEOF'
import json, os
from datetime import datetime, timezone
now = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
meta = {
    'project': os.environ['CW_L_PROJECT'],
    'task': os.environ['CW_L_SLUG'],
    'type': 'loop',
    'account': os.environ['CW_L_ACCOUNT'],
    'model': os.environ['CW_L_MODEL'],
    'worktree': '',
    'loop_prompt': os.environ['CW_L_PROMPT'],
    'loop_interval': os.environ['CW_L_INTERVAL'],
    'notes': os.environ['CW_L_NOTES'],
    'harness': os.environ['CW_L_HARNESS'],
    'harness_session_id': '',
    'provider': os.environ['CW_L_PROVIDER'],
    'status': 'active',
    'created': now,
    'last_opened': now,
    'opens': 1
}
with open(os.environ['CW_L_META'], 'w') as f:
    json.dump(meta, f, indent=2)
PYEOF
        _log "Session created: ${C}$session_dir${NC}"

        _link_account_skills "$account" "$(_account_root "$account")"

        # Loop notes
        {
            echo "# Loop: $slug"
            echo "**Project:** $name"
            echo "**Interval:** ${interval:-self-paced}"
            echo "**Created:** $(date +%Y-%m-%d)"
            echo ""
            echo "## Objective"
            echo "$prompt"
            echo ""
            echo "## Iteration Log"
            echo "<!-- Claude appends notable outcomes per iteration -->"
            echo ""
            echo "## Notes"
            echo "<!-- Findings, decisions, references -->"
        } > "$notes_file"
    else
        _log "Resuming loop: ${C}$name${NC} ${Y}$slug${NC}"
        _dim "  Model: ${model:-$harness default}"
        CW_L_META="$session_meta" CW_L_MODEL="$model_override" python3 - <<'PYEOF'
import json, os
from datetime import datetime, timezone
p = os.environ['CW_L_META']
with open(p) as f: meta = json.load(f)
meta['last_opened'] = datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
meta['opens'] = meta.get('opens', 0) + 1
if os.environ.get('CW_L_MODEL'):
    meta['model'] = os.environ['CW_L_MODEL']
with open(p, 'w') as f: json.dump(meta, f, indent=2)
PYEOF
    fi

    # ── Run Claude ────────────────────────────────────────────────────
    cd "$path"
    _set_tab_title "Loop:$slug - $name"
    local session_name="$account/$name/loop-$slug"

    if $is_new; then
        # Initial prompt: invoke the /loop skill with interval + objective
        local init_prompt
        if [[ -n "$interval" ]]; then
            init_prompt="/loop $interval $prompt"
        else
            init_prompt="/loop $prompt"
        fi
        printf '%s' "$init_prompt" > "$session_dir/loop_prompt.txt"
        CW_PROJECT="$name" CW_TASK="loop-$slug" CW_TASK_TYPE="loop" CW_ACCOUNT="$account"
        CW_HARNESS_DIR="$acct_dir" CW_SESSION_NAME="$session_name" CW_MODEL="$model" CW_PROVIDER="$provider"
        CW_PROMPT="$(cat "$session_dir/loop_prompt.txt")" CW_NOTES_FILE="$notes_file"
        _harness_load "$CW_HARNESS" || return 1
        _harness_context
        _harness_launch || { [[ -n "${_CW_LAUNCH_REFUSED:-}" ]] && return 1; }
        _record_harness_ref "$session_meta"
    else
        local resume_prompt="Resume the loop for this session: read $notes_file for the objective and interval, then re-invoke /loop with that same objective (and interval, if any)."
        CW_PROJECT="$name" CW_TASK="loop-$slug" CW_TASK_TYPE="loop" CW_ACCOUNT="$account"
        CW_HARNESS_DIR="$acct_dir" CW_SESSION_NAME="$session_name" CW_MODEL="$model" CW_PROVIDER="$provider"
        CW_PROMPT="$resume_prompt"
        CW_SESSION_REF="$(_read_harness_ref "$session_meta")"
        # loops run in the shared project root, so "the last conversation here" is never ours
        CW_NOTES_FILE="$notes_file" CW_CONTINUE_LAST_SAFE=""
        _harness_load "$CW_HARNESS" || return 1
        _harness_context
        _harness_resume || { [[ -n "${_CW_LAUNCH_REFUSED:-}" ]] && return 1; }
        _record_harness_ref "$session_meta"
    fi
}

# replaces the Context section of a notes file with fetched markdown, body via temp file
_context_write_notes() {
    local notes="$1" body="$2"
    [[ -f "$notes" ]] || return 0
    local tmp; tmp=$(mktemp) || return 1
    trap 'rm -f "$tmp"' INT TERM
    printf '%s' "$body" > "$tmp" || { rm -f "$tmp"; trap - INT TERM; return 1; }
    CW_NOTES="$notes" CW_BODY_FILE="$tmp" python3 - <<'PY'
import os, re
p = os.environ["CW_NOTES"]
with open(p) as f: text = f.read()
with open(os.environ["CW_BODY_FILE"]) as f: body = f.read()
# demote a bare "## " line so fetched text can never forge a sibling section
body = re.sub(r"(?m)^##(?=\s|$)", "###", body)
block = "## Context\n" + body + "\n"
if "## Context" in text:
    text = re.sub(r"## Context\n.*?(?=\n## |\Z)", lambda _m: block, text, count=1, flags=re.S)
else:
    text += "\n" + block
with open(p, "w") as f: f.write(text)
PY
    local rc=$?
    rm -f "$tmp"
    trap - INT TERM
    return $rc
}

# sources the context library for a source, first hit in search order
_context_load() {
    local src="$1" candidate
    for candidate in "$CW_HOME/context/$src.sh" \
                     "$SCRIPT_DIR/../lib/context/$src.sh" \
                     "$SCRIPT_DIR/lib/context/$src.sh" \
                     "$CW_HOME/lib/context/$src.sh"; do
        # shellcheck disable=SC1090
        [[ -f "$candidate" ]] && { source "$candidate"; return 0; }
    done
    return 1
}

# fetches a task URL's context into notes, and any branch it reports into _CW_CONTEXT_BRANCH
_context_fetch_for_task() {
    local src="$1" url="$2" notes="$3"
    _CW_CONTEXT_BRANCH=""
    [[ -n "$src" && "$src" != "url" ]] || return 1
    _context_load "$src" || return 1
    if ! "context_credential_$src"; then
        _dim "  No $src credential — the agent will fetch it instead"
        return 1
    fi
    local fetched meta
    meta=$(mktemp) || return 1
    fetched=$(CW_CONTEXT_META="$meta" "context_fetch_$src" "$url" 2>/dev/null) || fetched=""
    [[ -n "$fetched" ]] && _CW_CONTEXT_BRANCH=$(CW_META_FILE="$meta" python3 -c '
import json, os
try:
    print(json.load(open(os.environ["CW_META_FILE"])).get("branch") or "", end="")
except Exception:
    pass')
    rm -f "$meta"
    [[ -n "$fetched" ]] || return 1
    _context_write_notes "$notes" "$fetched" || return 1
    _dim "  Fetched context from $src"
    return 0
}

# prints the branch the agent-driven setup would give a new task worktree
_work_branch() {
    local task="$1" src="$2" url="$3"
    case "$src" in
        linear) printf '%s' "${_CW_CONTEXT_BRANCH:-task/$task}" ;;
        notion) printf 'task/%s' "$task" ;;
        github)
            if [[ "$url" == *"/pull/"* ]]; then
                _context_load github && context_pr_branch_github "$url"
                return
            fi
            printf 'task/%s' "$task" ;;
        *) printf '%s' "$task" ;;
    esac
}

# links the notes, the shared context, and the root's .env and .claude/ into a new worktree
_work_worktree_link() {
    local path="$1" wt_dir="$2" notes="$3" shared="$4"
    ln -sf "$notes" "$wt_dir/TASK_NOTES.md" || return 1
    ln -sf "$shared" "$wt_dir/SHARED_CONTEXT.md" || return 1
    if [[ -f "$path/.env" && ! -e "$wt_dir/.env" && ! -L "$wt_dir/.env" ]]; then
        ln -s "$path/.env" "$wt_dir/.env" || return 1
    fi
    if [[ -d "$path/.claude" && ! -e "$wt_dir/.claude" && ! -L "$wt_dir/.claude" ]]; then
        ln -s "$path/.claude" "$wt_dir/.claude" || return 1
    fi
    return 0
}

# creates a task worktree, attaching an existing branch and never deleting one; sets _CW_WT_WHY on failure
_work_worktree_create() {
    local path="$1" wt_dir="$2" branch="$3" start="$4" notes="$5" shared="$6" err="" made_branch=false
    _CW_WT_WHY=""
    if [[ -z "$branch" || "$branch" == -* ]] || ! git -C "$path" check-ref-format --branch "$branch" >/dev/null 2>&1; then
        _CW_WT_WHY="'$branch' is not a valid branch name"; return 1
    fi
    if [[ -e "$wt_dir" || -L "$wt_dir" ]]; then
        _CW_WT_WHY="$wt_dir already exists"; return 1
    fi
    git -C "$path" fetch -q origin >/dev/null 2>&1 || { _CW_WT_WHY="git fetch origin failed"; return 1; }
    local -a add=(worktree add -q "$wt_dir" "$branch")
    if ! git -C "$path" show-ref --verify --quiet "refs/heads/$branch"; then
        if ! git -C "$path" rev-parse --verify --quiet "$start^{commit}" >/dev/null; then
            _CW_WT_WHY="$start does not exist"; return 1
        fi
        add=(worktree add -q -b "$branch" "$wt_dir" "$start")
        made_branch=true
    fi
    # claims the path atomically, so a concurrent run of the same task is never rolled back here
    if ! mkdir -p "$(dirname "$wt_dir")" || ! mkdir "$wt_dir" 2>/dev/null; then
        _CW_WT_WHY="$wt_dir already exists"; return 1
    fi
    if ! err=$(git -C "$path" "${add[@]}" 2>&1 >/dev/null); then
        _CW_WT_WHY="${err:-git worktree add failed}"
    elif ! _work_worktree_link "$path" "$wt_dir" "$notes" "$shared"; then
        _CW_WT_WHY="could not link the task files into it"
    else
        return 0
    fi
    _CW_WT_WHY="${_CW_WT_WHY%%$'\n'*}"
    # removes only the directory this call claimed, never another worktree's registration
    git -C "$path" worktree remove --force "$wt_dir" >/dev/null 2>&1 || rm -rf "$wt_dir"
    if $made_branch && git -C "$path" show-ref --verify --quiet "refs/heads/$branch"; then
        _CW_WT_WHY="$_CW_WT_WHY; kept branch $branch, which cw had just created"
    fi
    return 1
}

# ════════════════════════════════════════════════════════════════════════════
# WORK — Feature/bugfix with worktree + persistent session
# ════════════════════════════════════════════════════════════════════════════
cmd_work() {
    local name="" task="" done_flag=false list_flag=false team_flag=false team_prompt="" base_branch="" workflow="" account_override="" model_override="" harness_override=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --task|-t)   task="$2"; shift 2 ;;
            --done)      done_flag=true; shift ;;
            --list)      list_flag=true; shift ;;
            --base|-b)   base_branch="$2"; shift 2 ;;
            --workflow|-w) workflow="$2"; shift 2 ;;
            --account|-a) account_override="$2"; shift 2 ;;
            --model|-m) model_override="$2"; shift 2 ;;
            --harness|-H) harness_override="$2"; shift 2 ;;
            --team)      team_flag=true; shift
                         # Capture optional team prompt (rest of args in quotes)
                         if [[ $# -gt 0 && "$1" != -* ]]; then
                             team_prompt="$1"; shift
                         fi ;;
            -*)          shift ;;
            *)
                if [[ -z "$name" ]]; then
                    name="$1"
                elif [[ -z "$task" ]]; then
                    task="$1"
                fi
                shift ;;
        esac
    done

    if $list_flag; then
        _spaces_list "$name" "task"
        return
    fi

    [[ -z "$name" ]] && { _err "Usage: cw work <project> <task>"; return 1; }
    [[ -z "$task" ]] && { _err "Missing task. Usage: cw work $name fix-auth"; return 1; }

    # Nudge about stale worktrees (non-blocking)
    ! $done_flag && _check_stale_worktrees

    # ── Parse URLs → extract task ID + source ───────────────────────────
    local task_url="" task_source="" task_slug="" task_branch=""
    if [[ "$task" == http* ]]; then
        task_url="$task"
        if [[ "$task" == *linear.app* ]]; then
            task_source="linear"
            task_slug=$(echo "$task" | grep -oE '[A-Z]+-[0-9]+' | head -1)
            [[ -z "$task_slug" ]] && task_slug=$(echo "$task" | sed 's|.*/||' | head -c 30)
        elif [[ "$task" == *notion.so* ]] || [[ "$task" == *notion.site* ]]; then
            task_source="notion"
            task_slug=$(echo "$task" | sed 's|.*/||' | sed 's|-[a-f0-9]*$||' | head -c 30)
        elif [[ "$task" == *github.com* ]] && [[ "$task" == *issue* || "$task" == *pull* ]]; then
            task_source="github"
            task_slug=$(echo "$task" | grep -oE '(issues|pull)/[0-9]+' | sed 's|/|-|')
            [[ -z "$task_slug" ]] && task_slug=$(echo "$task" | sed 's|.*/||' | head -c 30)
        else
            task_source="url"
            task_slug=$(echo "$task" | sed 's|https\?://||' | sed 's|/|-|g' | head -c 30)
        fi
        task="$task_slug"
        _log "URL detected (${Y}$task_source${NC}) → task=${C}$task${NC}"
    fi

    local pj; pj=$(_get_project "$name") || { _err "'$name' not found."; return 1; }
    local path; path=$(_get_field "$pj" path "")
    local account; account=${account_override:-$(_get_field "$pj" account "$(_default_account)")}

    local session_dir="$CW_HOME/sessions/$name/task-$task"
    local session_meta="$session_dir/session.json"
    local wt_dir="$path/.tasks/$task"
    local notes_file="$session_dir/TASK_NOTES.md"

    # Resolve base branch: --base flag > detect default branch from remote
    if [[ -z "$base_branch" ]]; then
        base_branch=$(cd "$path" && git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's|refs/remotes/||') || true
        [[ -z "$base_branch" ]] && base_branch="origin/main"
    else
        # Ensure it has origin/ prefix if user passed just a branch name
        [[ "$base_branch" != origin/* ]] && base_branch="origin/$base_branch"
    fi

    # ── Done ────────────────────────────────────────────────────────────
    if $done_flag; then
        _space_done "$name" "$task" "task" "$path" "$wt_dir" "$session_dir"
        return
    fi

    local is_new=true
    [[ -f "$session_meta" ]] && is_new=false

    # If session exists but is done, reset it before resolving the harness
    if ! $is_new; then
        local session_status
        session_status=$(_session_field "$session_meta" status)
        if [[ "$session_status" == "done" ]]; then
            _log "Previous session for ${Y}$task${NC} was closed — starting fresh"
            rm -f "$session_meta"
            is_new=true
        fi
    fi

    local harness; harness=$(_resolve_harness "$account" "$name" "$session_meta" "${harness_override:-$_CW_HARNESS_ENV}") || return 1
    CW_HARNESS="$harness"
    if ! $is_new && [[ -z "$account_override" && "$harness" != "claude" ]]; then
        account="$(_session_account "$session_meta" "$account")" || return 1
    fi
    local acct_dir; acct_dir="$(_harness_dir "$account" "$CW_HARNESS")"
    _ensure_statusline "$acct_dir"

    local model; model="$(_resolve_model "$account" "$harness" work "$model_override" "$session_meta")"
    [[ -n "$model" ]] || _use_platform_default_model "$acct_dir"
    local provider; provider="$(_resolve_provider "$account" "$harness")"

    # ── Create or resume ─────────────────────────────────────────────────
    mkdir -p "$session_dir"

    if $is_new; then
        _log "New task: ${C}$name${NC} task=${Y}$task${NC}"
        _dim "  Model: ${model:-$harness default}"

        # Create notes file in session dir (skip if Forge already pre-wrote one with description)
        if [[ ! -f "$notes_file" ]]; then
            {
                echo "# Task: $task"
                echo "**Project:** $name"
                echo "**Created:** $(date +%Y-%m-%d)"
                if [[ -n "$task_url" ]]; then
                    echo "**Source:** $task_url"
                fi
                echo ""
                echo "## Context"
                echo "<!-- Claude fills this after fetching from source -->"
                echo ""
                echo "## Objective"
                echo "<!-- Describe what needs to be done -->"
                echo ""
                echo "## Decisions"
                echo "<!-- Claude and you log important decisions here -->"
                echo ""
                echo "## Status"
                echo "- [ ] Pending"
                echo ""
                echo "## Notes"
                echo "<!-- Findings, context, references -->"
            } > "$notes_file"
        fi

        # ── Fetch external context before the init prompt is built ────────
        local context_fetched=false
        _context_fetch_for_task "$task_source" "$task_url" "$notes_file" && context_fetched=true

        # ── Shared context (per-project, visible to all worktrees) ────────
        local shared_context="$CW_HOME/sessions/$name/SHARED_CONTEXT.md"
        if [[ ! -f "$shared_context" ]]; then
            {
                echo "# Shared Context: $name"
                echo "**Project:** $name"
                echo ""
                echo "## Cross-Task Notes"
                echo "<!-- Notes visible to all active worktrees for this project -->"
                echo "<!-- Update this when you discover something relevant to other tasks -->"
                echo ""
                echo "## Decisions"
                echo "<!-- Architecture decisions, conventions, important context -->"
                echo ""
                echo "## Known Issues"
                echo "<!-- Bugs, tech debt, things to watch out for -->"
            } > "$shared_context"
        fi

        local cw_worktree=false wt_branch=""
        # claude keeps its legacy agent-driven worktree setup for backward compatibility
        if [[ "$CW_HARNESS" != "claude" ]]; then
            local wt_start="$base_branch"
            _CW_WT_WHY="gh could not resolve the pull request's branch"
            if wt_branch=$(_work_branch "$task" "$task_source" "$task_url"); then
                [[ "$task_source" == "github" && "$task_url" == *"/pull/"* ]] && wt_start="origin/$wt_branch"
                _work_worktree_create "$path" "$wt_dir" "$wt_branch" "$wt_start" "$notes_file" "$shared_context" \
                    && cw_worktree=true
            fi
            $cw_worktree || _warn "Could not create the worktree ($_CW_WT_WHY) — falling back to agent-driven setup"
        fi

        # Build initial prompt for Claude based on source
        local init_prompt=""
        # step N text + the following step's number, or "" when context was already fetched
        local _fill_linear="" _fill_notion="" _fill_issue="" _fill_pr="" _after_fill=7 _after_fill_pr=8
        if ! $context_fetched; then
            _fill_linear="
7. Fill in the TASK_NOTES.md Context section with the issue details (title, description, acceptance criteria, priority). If there are comments, include a summary of relevant decisions or clarifications."
            _fill_notion="
7. Fill in the TASK_NOTES.md Context section with the page content."
            _fill_issue="
7. Fill in the TASK_NOTES.md Context section with the issue details."
            _fill_pr="
8. Fill in the TASK_NOTES.md Context section with the PR details."
            _after_fill=8
            _after_fill_pr=9
        fi
        # a harness without MCP is pointed at TASK_NOTES.md, never at an MCP tool
        _harness_load "$CW_HARNESS" || return 1
        local _linear_head="Fetch Linear issue $task using the Linear MCP (get_issue tool). Also fetch the issue comments (list_comments tool) to check for discussion, decisions, or additional context.

IMPORTANT: Use the git branch name from the Linear issue response (the branchName field) for the git branch. Do NOT use the issue ID ($task) as the branch name."
        local _notion_lead="Fetch this Notion page using the Notion MCP: $task_url"
        local _issue_lead="Fetch this GitHub issue using gh or the GitHub MCP: $task_url"
        local _pr_lead=""
        if ! harness_supports mcp; then
            local _read_notes="Read it first: it is the source of truth for this task."
            if $context_fetched; then
                _linear_head="The Linear issue $task has already been fetched into $notes_file. $_read_notes

IMPORTANT: Use the git branch name from the Branch line in TASK_NOTES.md for the git branch. Do NOT use the issue ID ($task) as the branch name."
                _notion_lead="The Notion page $task_url has already been fetched into $notes_file. $_read_notes"
                _issue_lead="The GitHub issue $task_url has already been fetched into $notes_file. $_read_notes"
                _pr_lead="The PR details have already been fetched into $notes_file. $_read_notes

"
            else
                _linear_head="The Linear issue $task ($task_url) could not be fetched: no LINEAR_API_KEY is configured and this harness has no Linear MCP. Ask the user for the issue details, including its git branch name, before starting.

IMPORTANT: Use the git branch name the user gives you for the git branch. If there is none, use task/$task."
                _notion_lead="The Notion page $task_url could not be fetched: no NOTION_TOKEN is configured and this harness has no Notion MCP. Ask the user for the page content before starting."
                _issue_lead="Fetch this GitHub issue using gh: $task_url"
            fi
        fi
        if [[ "$task_source" == "linear" ]]; then
            init_prompt="$_linear_head

Set up the workspace using the Linear branch name:
1. Run: git fetch origin
2. If the Linear branch already exists locally, delete it: git branch -D <linear_branch_name> (ignore errors)
3. Create a worktree using the Linear branch name: git worktree add .tasks/$task -b <linear_branch_name> $base_branch
4. Symlink notes: ln -sf $notes_file .tasks/$task/TASK_NOTES.md
5. Symlink .env if it exists in repo root: [ -f .env ] && ln -sf \"\$(pwd)/.env\" .tasks/$task/.env
6. Symlink .claude/ if it exists in repo root but not in worktree: [ -d .claude ] && [ ! -d .tasks/$task/.claude ] && ln -sf \"\$(pwd)/.claude\" .tasks/$task/.claude$_fill_linear
$_after_fill. Then start working from the .tasks/$task/ directory.

Source URL: $task_url"
        elif [[ "$task_source" == "notion" ]]; then
            init_prompt="$_notion_lead
Then:
1. Run: git fetch origin
2. If branch task/$task exists locally, delete it: git branch -D task/$task (ignore errors)
3. Create a worktree from $base_branch: git worktree add .tasks/$task -b task/$task $base_branch
4. Symlink notes: ln -sf $notes_file .tasks/$task/TASK_NOTES.md
5. Symlink .env if it exists in repo root: [ -f .env ] && ln -sf \"\$(pwd)/.env\" .tasks/$task/.env
6. Symlink .claude/ if it exists in repo root but not in worktree: [ -d .claude ] && [ ! -d .tasks/$task/.claude ] && ln -sf \"\$(pwd)/.claude\" .tasks/$task/.claude$_fill_notion
$_after_fill. Then start working from the .tasks/$task/ directory."
        elif [[ "$task_source" == "github" ]] && [[ "$task_url" == *"/pull/"* ]]; then
            local _pr_num
            _pr_num=$(echo "$task_url" | grep -oE '[0-9]+$')
            init_prompt="${_pr_lead}Set up the workspace for GitHub PR #$_pr_num ($task_url):
1. Run: git fetch origin
2. Get the PR branch name: \`gh pr view $_pr_num --json headRefName -q .headRefName\`
3. If the PR branch already exists locally, delete it: \`git branch -D <pr_branch>\` (ignore errors)
4. Create a worktree from the PR's remote branch: \`git worktree add .tasks/$task -b <pr_branch> origin/<pr_branch>\`
   IMPORTANT: Use \`origin/<pr_branch>\` as the start point, NOT $base_branch — you need the PR's actual commits.
5. Symlink notes: ln -sf $notes_file .tasks/$task/TASK_NOTES.md
6. Symlink .env if it exists in repo root: [ -f .env ] && ln -sf \"\$(pwd)/.env\" .tasks/$task/.env
7. Symlink .claude/ if it exists in repo root but not in worktree: [ -d .claude ] && [ ! -d .tasks/$task/.claude ] && ln -sf \"\$(pwd)/.claude\" .tasks/$task/.claude$_fill_pr
$_after_fill_pr. Then start working from the .tasks/$task/ directory."
        elif [[ "$task_source" == "github" ]]; then
            init_prompt="$_issue_lead
Then:
1. Run: git fetch origin
2. If branch task/$task exists locally, delete it: git branch -D task/$task (ignore errors)
3. Create a worktree from $base_branch: git worktree add .tasks/$task -b task/$task $base_branch
4. Symlink notes: ln -sf $notes_file .tasks/$task/TASK_NOTES.md
5. Symlink .env if it exists in repo root: [ -f .env ] && ln -sf \"\$(pwd)/.env\" .tasks/$task/.env
6. Symlink .claude/ if it exists in repo root but not in worktree: [ -d .claude ] && [ ! -d .tasks/$task/.claude ] && ln -sf \"\$(pwd)/.claude\" .tasks/$task/.claude$_fill_issue
$_after_fill. Then start working from the .tasks/$task/ directory."
        else
            # No URL — just a branch/task name
            # Check if Forge pre-wrote a description in TASK_NOTES.md
            local prewritten_desc=""
            if [[ -f "$notes_file" ]]; then
                prewritten_desc=$(sed -n '/^## Description$/,/^## /{ /^## /d; p; }' "$notes_file" | sed '/^$/d')
            fi

            if [[ -n "$prewritten_desc" ]]; then
                init_prompt="Task description:
$prewritten_desc

Set up the workspace:
1. Run: git fetch origin
2. If branch $task exists locally, delete it: git branch -D $task (ignore errors)
3. Create a worktree from $base_branch: git worktree add .tasks/$task -b $task $base_branch
4. Symlink notes: ln -sf $notes_file .tasks/$task/TASK_NOTES.md
5. Symlink .env if it exists in repo root: [ -f .env ] && ln -sf \"\$(pwd)/.env\" .tasks/$task/.env
6. Symlink .claude/ if it exists in repo root but not in worktree: [ -d .claude ] && [ ! -d .tasks/$task/.claude ] && ln -sf \"\$(pwd)/.claude\" .tasks/$task/.claude
7. If there is a TASK_NOTES.md in .tasks/$task/, read it for context.
8. Then start working from the .tasks/$task/ directory."
            else
                init_prompt="Set up the workspace:
1. Run: git fetch origin
2. If branch $task exists locally, delete it: git branch -D $task (ignore errors)
3. Create a worktree from $base_branch: git worktree add .tasks/$task -b $task $base_branch
4. Symlink notes: ln -sf $notes_file .tasks/$task/TASK_NOTES.md
5. Symlink .env if it exists in repo root: [ -f .env ] && ln -sf \"\$(pwd)/.env\" .tasks/$task/.env
6. Symlink .claude/ if it exists in repo root but not in worktree: [ -d .claude ] && [ ! -d .tasks/$task/.claude ] && ln -sf \"\$(pwd)/.claude\" .tasks/$task/.claude
7. If there is a TASK_NOTES.md in .tasks/$task/, read it for context.
8. Then start working from the .tasks/$task/ directory."
            fi
        fi

        # a non-claude fallback prompt attaches an existing branch instead of deleting it
        if [[ "$CW_HARNESS" != "claude" ]] && ! $cw_worktree; then
            init_prompt=$(CW_P="$init_prompt" CW_T="$task" python3 -c '
import os, re
t = os.environ["CW_T"]
def attach(m):
    n, what, branch = m.group(1), m.group(2), m.group(3)
    return (f"{n}. If {what} exists locally, do not delete or reset it: attach the worktree to it "
            f"with `git worktree add .tasks/{t} {branch}` and skip step {int(n) + 1}.")
step = r"^(\d+)\. If (.+?) exists locally, delete it: `?git branch -D (\S+?)`? \(ignore errors\)$"
print(re.sub(step, attach, os.environ["CW_P"], flags=re.M), end="")')
        fi

        # a worktree cw already created gets a prompt with no setup steps in it
        if $cw_worktree; then
            local _lead="" _fill="" _read="Read TASK_NOTES.md for context."
            case "$task_source" in
                linear)
                    if harness_supports mcp; then
                        _lead="Fetch Linear issue $task using the Linear MCP (get_issue tool). Also fetch the issue comments (list_comments tool) to check for discussion, decisions, or additional context."
                    elif $context_fetched; then
                        _lead="The Linear issue $task has already been fetched into $notes_file. Read it first: it is the source of truth for this task."
                    else
                        _lead="The Linear issue $task ($task_url) could not be fetched: no LINEAR_API_KEY is configured and this harness has no Linear MCP. Ask the user for the issue details before starting."
                    fi
                    _fill="the issue details (title, description, acceptance criteria, priority) and a summary of any relevant comments" ;;
                notion) _lead="$_notion_lead"; _fill="the page content" ;;
                github)
                    if [[ "$task_url" == *"/pull/"* ]]; then
                        _lead="This task is GitHub PR #$_pr_num: $task_url"
                        [[ -n "$_pr_lead" ]] && _lead="$_lead
The PR details have already been fetched into $notes_file. Read it first: it is the source of truth for this task."
                        _fill="the PR details"
                    else
                        _lead="$_issue_lead"; _fill="the issue details"
                    fi ;;
                *)
                    [[ -n "${prewritten_desc:-}" ]] && _lead="Task description:
$prewritten_desc" ;;
            esac
            [[ -n "$_fill" ]] && _read=""
            [[ -n "$_fill" ]] && ! $context_fetched && _read="Fill in the Context section of TASK_NOTES.md with $_fill."
            init_prompt="${_lead:+$_lead

}The workspace is already set up. You are in this task's git worktree, $wt_dir, on branch $wt_branch. Work only in this directory, and do not create another worktree or branch.
TASK_NOTES.md in the worktree links to $notes_file.${_read:+
$_read}"
        fi

        # /simplify is a Claude Code command; other harnesses get the same ask in plain words
        local _quality_step="When you finish implementing the task (before committing), run /simplify to review the code for reuse, quality, and efficiency. Fix any issues found before considering the task done."
        harness_supports slash_commands || _quality_step="When you finish implementing the task (before committing), review your own changes for reuse, quality, and efficiency. Fix any issues found before considering the task done."

        local _shared_step="Also symlink shared context: ln -sf $shared_context .tasks/$task/SHARED_CONTEXT.md
If SHARED_CONTEXT.md exists in the worktree, read it for cross-task context from other worktrees."
        $cw_worktree && _shared_step="SHARED_CONTEXT.md in the worktree links to $shared_context. Read it for cross-task context from other worktrees."
        init_prompt="$init_prompt

$_shared_step
When you discover something relevant to other tasks (schema changes, API changes, conventions), update SHARED_CONTEXT.md.

IMPORTANT — Project rules: Before writing any code, read the project's CLAUDE.md at the worktree root if it exists. Also check .claude/rules/ for coding rules (e.g. backend.md, frontend.md, tests.md) — these have glob patterns in their frontmatter that specify which files they apply to. Follow all coding rules, conventions, and restrictions defined in these files when writing code.

IMPORTANT — Code quality: $_quality_step"

        # ── Workflow template ─────────────────────────────────────────────
        if [[ -n "$workflow" ]]; then
            local wf_file="$CW_HOME/templates/workflows/$workflow.md"
            if [[ -f "$wf_file" ]]; then
                init_prompt="$init_prompt

Follow this workflow:
$(cat "$wf_file")"
                _dim "  Using workflow: $workflow"
            else
                _warn "Workflow '$workflow' not found. Available: $(ls "$CW_HOME/templates/workflows/" 2>/dev/null | sed 's/\.md$//g' | tr '\n' ' ')"
            fi
        fi

        # ── Work context (init): global first, then the account's ────────
        local init_tpl init_ctx
        for init_tpl in "$CW_HOME/templates/work_init.md" "$(_account_root "$account")/templates/work_init.md"; do
            [[ -f "$init_tpl" ]] || continue
            init_ctx=$(cat "$init_tpl")
            init_ctx="${init_ctx//\$\{task\}/$task}"
            init_ctx="${init_ctx//\$\{project\}/$name}"
            init_ctx="${init_ctx//\$\{branch\}/$task}"
            init_prompt="$init_prompt

$init_ctx"
            if [[ "$init_tpl" == "$CW_HOME/templates/work_init.md" ]]; then
                _dim "  Work context: global"
            else
                _dim "  Account context: $account"
            fi
        done

        # ── Start instructions (project's, else account's) ───────────────
        local start_text start_hash
        start_text=$(_start_instructions_text "$account" "$name" "$task" "$task")
        start_hash=$(_start_instructions_hash "$account" "$name")
        if [[ -n "$start_text" ]]; then
            init_prompt="$init_prompt

$start_text"
            _dim "  Start instructions: $(_start_instructions_file "$account" "$name")"
        fi

        # Exclude .tasks from git (but DON'T pre-create the task dir — worktree needs it empty)
        mkdir -p "$path/.tasks"
        local proj_git_dir
        # the project's own shared git dir, whichever directory cw was run from
        proj_git_dir=$(cd "$path" && d=$(git rev-parse --git-common-dir 2>/dev/null) && cd "$d" && pwd) || true
        if [[ -n "$proj_git_dir" ]]; then
            local proj_exclude="$proj_git_dir/info/exclude"
            mkdir -p "$(dirname "$proj_exclude")" 2>/dev/null || true
            grep -q ".tasks" "$proj_exclude" 2>/dev/null || echo ".tasks" >> "$proj_exclude"
            grep -q "TASK_NOTES.md" "$proj_exclude" 2>/dev/null || echo "TASK_NOTES.md" >> "$proj_exclude"
            grep -q "SHARED_CONTEXT.md" "$proj_exclude" 2>/dev/null || echo "SHARED_CONTEXT.md" >> "$proj_exclude"
        fi

        # Save session
        CW_S_PROJECT="$name" CW_S_TASK="$task" CW_S_ACCOUNT="$account" CW_S_WORKFLOW="$workflow" \
        CW_S_WORKTREE="$wt_dir" CW_S_NOTES="$notes_file" CW_S_SOURCE="$task_source" \
        CW_S_SOURCE_URL="$task_url" CW_S_MODEL="$model" CW_S_HARNESS="$harness" \
        CW_S_PROVIDER="$provider" CW_S_BASE="$base_branch" CW_S_META="$session_meta" CW_S_START_HASH="$start_hash" python3 - <<'PYEOF'
import json, os
from datetime import datetime, timezone
e = os.environ
meta = {
    'project': e['CW_S_PROJECT'], 'task': e['CW_S_TASK'], 'type': 'task',
    'account': e['CW_S_ACCOUNT'], 'workflow': e['CW_S_WORKFLOW'],
    'worktree': e['CW_S_WORKTREE'], 'notes': e['CW_S_NOTES'],
    'source': e['CW_S_SOURCE'], 'source_url': e['CW_S_SOURCE_URL'],
    'base_branch': e['CW_S_BASE'],
    'model': e['CW_S_MODEL'],
    'harness': e['CW_S_HARNESS'],
    'harness_session_id': '',
    'provider': e['CW_S_PROVIDER'],
    'status': 'active',
    'created': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    'last_opened': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    'opens': 1,
    'start_hash': e['CW_S_START_HASH']
}
with open(e['CW_S_META'], 'w') as f: json.dump(meta, f, indent=2)
PYEOF

        _link_account_skills "$account" "$(_account_root "$account")"

    else
        _log "Resuming task: ${C}$name${NC} task=${Y}$task${NC}"
        _dim "  Model: ${model:-$harness default}"
        _session_touch "$session_meta" "$model_override"
    fi

    # ── Run Claude ──────────────────────────────────────────────────────
    # If worktree exists, open there. Otherwise project root.
    local open_dir="$path"
    [[ -d "$wt_dir" ]] && open_dir="$wt_dir"

    cd "$open_dir"
    _set_tab_title "$task - $name"

    export CW_PROJECT="$name" CW_TASK="$task" CW_TASK_TYPE="task" CW_ACCOUNT="$account"

    # ── Agent teams ────────────────────────────────────────────────────
    local team_env=""
    if $team_flag; then
        _harness_load "$CW_HARNESS" || return 1
        if harness_supports agent_teams; then
            team_env="CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1"
            _log "Agent teams ${G}enabled${NC}"
        else
            _degrade agent_teams "Agent teams not supported — running without a team" || true
        fi
    fi

    if $is_new && [[ -n "$init_prompt" ]]; then
        # Append team instructions to init prompt if --team
        if $team_flag && [[ -n "$team_prompt" ]]; then
            init_prompt="$init_prompt

After setting up the workspace, create an agent team for this task:
$team_prompt"
        elif $team_flag; then
            init_prompt="$init_prompt

After setting up the workspace, analyze the task scope and create an agent team to work on it in parallel. Split the work into logical domains (e.g. backend, frontend, tests) and spawn teammates accordingly."
        fi

        local session_name="$account/$name/$task"

        local prompt_file="$session_dir/init_prompt.txt"
        # Comment-style rule appended here, right before the write, so it
        # stays the last thing the agent reads regardless of earlier blocks.
        init_prompt="$init_prompt

MANDATORY — Comment & notes style: Keep every comment to a single short line. Never write multi-line comment blocks or docstring-style explanations. This applies both to comments in code and to notes you write in TASK_NOTES.md or any task file. Comments must never reference task IDs, branch names, or GitHub/Linear issue or PR numbers — that context belongs in the PR description, not in the code. This rule is not optional; follow it in every file you touch."
        printf '%s' "$init_prompt" > "$prompt_file"
        CW_HARNESS_DIR="$acct_dir" CW_SESSION_NAME="$session_name" CW_MODEL="$model" CW_PROVIDER="$provider"
        CW_TEAM_ENV="$team_env" CW_PROMPT="$(cat "$prompt_file")" CW_NOTES_FILE="$notes_file"
        _harness_load "$CW_HARNESS" || return 1
        _harness_context
        _harness_launch || { [[ -n "${_CW_LAUNCH_REFUSED:-}" ]] && return 1; }
        _record_harness_ref "$session_meta"
    elif ! $is_new; then
        # ── Resume context (worktree + branch awareness) ─────────────
        local current_branch=""
        if [[ -d "$wt_dir" ]]; then
            current_branch=$(cd "$wt_dir" && git rev-parse --abbrev-ref HEAD 2>/dev/null) || true
        fi

        local resume_msg="Resuming task **$task** (project: **$name**).
Your worktree is: \`$wt_dir\`
Your feature branch is: \`${current_branch:-$task}\`
IMPORTANT: Verify you are in the worktree directory and on the correct feature branch before making any changes. If not, \`cd $wt_dir\` and \`git checkout ${current_branch:-$task}\`."

        # ── Account-specific resume template ─────────────────────────
        local acct_resume_tpl="$(_account_root "$account")/templates/work_resume.md"
        if [[ -f "$acct_resume_tpl" ]]; then
            local acct_resume
            acct_resume=$(cat "$acct_resume_tpl")
            acct_resume="${acct_resume//\$\{task\}/$task}"
            acct_resume="${acct_resume//\$\{project\}/$name}"
            acct_resume="${acct_resume//\$\{branch\}/$current_branch}"
            resume_msg="$resume_msg

$acct_resume"
            _dim "  Resume context: $account"
        fi

        # ── Start instructions: again only when they changed ─────────
        local start_text start_hash seen_hash fresh_start_text
        start_text=$(_start_instructions_text "$account" "$name" "$task" "${current_branch:-$task}")
        fresh_start_text="$start_text"
        start_hash=$(_start_instructions_hash "$account" "$name")
        seen_hash=$(_session_field "$session_meta" start_hash) || seen_hash=""
        if [[ "$start_hash" != "$seen_hash" ]]; then
            if [[ -n "$start_text" ]]; then
                resume_msg="$resume_msg

The start instructions for this project changed since this session began. These replace the earlier ones:

$start_text"
                fresh_start_text=""
            else
                resume_msg="$resume_msg

The start instructions this session began with were removed. Ignore them from now on."
            fi
            _session_set_start_hash "$session_meta" "$start_hash"
            _dim "  Start instructions changed"
        fi

        local session_name="$account/$name/$task"

        # Try to resume named session; fall back to --continue, then start fresh
        CW_HARNESS_DIR="$acct_dir" CW_SESSION_NAME="$session_name" CW_MODEL="$model" CW_PROVIDER="$provider"
        CW_TEAM_ENV="$team_env" CW_PROMPT="$resume_msg" CW_START_TEXT="$fresh_start_text"
        CW_SESSION_REF="$(_read_harness_ref "$session_meta")"
        CW_NOTES_FILE="$notes_file" CW_CONTINUE_LAST_SAFE=""
        # only the task's own worktree, already used by this session, holds nothing but ours
        if [[ "$open_dir" == "$wt_dir" && "$(_session_field "$session_meta" harness_workdir)" == "$wt_dir" ]]; then
            CW_CONTINUE_LAST_SAFE=1
        fi
        _harness_load "$CW_HARNESS" || return 1
        _harness_context
        _harness_resume || { [[ -n "${_CW_LAUNCH_REFUSED:-}" ]] && return 1; }
        _record_harness_ref "$session_meta"
    else
        local session_name="$account/$name/$task"
        CW_HARNESS_DIR="$acct_dir" CW_SESSION_NAME="$session_name" CW_MODEL="$model" CW_PROVIDER="$provider"
        CW_TEAM_ENV="$team_env" CW_PROMPT=""
        if $team_flag && [[ -n "$team_prompt" ]]; then
            CW_PROMPT="Create an agent team for this task: $team_prompt"
        fi
        _harness_load "$CW_HARNESS" || return 1
        _harness_context
        _harness_launch || { [[ -n "${_CW_LAUNCH_REFUSED:-}" ]] && return 1; }
        _record_harness_ref "$session_meta"
    fi

    unset CW_PROJECT CW_TASK CW_TASK_TYPE CW_ACCOUNT
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) WORK $name task=$task account=$account" >> "$CW_SESSIONS_LOG"
}

# ════════════════════════════════════════════════════════════════════════════
# SPACES — Show all active spaces
# ════════════════════════════════════════════════════════════════════════════
cmd_spaces() {
    local filter="" json_out=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --json) json_out=true; shift ;;
            *) filter="$1"; shift ;;
        esac
    done

    if $json_out; then
        _spaces_json "$filter"
        return 0
    fi

    local sessions_dir="$CW_HOME/sessions"

    echo -e "\n${BOLD}Active spaces${NC}\n"

    if [[ ! -d "$sessions_dir" ]]; then
        echo -e "  ${DIM}No active spaces${NC}\n"
        return
    fi

    # Single python3 call reads ALL session.json files at once
    local output
    output=$(python3 - "$sessions_dir" "$filter" "$CW_REGISTRY" << 'PYEOF'
import json, os, sys
sessions_dir = sys.argv[1]
filter_proj = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else ""
registry = sys.argv[3] if len(sys.argv) > 3 else ""

# Load registry for account info
reg = {}
try:
    with open(registry) as f: reg = json.load(f)
except: pass

NC="\033[0m"; C="\033[0;36m"; Y="\033[1;33m"; DIM="\033[2m"
found = False

for proj in sorted(os.listdir(sessions_dir)):
    proj_dir = os.path.join(sessions_dir, proj)
    if not os.path.isdir(proj_dir): continue
    if filter_proj and proj != filter_proj: continue

    spaces = []
    # Walk recursively to find session.json (task names with slashes create nested dirs)
    for root, dirs, files in os.walk(proj_dir):
        if "session.json" not in files: continue
        meta_file = os.path.join(root, "session.json")
        try:
            with open(meta_file) as f: m = json.load(f)
        except: continue
        if m.get("status") != "active": continue

        stype = m.get("type", "?")
        opens = m.get("opens", 0)
        last = m.get("last_opened", "?")[:10]
        harness = m.get("harness") or "claude"
        provider = m.get("provider") or "native"
        model = m.get("model") or ""
        proj_acct = reg.get(proj, {}).get("account", "")
        acct = m.get("account") or proj_acct

        if stype == "task":
            sid = m.get("task", "?")
            label = f"task: {sid}"
            cmd = f"cw work {proj} {sid}"
        elif stype == "review":
            sid = m.get("pr", "?")
            label = f"review: PR #{sid}"
            cmd = f"cw review {proj} {sid}"
        else: continue
        # name the account whenever it is not the one the project would pick
        if acct and acct != proj_acct:
            cmd = f"{cmd} --account {acct}"

        label_extra = harness
        if provider and provider != "native":
            label_extra = f"{harness} · {model or provider}"
        if acct and acct != proj_acct:
            label_extra = f"{label_extra}  @{acct}"
        spaces.append((label, opens, last, cmd, label_extra))

    if spaces:
        acct = reg.get(proj, {}).get("account", "")
        print(f"  {C}{proj}{NC}  {DIM}({acct}){NC}")
        for label, opens, last, cmd, label_extra in spaces:
            print(f"    {Y}{label}{NC}  {DIM}({opens}x, {last}){NC}  {label_extra}")
            print(f"      {DIM}resume:{NC} {cmd}")
            print(f"      {DIM}close:{NC}  {cmd} --done")
        print()
        found = True

if not found:
    print(f"  {DIM}No active spaces{NC}\n")
PYEOF
    )
    echo -e "$output"
    echo -e "  ${DIM}Close all for a project: cw work <proy> --task <t> --done${NC}"
    echo -e "  ${DIM}                            cw review <proy> --pr <n> --done${NC}\n"
}

# builds the machine-readable spaces payload as a single json object
_spaces_json() {
    local filter="$1"
    local sessions_dir="$CW_HOME/sessions"
    python3 - "$sessions_dir" "$filter" "$CW_REGISTRY" <<'PYEOF'
import json, os, sys

sessions_dir, filter_proj, registry = sys.argv[1], sys.argv[2], sys.argv[3]

reg = {}
try:
    with open(registry) as f: reg = json.load(f)
except Exception: pass

spaces = []
if os.path.isdir(sessions_dir):
    for proj in sorted(os.listdir(sessions_dir)):
        proj_dir = os.path.join(sessions_dir, proj)
        if not os.path.isdir(proj_dir): continue
        if filter_proj and proj != filter_proj: continue
        # Walk recursively to find session.json (task names with slashes create nested dirs)
        for root, dirs, files in os.walk(proj_dir):
            dirs.sort()
            if "session.json" not in files: continue
            meta_file = os.path.join(root, "session.json")
            try:
                with open(meta_file) as f: m = json.load(f)
            except Exception: continue
            if m.get("status") != "active": continue

            stype = m.get("type", "?")
            if stype == "task":
                sid = m.get("task", "?")
                resume = f"cw work {proj} {sid}"
            elif stype == "review":
                sid = m.get("pr", "?")
                resume = f"cw review {proj} {sid}"
            else:
                continue
            proj_acct = reg.get(proj, {}).get("account", "")
            acct = m.get("account") or proj_acct
            # name the account whenever it is not the one the project would pick
            if acct and acct != proj_acct:
                resume = f"{resume} --account {acct}"

            spaces.append({
                "project": proj,
                "account": acct,
                "type": stype,
                "id": sid,
                "harness": m.get("harness") or "claude",
                "provider": m.get("provider") or "native",
                "model": m.get("model") or None,
                "opens": m.get("opens", 0),
                "last_opened": m.get("last_opened", ""),
                "worktree": m.get("worktree", ""),
                "resume": resume,
                "close": f"{resume} --done",
            })

print(json.dumps({"schema": 1, "spaces": spaces}))
PYEOF
}

# ── Shared: close space ──────────────────────────────────────────────────
_space_done() {
    local name="$1" id="$2" type="$3" path="$4" wt_dir="$5" session_dir="$6"

    _log "Closing $type: ${C}$name${NC} ${Y}$id${NC}"

    # Remove worktree
    if [[ -d "$wt_dir" ]]; then
        (cd "$path" && git worktree remove "$wt_dir" --force 2>/dev/null) || {
            rm -rf "$wt_dir"
            (cd "$path" && git worktree prune 2>/dev/null) || true
        }
        _log "Worktree removed"
    fi

    # Clean up parent dir if empty
    local parent_dir="$(dirname "$wt_dir")"
    [[ -d "$parent_dir" ]] && rmdir "$parent_dir" 2>/dev/null || true

    # Update session
    if [[ -f "$session_dir/session.json" ]]; then
        _session_close "$session_dir/session.json"
    fi

    # Clean up account skill symlinks (both target and source dirs, in case
    # the source got polluted by an earlier buggy run)
    for link in "$HOME/.claude/skills"/acct--*; do
        [[ -L "$link" ]] && rm -f "$link"
    done
    for acct_dir in "$CW_HOME/accounts"/*/; do
        [[ -d "$acct_dir/skills" ]] || continue
        for link in "$acct_dir/skills"/acct--*; do
            [[ -L "$link" ]] && rm -f "$link"
        done
    done

    _log "${G}$type $id closed${NC}"
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) DONE $name $type=$id" >> "$CW_SESSIONS_LOG"
}

# ── Stale worktree detection ─────────────────────────────────────────────
_stale_days_threshold() { echo "${CW_STALE_DAYS:-7}"; }

# Returns stale sessions as lines: project|id|type|worktree|session_dir|days_old
_find_stale_spaces() {
    local threshold; threshold=$(_stale_days_threshold)
    local sessions_dir="$CW_HOME/sessions"
    [[ -d "$sessions_dir" ]] || return

    local now; now=$(date +%s)

    # Single python3 call scans all sessions at once
    python3 - "$sessions_dir" "$threshold" "$now" << 'PYEOF'
import json, os, sys
from datetime import datetime, timezone
sessions_dir = sys.argv[1]
threshold = int(sys.argv[2])
now = int(sys.argv[3])

for proj in os.listdir(sessions_dir):
    proj_dir = os.path.join(sessions_dir, proj)
    if not os.path.isdir(proj_dir): continue
    # Walk recursively to find session.json (task names with slashes create nested dirs)
    for root, dirs, files in os.walk(proj_dir):
        if "session.json" not in files: continue
        space_dir = root
        meta_file = os.path.join(space_dir, "session.json")
        try:
            with open(meta_file) as f: m = json.load(f)
        except: continue
        if m.get("status") != "active": continue
        last = m.get("last_opened", m.get("created", ""))
        if not last: continue
        try:
            ts = datetime.fromisoformat(last.replace("Z", "+00:00"))
            age = (now - int(ts.timestamp())) // 86400
        except: continue
        if age >= threshold:
            sid = m.get("task") or m.get("pr", "?")
            stype = m.get("type", "?")
            wt = m.get("worktree", "")
            print(f"{proj}|{sid}|{stype}|{wt}|{space_dir}|{age}")
PYEOF
}

# Warn about stale worktrees (called from cmd_work)
_check_stale_worktrees() {
    local stale; stale=$(_find_stale_spaces)
    [[ -z "$stale" ]] && return

    local count; count=$(echo "$stale" | wc -l | tr -d ' ')
    local threshold; threshold=$(_stale_days_threshold)
    _warn "${Y}$count${NC} stale space(s) older than ${Y}${threshold}d${NC} — run ${C}cw clean${NC} to review"
}

# ── Clean command ────────────────────────────────────────────────────────
cmd_clean() {
    local dry_run=false force=false days=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run|-n) dry_run=true; shift ;;
            --force|-f)   force=true; shift ;;
            --days|-d)    days="$2"; shift 2 ;;
            *) shift ;;
        esac
    done

    [[ -n "$days" ]] && export CW_STALE_DAYS="$days"

    local threshold; threshold=$(_stale_days_threshold)
    _log "Looking for spaces inactive >${Y}${threshold}d${NC}..."

    local stale; stale=$(_find_stale_spaces)
    if [[ -z "$stale" ]]; then
        _log "${G}No stale spaces found${NC}"
        return
    fi

    echo ""
    local count=0
    while IFS='|' read -r proj sid stype wt sdir age; do
        local label="$stype: $sid"
        local wt_exists="yes"
        [[ -d "$wt" ]] || wt_exists="no"
        echo -e "  ${C}$proj${NC}  ${Y}$label${NC}  ${DIM}(${age}d old, worktree=${wt_exists})${NC}"
        count=$((count + 1))
    done <<< "$stale"
    echo ""

    if $dry_run; then
        _log "Dry run: ${Y}$count${NC} space(s) would be cleaned"
        return
    fi

    if ! $force; then
        echo -n -e "${G}[cw]${NC} Close all ${Y}$count${NC} stale space(s)? [y/N] "
        local reply; read -r reply
        [[ "$reply" =~ ^[Yy] ]] || { _log "Aborted"; return; }
    fi

    local closed=0
    while IFS='|' read -r proj sid stype wt sdir age; do
        local path=""
        local pj; pj=$(_get_project "$proj" 2>/dev/null) && path=$(_get_field "$pj" path "")
        if [[ -z "$path" ]]; then
            _warn "Project ${C}$proj${NC} not found in registry, skipping $stype $sid"
            continue
        fi
        _space_done "$proj" "$sid" "$stype" "$path" "$wt" "$sdir"
        closed=$((closed + 1))
    done <<< "$stale"

    _log "${G}Cleaned $closed${NC} stale space(s)"
}

# ── Shared: list by type ─────────────────────────────────────────────────
_spaces_list() {
    local filter="$1" type_filter="$2"
    local sessions_dir="$CW_HOME/sessions"

    if [[ ! -d "$sessions_dir" ]]; then
        echo -e "  ${DIM}No active spaces${NC}"
        return
    fi

    # Single python3 call for all sessions
    local output
    output=$(python3 - "$sessions_dir" "$filter" "$type_filter" << 'PYEOF'
import json, os, sys
sessions_dir = sys.argv[1]
filter_proj = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else ""
type_filter = sys.argv[3] if len(sys.argv) > 3 and sys.argv[3] else ""

NC="\033[0m"; C="\033[0;36m"; Y="\033[1;33m"; DIM="\033[2m"

for proj in sorted(os.listdir(sessions_dir)):
    proj_dir = os.path.join(sessions_dir, proj)
    if not os.path.isdir(proj_dir): continue
    if filter_proj and proj != filter_proj: continue
    # Walk recursively to find session.json (task names with slashes create nested dirs)
    for root, dirs, files in os.walk(proj_dir):
        dirs.sort()
        if "session.json" not in files: continue
        meta_file = os.path.join(root, "session.json")
        try:
            with open(meta_file) as f: m = json.load(f)
        except: continue
        if type_filter and m.get("type") != type_filter: continue
        if m.get("status") != "active": continue
        sid = m.get("task", "") or m.get("pr", "?")
        opens = m.get("opens", 0)
        harness = m.get("harness") or "claude"
        print(f"  {C}{proj}{NC}  {Y}{sid}{NC}  {DIM}({opens}x){NC}  {harness}")
PYEOF
    )
    [[ -n "$output" ]] && echo -e "$output"
}

# ════════════════════════════════════════════════════════════════════════════
# STATUS / DASHBOARD
# ════════════════════════════════════════════════════════════════════════════
cmd_status() {
    echo -e "\n${BOLD}CW Status${NC}\n"
    local accts=0 projs=0
    [[ -d "$CW_ACCOUNTS_DIR" ]] && accts=$(find "$CW_ACCOUNTS_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')
    [[ -f "$CW_REGISTRY" ]] && projs=$(python3 -c "import json; print(len(json.load(open('$CW_REGISTRY'))))" 2>/dev/null || echo 0)
    echo -e "  Accounts:     ${C}$accts${NC}"
    echo -e "  Projects:   ${C}$projs${NC}"

    if [[ -d "$CW_ACCOUNTS_DIR" ]]; then
        for dir in "$CW_ACCOUNTS_DIR"/*/; do
            [[ -d "$dir" ]] || continue
            local n; n=$(basename "$dir")
            local h; h="$(_account_default_harness "$n")"
            echo -e "    ${DIM}$n — $h${NC}"
        done
    fi

    # Recent sessions
    if [[ -f "$CW_SESSIONS_LOG" ]]; then
        local recent; recent=$(tail -5 "$CW_SESSIONS_LOG" 2>/dev/null)
        if [[ -n "$recent" ]]; then
            echo -e "\n  ${BOLD}Recent sessions:${NC}"
            echo "$recent" | while read -r line; do echo -e "    ${DIM}$line${NC}"; done
        fi
    fi
    echo ""
}

# ════════════════════════════════════════════════════════════════════════════
# DOCTOR — Health check
# ════════════════════════════════════════════════════════════════════════════
# records one doctor finding: level (ok, warn, issue), code, the human line, plain text, count
_doctor_add() {
    DOCTOR_RECORDS+=("$1"$'\x1f'"$2"$'\x1f'"$3"$'\x1f'"${4:-}"$'\x1f'"${5:-}")
}

# runs every doctor check once, so the human report and --json can never disagree
_doctor_checks() {
    DOCTOR_RECORDS=()

    # ── Git ──────────────────────────────────────────────────────────────
    if command -v git &>/dev/null; then
        local git_ver; git_ver=$(git --version | grep -oE '[0-9]+\.[0-9]+' | head -1)
        local major minor
        major=$(echo "$git_ver" | cut -d. -f1)
        minor=$(echo "$git_ver" | cut -d. -f2)
        if [[ $major -lt 2 ]] || [[ $major -eq 2 && $minor -lt 15 ]]; then
            _doctor_add issue git_too_old "  ${R}✗${NC} git $git_ver (need 2.15+)" "git $git_ver (need 2.15+)"
        else
            _doctor_add ok git "  ${G}✓${NC} git $git_ver"
        fi
    else
        _doctor_add issue git_missing "  ${R}✗${NC} git not found" "git not found"
    fi

    # ── Python3 ──────────────────────────────────────────────────────────
    if command -v python3 &>/dev/null; then
        local py_ver; py_ver=$(python3 --version 2>&1 | grep -oE '[0-9]+\.[0-9]+' | head -1)
        _doctor_add ok python3 "  ${G}✓${NC} python3 $py_ver"
    else
        _doctor_add issue python3_missing "  ${R}✗${NC} python3 not found" "python3 not found"
    fi

    # ── Claude CLI ───────────────────────────────────────────────────────
    if command -v claude &>/dev/null; then
        _doctor_add ok claude "  ${G}✓${NC} claude CLI found"
    else
        _doctor_add warn claude_missing "  ${Y}!${NC} claude CLI not found" "claude CLI not found"
    fi

    # ── Harness drivers ──────────────────────────────────────────────────
    local drv drv_list=""
    for drv in $(_harness_names); do
        [[ -f "$CW_HOME/harnesses/$drv.sh" ]] && drv="$drv (user)"
        drv_list="${drv_list:+$drv_list, }$drv"
    done
    _doctor_add ok harness_drivers "  ${G}✓${NC} harness drivers: ${DIM}$drv_list${NC}"

    # ── CW initialized ──────────────────────────────────────────────────
    if [[ -f "$CW_CONFIG" ]]; then
        _doctor_add ok initialized "  ${G}✓${NC} CW initialized ($CW_HOME)"
    else
        _doctor_add warn not_initialized "  ${Y}!${NC} CW not initialized — run ${C}cw init${NC}" \
            "CW not initialized — run cw init"
    fi

    # ── Accounts ─────────────────────────────────────────────────────────
    local acct_count=0 dir
    if [[ -d "$CW_ACCOUNTS_DIR" ]]; then
        for dir in "$CW_ACCOUNTS_DIR"/*/; do
            [[ -d "$dir" ]] && acct_count=$((acct_count+1))
        done
    fi
    if [[ $acct_count -gt 0 ]]; then
        _doctor_add ok accounts "  ${G}✓${NC} $acct_count account(s)"
        for dir in "$CW_ACCOUNTS_DIR"/*/; do
            [[ -d "$dir" ]] || continue
            local n; n=$(basename "$dir")
            local hstatus; hstatus="$(_account_harness_status "$n")"
            if [[ "$hstatus" == "connected" ]]; then
                _doctor_add ok account "    ${G}✓${NC} $n — authenticated"
            elif [[ "$hstatus" == "local" ]]; then
                _doctor_add ok account "    ${G}✓${NC} $n — local (no login needed)"
            elif [[ "$hstatus" == "not_installed" ]]; then
                local nh; nh="$(_account_default_harness "$n")"
                _doctor_add warn harness_not_installed \
                    "    ${Y}!${NC} $n — ${Y}$nh not installed${NC} (install the $nh CLI first)" \
                    "$n — $nh not installed (install the $nh CLI first)"
            else
                _doctor_add warn not_authenticated \
                    "    ${Y}!${NC} $n — ${Y}not authenticated${NC} (run ${C}cw launch $n${NC} then /login)" \
                    "$n — not authenticated (run cw launch $n then /login)"
            fi
        done
    else
        _doctor_add warn no_accounts "  ${Y}!${NC} No accounts — run ${C}cw account add <name>${NC}" \
            "No accounts — run cw account add <name>"
    fi

    # ── Projects ─────────────────────────────────────────────────────────
    local proj_count=0
    [[ -f "$CW_REGISTRY" ]] && proj_count=$(python3 -c "import json; print(len(json.load(open('$CW_REGISTRY'))))" 2>/dev/null || echo 0)
    if [[ "$proj_count" -gt 0 ]]; then
        _doctor_add ok projects "  ${G}✓${NC} $proj_count project(s) registered"
        local p
        while IFS= read -r p; do
            [[ -n "$p" ]] || continue
            _doctor_add warn project_path_missing "    ${Y}!${NC} $p — path missing" "$p — path missing"
        done < <(python3 -c "
import json, os
with open('$CW_REGISTRY') as f: reg = json.load(f)
for n, i in reg.items():
    if not os.path.isdir(i.get('path', '')): print(n)
" 2>/dev/null)
    else
        _doctor_add warn no_projects "  ${Y}!${NC} No projects — run ${C}cw project register${NC}" \
            "No projects — run cw project register"
    fi

    # ── Workflow templates ───────────────────────────────────────────────
    local wf_dir="$CW_HOME/templates/workflows"
    if [[ -d "$wf_dir" ]] && ls "$wf_dir"/*.md &>/dev/null; then
        local wf_count; wf_count=$(ls "$wf_dir"/*.md 2>/dev/null | wc -l | tr -d ' ')
        local wf_names; wf_names=$(ls "$wf_dir"/*.md 2>/dev/null | xargs -I{} basename {} .md | tr '\n' ' ')
        _doctor_add ok workflows "  ${G}✓${NC} $wf_count workflow(s): ${DIM}$wf_names${NC}"
    else
        _doctor_add warn no_workflows "  ${Y}!${NC} No workflow templates — run ${C}cw init${NC}" \
            "No workflow templates — run cw init"
    fi

    # ── Stack definitions ─────────────────────────────────────────────
    local stack_dir="$CW_HOME/stacks"
    if [[ -d "$stack_dir" ]] && ls "$stack_dir"/*.sh &>/dev/null; then
        local st_count; st_count=$(ls "$stack_dir"/*.sh 2>/dev/null | wc -l | tr -d ' ')
        local st_names; st_names=$(ls "$stack_dir"/*.sh 2>/dev/null | xargs -I{} basename {} .sh | tr '\n' ' ')
        _doctor_add ok stacks "  ${G}✓${NC} $st_count stack(s): ${DIM}$st_names${NC}"
    else
        _doctor_add warn no_stacks "  ${Y}!${NC} No stack definitions — run ${C}cw init${NC}" \
            "No stack definitions — run cw init"
    fi

    # ── Stale sessions ───────────────────────────────────────────────────
    local stale; stale=$(_find_stale_spaces)
    if [[ -n "$stale" ]]; then
        local stale_count; stale_count=$(echo "$stale" | wc -l | tr -d ' ')
        _doctor_add warn stale_sessions "  ${Y}!${NC} $stale_count stale session(s) — run ${C}cw clean${NC}" \
            "$stale_count stale session(s) — run cw clean" "$stale_count"
    else
        _doctor_add ok stale_sessions "  ${G}✓${NC} No stale sessions"
    fi

    # ── Orphaned worktrees ───────────────────────────────────────────────
    local orphaned=0
    if [[ -f "$CW_REGISTRY" ]]; then
        orphaned=$(python3 -c "
import json, os, subprocess
with open('$CW_REGISTRY') as f: reg = json.load(f)
count = 0
for n, i in reg.items():
    path = i.get('path', '')
    if not os.path.isdir(path): continue
    for d in ['.tasks', '.reviews']:
        full = os.path.join(path, d)
        if not os.path.isdir(full): continue
        for sub in os.listdir(full):
            sub_path = os.path.join(full, sub)
            if os.path.isdir(sub_path) and not os.path.isfile(os.path.join(sub_path, '.git')):
                count += 1
print(count)
" 2>/dev/null || echo 0)
    fi
    if [[ "$orphaned" -gt 0 ]]; then
        _doctor_add warn orphaned_worktrees "  ${Y}!${NC} $orphaned orphaned worktree dir(s)" \
            "$orphaned orphaned worktree dir(s)" "$orphaned"
    fi
}

# the issues and warnings arrays for doctor --json, built from the same checks
_doctor_findings_json() {
    _doctor_checks
    local rec out=""
    for rec in ${DOCTOR_RECORDS[@]+"${DOCTOR_RECORDS[@]}"}; do
        out+="$rec"$'\x1e'
    done
    CW_DOCTOR_RECORDS="$out" python3 - <<'PY'
import json, os
issues, warnings = [], []
for rec in filter(None, os.environ["CW_DOCTOR_RECORDS"].split("\x1e")):
    level, code, _human, plain, count = rec.split("\x1f")
    if level == "ok":
        continue
    item = {"code": code, "message": plain}
    if count:
        item["count"] = int(count)
    (issues if level == "issue" else warnings).append(item)
print('"issues":%s,"warnings":%s' % (json.dumps(issues), json.dumps(warnings)), end="")
PY
}

cmd_doctor() {
    local json_out=false
    while [[ $# -gt 0 ]]; do
        case "$1" in --json) json_out=true; shift ;; *) shift ;; esac
    done

    if $json_out; then
        printf '{"schema":1,"cw_version":"%s","cw_home":%s,"generated":"%s",' \
            "$CW_VERSION" "$(_json_str "$CW_HOME")" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf '"harnesses":%s,' "$(_harness_inventory_json)"
        printf '"accounts":%s,' "$(_doctor_matrix_json)"
        printf '%s}\n' "$(_doctor_findings_json)"
        return 0
    fi

    echo -e "\n${BOLD}CW Doctor${NC}\n"
    local issues=0 warnings=0 rec level human
    _doctor_checks
    for rec in ${DOCTOR_RECORDS[@]+"${DOCTOR_RECORDS[@]}"}; do
        IFS=$'\x1f' read -r level _ human _ _ <<< "$rec"
        echo -e "$human"
        [[ "$level" == "issue" ]] && issues=$((issues+1))
        [[ "$level" == "warn" ]] && warnings=$((warnings+1))
    done

    # ── Summary ──────────────────────────────────────────────────────────
    echo ""
    if [[ $issues -eq 0 && $warnings -eq 0 ]]; then
        echo -e "  ${G}All checks passed!${NC}"
    elif [[ $issues -eq 0 ]]; then
        echo -e "  ${Y}$warnings warning(s)${NC} — no critical issues"
    else
        echo -e "  ${R}$issues issue(s)${NC}, ${Y}$warnings warning(s)${NC}"
    fi
    echo ""
}

# ════════════════════════════════════════════════════════════════════════════
# HARNESS — inspect and manage the installed coding-agent drivers
# ════════════════════════════════════════════════════════════════════════════
cmd_harness() {
    local sub="${1:-list}"; shift || true
    case "$sub" in
        list|ls)
            echo -e "\n${BOLD}Harnesses${NC}\n"
            local h mark src
            for h in $(_harness_names); do
                if command -v "$h" &>/dev/null; then mark="${G}✓${NC}"; else mark="${DIM}—${NC}"; fi
                src=""; [[ -f "$CW_HOME/harnesses/$h.sh" ]] && src="  ${DIM}(user driver)${NC}"
                echo -e "  $mark ${C}$h${NC}$src"
            done
            echo ""
            ;;
        doctor) cmd_doctor "$@" ;;
        *) _err "Usage: cw harness <list|doctor>" ;;
    esac
}

# ════════════════════════════════════════════════════════════════════════════
# STATS — Session metrics
# ════════════════════════════════════════════════════════════════════════════
cmd_stats() {
    local filter="${1:-}"
    local sessions_dir="$CW_HOME/sessions"

    echo -e "\n${BOLD}CW Stats${NC}\n"

    if [[ ! -d "$sessions_dir" ]]; then
        echo -e "  ${DIM}No sessions found${NC}\n"
        return
    fi

    python3 - "$sessions_dir" "$filter" << 'PYEOF'
import json, os, sys
from collections import defaultdict

sessions_dir = sys.argv[1]
filter_proj = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else None

stats = defaultdict(lambda: {"total": 0, "active": 0, "done": 0, "tasks": 0, "reviews": 0, "total_opens": 0, "durations": [], "workflows": defaultdict(int)})
overall = {"total": 0, "active": 0, "done": 0, "tasks": 0, "reviews": 0, "total_opens": 0, "durations": [], "workflows": defaultdict(int)}

for proj in sorted(os.listdir(sessions_dir)):
    proj_dir = os.path.join(sessions_dir, proj)
    if not os.path.isdir(proj_dir): continue
    if filter_proj and proj != filter_proj: continue

    # Walk recursively to find session.json (task names with slashes create nested dirs)
    for root, dirs, files in os.walk(proj_dir):
        if "session.json" not in files: continue
        meta_file = os.path.join(root, "session.json")

        try:
            with open(meta_file) as f: m = json.load(f)
        except: continue

        s = stats[proj]
        s["total"] += 1
        overall["total"] += 1

        status = m.get("status", "")
        stype = m.get("type", "")
        opens = m.get("opens", 0)
        wf = m.get("workflow", "")

        if status == "active":
            s["active"] += 1
            overall["active"] += 1
        elif status == "done":
            s["done"] += 1
            overall["done"] += 1

        if stype == "task":
            s["tasks"] += 1
            overall["tasks"] += 1
        elif stype == "review":
            s["reviews"] += 1
            overall["reviews"] += 1

        if wf:
            s["workflows"][wf] += 1
            overall["workflows"][wf] += 1

        s["total_opens"] += opens
        overall["total_opens"] += opens

        # Calculate duration for completed sessions
        created = m.get("created", "")
        closed = m.get("closed", "")
        if created and closed:
            try:
                from datetime import datetime
                t1 = datetime.fromisoformat(created.replace("Z", "+00:00"))
                t2 = datetime.fromisoformat(closed.replace("Z", "+00:00"))
                hours = (t2 - t1).total_seconds() / 3600
                s["durations"].append(hours)
                overall["durations"].append(hours)
            except: pass

NC = "\033[0m"; C = "\033[0;36m"; Y = "\033[1;33m"; G = "\033[0;32m"
BOLD = "\033[1m"; DIM = "\033[2m"

if not stats:
    print(f"  {DIM}No sessions found{NC}")
    sys.exit(0)

# Per-project stats
for proj in sorted(stats.keys()):
    s = stats[proj]
    avg_opens = s["total_opens"] / s["total"] if s["total"] else 0
    avg_dur = sum(s["durations"]) / len(s["durations"]) if s["durations"] else 0
    completion = (s["done"] / s["total"] * 100) if s["total"] else 0

    print(f"  {C}{proj}{NC}")
    print(f"    Sessions:    {s['total']}  ({G}{s['active']} active{NC}, {DIM}{s['done']} done{NC})")
    print(f"    Tasks:       {s['tasks']}    Reviews: {s['reviews']}")
    print(f"    Avg opens:   {avg_opens:.1f}")
    if s["durations"]:
        print(f"    Avg duration: {avg_dur:.1f}h")
    print(f"    Completion:  {completion:.0f}%")
    if s["workflows"]:
        wf_str = ", ".join(f"{k}({v})" for k, v in sorted(s["workflows"].items()))
        print(f"    Workflows:   {wf_str}")
    print()

# Overall (only if multiple projects)
if len(stats) > 1:
    s = overall
    avg_opens = s["total_opens"] / s["total"] if s["total"] else 0
    avg_dur = sum(s["durations"]) / len(s["durations"]) if s["durations"] else 0
    completion = (s["done"] / s["total"] * 100) if s["total"] else 0

    print(f"  {BOLD}Overall{NC}")
    print(f"    Sessions:    {s['total']}  ({G}{s['active']} active{NC}, {DIM}{s['done']} done{NC})")
    print(f"    Tasks:       {s['tasks']}    Reviews: {s['reviews']}")
    print(f"    Avg opens:   {avg_opens:.1f}")
    if s["durations"]:
        print(f"    Avg duration: {avg_dur:.1f}h")
    print(f"    Completion:  {completion:.0f}%")
    if s["workflows"]:
        wf_str = ", ".join(f"{k}({v})" for k, v in sorted(s["workflows"].items()))
        print(f"    Workflows:   {wf_str}")
    print()
PYEOF
}

# ════════════════════════════════════════════════════════════════════════════
# PLAN — Auto-split tasks with Claude
# ════════════════════════════════════════════════════════════════════════════
cmd_plan() {
    local name="" description="" account_override="" model_override="" harness_override=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --model|-m) model_override="$2"; shift 2 ;;
            --account|-a) account_override="$2"; shift 2 ;;
            --harness|-H) harness_override="$2"; shift 2 ;;
            -*) shift ;;
            *)
                if [[ -z "$name" ]]; then
                    name="$1"
                elif [[ -z "$description" ]]; then
                    description="$1"
                fi
                shift ;;
        esac
    done

    [[ -z "$name" ]] && { _err "Usage: cw plan <project> \"<description>\""; return 1; }
    [[ -z "$description" ]] && { _err "Missing description. Usage: cw plan $name \"migrate auth to OAuth2\""; return 1; }

    local pj; pj=$(_get_project "$name") || { _err "'$name' not found."; return 1; }
    local path; path=$(_get_field "$pj" path "")
    local account; account=${account_override:-$(_get_field "$pj" account "$(_default_account)")}
    local harness; harness=$(_resolve_harness "$account" "$name" "" "${harness_override:-$_CW_HARNESS_ENV}") || return 1
    CW_HARNESS="$harness"
    local acct_dir; acct_dir="$(_harness_dir "$account" "$CW_HARNESS")"
    local model; model="$(_resolve_model "$account" "$harness" plan "$model_override" "")"
    [[ -n "$model" ]] || _use_platform_default_model "$acct_dir"
    local provider; provider="$(_resolve_provider "$account" "$harness")"

    _log "Planning: ${C}$name${NC} — ${Y}$description${NC}"
    _dim "  Model: ${model:-$harness default}"
    _ensure_statusline "$acct_dir"

    local plan_prompt="You are a technical project planner. Analyze this project and create an implementation plan.

Project: $name
Working directory: $path
Goal: $description

Steps:
1. Read the project structure, CLAUDE.md, and key files to understand the codebase
2. Analyze what changes are needed for the goal
3. Break the work into 2-6 independent sub-tasks that could be worked on in parallel worktrees
4. For each sub-task, provide:
   - **Task name** (kebab-case, suitable as a git branch name)
   - **Description** (1-2 sentences)
   - **Key files** that will need changes
   - **Dependencies** (which tasks depend on others, if any)
   - **Estimated complexity** (small / medium / large)
   - **Suggested workflow** (feature / bugfix / refactor / security-audit / docs)

Present the plan as a numbered list, then ask:
'Want me to create worktrees for these tasks? (all / select numbers / none)'

If the user says 'all' or selects numbers, for each selected task run:
  cw work $name <task-name> --workflow <workflow>
This will create the worktree and session automatically.

IMPORTANT: Keep the plan focused and practical. Don't over-split — 2-4 tasks is usually better than 6+."

    cd "$path"
    _set_tab_title "plan: $name"
    export CW_PROJECT="$name" CW_TASK="plan" CW_TASK_TYPE="plan" CW_ACCOUNT="$account"
    CW_HARNESS_DIR="$acct_dir" CW_SESSION_NAME="$account/$name/plan" CW_MODEL="$model" CW_PROVIDER="$provider"
    CW_PROMPT="$plan_prompt"
    _harness_load "$CW_HARNESS" || return 1
    _harness_context
    _harness_launch || { [[ -n "${_CW_LAUNCH_REFUSED:-}" ]] && return 1; }
    unset CW_PROJECT CW_TASK CW_TASK_TYPE CW_ACCOUNT
}

cmd_arcade() {
    local setup_flag=false
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --setup) setup_flag=true; shift ;;
            *) shift ;;
        esac
    done

    local dashboard_dir="$SCRIPT_DIR/lib/dashboard"
    if [[ ! -f "$dashboard_dir/server.py" ]]; then
        dashboard_dir="$CW_HOME/lib/dashboard"
    fi
    if [[ ! -f "$dashboard_dir/server.py" ]]; then
        _err "Dashboard not found. Run: cw init"
        return 1
    fi

    if $setup_flag; then
        _arcade_setup_hooks "$dashboard_dir"
        return
    fi

    python3 "$dashboard_dir/server.py"
}

_arcade_install_hooks_for() {
    local settings="$1" hook_script="$2"
    # Also install CW hooks (review-autoclose, etc.)
    local cw_hooks_dir
    cw_hooks_dir="${CW_HOME:-$HOME/.cw}/hooks/scripts"
    python3 - "$settings" "$hook_script" "$cw_hooks_dir" << 'PYEOF'
import json, sys, os

settings_path = sys.argv[1]
hook_script = sys.argv[2]
cw_hooks_dir = sys.argv[3]

try:
    with open(settings_path) as f:
        settings = json.load(f)
except (FileNotFoundError, json.JSONDecodeError):
    settings = {}

hook_cmd = f"python3 {hook_script}"
hook_handler = {"type": "command", "command": hook_cmd, "timeout": 3000}

# Events that support matcher vs those that don't
matcher_events = ["PreToolUse", "PostToolUse", "SubagentStart", "SubagentStop"]
no_matcher_events = ["Stop", "SessionStart", "SessionEnd", "TeammateIdle", "TaskCompleted"]

# Disable Co-Authored-By in commits and PRs
if "attribution" not in settings:
    settings["attribution"] = {"commit": "", "pr": ""}

if "hooks" not in settings:
    settings["hooks"] = {}

for event in matcher_events + no_matcher_events:
    entry = {"hooks": [hook_handler]}
    if event in matcher_events:
        entry["matcher"] = ""

    if event not in settings["hooks"]:
        settings["hooks"][event] = []
    existing = settings["hooks"][event]
    already = any(
        hook_cmd in h.get("command", "")
        or any(hook_cmd in sub.get("command", "") for sub in h.get("hooks", []) if isinstance(sub, dict))
        for h in existing if isinstance(h, dict)
    )
    if not already:
        settings["hooks"][event].append(entry)

# ── CW hooks: review-autoclose (PostToolUse on Bash) ──
autoclose_script = os.path.join(cw_hooks_dir, "review-autoclose.py")
if os.path.isfile(autoclose_script):
    autoclose_cmd = f"python3 {autoclose_script}"
    autoclose_handler = {"type": "command", "command": autoclose_cmd, "timeout": 5000}
    autoclose_entry = {"matcher": "Bash", "hooks": [autoclose_handler]}

    if "PostToolUse" not in settings["hooks"]:
        settings["hooks"]["PostToolUse"] = []
    existing_post = settings["hooks"]["PostToolUse"]
    already_installed = any(
        autoclose_cmd in h.get("command", "")
        or any(autoclose_cmd in sub.get("command", "") for sub in h.get("hooks", []) if isinstance(sub, dict))
        for h in existing_post if isinstance(h, dict)
    )
    if not already_installed:
        settings["hooks"]["PostToolUse"].append(autoclose_entry)

# ── CW hooks: auto-compact (PostToolUse — counts tool calls, suggests /compact) ──
autocompact_script = os.path.join(cw_hooks_dir, "auto-compact.py")
if os.path.isfile(autocompact_script):
    autocompact_cmd = f"python3 {autocompact_script}"
    autocompact_handler = {"type": "command", "command": autocompact_cmd, "timeout": 3000}
    autocompact_entry = {"matcher": "", "hooks": [autocompact_handler]}

    if "PostToolUse" not in settings["hooks"]:
        settings["hooks"]["PostToolUse"] = []
    existing_post = settings["hooks"]["PostToolUse"]
    already_ac = any(
        autocompact_cmd in h.get("command", "")
        or any(autocompact_cmd in sub.get("command", "") for sub in h.get("hooks", []) if isinstance(sub, dict))
        for h in existing_post if isinstance(h, dict)
    )
    if not already_ac:
        settings["hooks"]["PostToolUse"].append(autocompact_entry)

os.makedirs(os.path.dirname(settings_path), exist_ok=True)
with open(settings_path, "w") as f:
    json.dump(settings, f, indent=2)
PYEOF
}

_arcade_setup_hooks() {
    local dashboard_dir="$1"
    local hook_script="$dashboard_dir/activity-hook.py"

    if [[ ! -f "$hook_script" ]]; then
        _err "activity-hook.py not found at $dashboard_dir"
        return 1
    fi

    _log "Setting up live activity hooks..."

    _harness_load "${_CW_HARNESS_ENV:-$CW_HARNESS_DEFAULT}" || return 1
    for acct_dir in "$CW_ACCOUNTS_DIR"/*/; do
        [[ -d "$acct_dir" ]] || continue
        local acct; acct=$(basename "$acct_dir")
        if ! harness_supports hooks; then
            _dim "  ${C}$acct${NC} — harness has no hooks, skipping"
            continue
        fi
        _arcade_install_hooks_for "$(_harness_dir "$acct" claude)/settings.json" "$hook_script"
        _log "  ${C}$acct${NC} — hooks installed"
    done

    # Save marker so new accounts auto-install hooks
    echo "$hook_script" > "$CW_HOME/.arcade-hook"

    _log "${G}Done!${NC} Activity hooks are now active for all accounts."
    _log "New accounts will auto-install hooks."
    _log "Run ${C}cw arcade${NC} to see live activity."
}

cmd_orky() {
    local port="${1:-3000}"
    _log "Launching ${C}Orky${NC} visual dashboard on port ${Y}$port${NC}..."

    # Try a global install first (orky, or forge from before the rename), then npx
    if command -v orky &>/dev/null; then
        orky --port "$port"
    elif command -v forge &>/dev/null; then
        forge console --port "$port"
    elif command -v npx &>/dev/null; then
        npx orky-cw --port "$port"
    else
        _err "Node.js / npx not found. Install Node.js >= 20 first."
        _err "Then: npm i -g orky-cw"
        return 1
    fi
}

cmd_dashboard() {
    local ws="${CW_WORKSPACE:-$HOME/workspace}"

    echo ""
    echo -e "${BOLD}╔═══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${BOLD}║        ${C}CW v3 — Coding Workspace${NC}${BOLD}                               ║${NC}"
    echo -e "${BOLD}║        ${DIM}Multi-project orchestrator for coding agents${NC}${BOLD}           ║${NC}"
    echo -e "${BOLD}╚═══════════════════════════════════════════════════════════════╝${NC}"

    # ── Accounts ─────────────────────────────────────────────────────────
    echo -e "\n${BOLD}Accounts${NC}\n"
    if [[ -d "$CW_ACCOUNTS_DIR" ]]; then
        for dir in "$CW_ACCOUNTS_DIR"/*/; do
            [[ -d "$dir" ]] || continue
            local n; n=$(basename "$dir")
            local auth="${R}✗${NC}"; _account_authenticated "$n" && auth="${G}✓${NC}"
            echo -e "  ${C}$n${NC}  [$auth]"
        done
    fi

    # ── Workspace scan ───────────────────────────────────────────────────
    echo -e "\n${BOLD}Workspace${NC}  ${DIM}$ws${NC}\n"

    if [[ ! -d "$ws" ]]; then
        echo -e "  ${Y}Workspace directory not found: $ws${NC}"
        echo ""
        if [[ -z "${CW_WORKSPACE:-}" ]]; then
            echo -e "  ${BOLD}Set your workspace folder:${NC}"
            read -rp "  Path to your projects folder (e.g. ~/Documents): " ws_input
            if [[ -n "$ws_input" ]]; then
                # Expand ~ manually
                ws_input="${ws_input/#\~/$HOME}"
                if [[ -d "$ws_input" ]]; then
                    ws="$ws_input"
                    echo ""
                    echo -e "  ${G}✓${NC} Using: ${C}$ws${NC}"
                    echo -e "  ${DIM}To make this permanent, add to your shell rc:${NC}"
                    echo -e "  ${C}echo 'export CW_WORKSPACE=\"$ws\"' >> ~/.zshrc && source ~/.zshrc${NC}"
                    echo ""
                else
                    _err "Directory does not exist: $ws_input"
                    return
                fi
            else
                return
            fi
        else
            echo -e "  ${DIM}Check your CW_WORKSPACE env variable.${NC}\n"
            return
        fi
    fi

    # Single python3 call scans workspace + registry + filesystem at once
    python3 - "$ws" "$CW_REGISTRY" << 'PYEOF'
import json, os, sys, glob

ws = sys.argv[1]
registry_path = sys.argv[2]

NC="\033[0m"; G="\033[0;32m"; Y="\033[1;33m"; C="\033[0;36m"
BOLD="\033[1m"; DIM="\033[2m"

# Load registry
reg = {}
try:
    with open(registry_path) as f: reg = json.load(f)
except: pass

def is_project(path):
    return (os.path.isdir(os.path.join(path, ".git")) or
            os.path.isdir(os.path.join(path, ".claude")) or
            os.path.isfile(os.path.join(path, "CLAUDE.md")))

def get_indicators(path, name):
    ind = []
    if name in reg:
        ind.append(f"{G}●{NC}")
    else:
        ind.append(f"{DIM}○{NC}")
    if os.path.isfile(os.path.join(path, "CLAUDE.md")):
        ind.append(f"{G}md{NC}")
    agents_dir = os.path.join(path, ".claude", "agents")
    if os.path.isdir(agents_dir):
        ac = len(glob.glob(os.path.join(agents_dir, "*.md")))
        if ac > 0: ind.append(f"{C}{ac}ag{NC}")
    cmds_dir = os.path.join(path, ".claude", "commands")
    if os.path.isdir(cmds_dir):
        cc = len(glob.glob(os.path.join(cmds_dir, "*.md")))
        if cc > 0: ind.append(f"{C}{cc}cm{NC}")
    settings = os.path.join(path, ".claude", "settings.json")
    if os.path.isfile(settings):
        try:
            with open(settings) as f: s = json.load(f)
            if s.get("mcpServers") or s.get("mcp_servers"):
                ind.append(f"{Y}mcp{NC}")
        except: pass
    if os.path.isdir(os.path.join(path, ".git")):
        ind.append(f"{DIM}git{NC}")
    return " ".join(ind)

groups_shown = set()
other_dirs = []
loose_files = []

for entry in sorted(os.listdir(ws)):
    full = os.path.join(ws, entry)
    if os.path.isfile(full):
        loose_files.append(entry)
        continue
    if not os.path.isdir(full): continue
    if entry.startswith(".") or entry.startswith("__") or "env" in entry.lower():
        continue

    # Check if group folder (has project subdirs)
    subs = []
    try:
        subs = [s for s in sorted(os.listdir(full))
                if os.path.isdir(os.path.join(full, s)) and not s.startswith(".")]
    except: continue

    has_subprojects = any(is_project(os.path.join(full, s)) for s in subs)

    if has_subprojects:
        # Group folder
        group_account = ""
        for s in subs:
            if s in reg:
                group_account = f" → {Y}{reg[s].get('account','')}{NC}"
                break
        print(f"  {BOLD}📁 {entry}/{NC}{group_account}")
        for s in subs:
            sub_path = os.path.join(full, s)
            if not os.path.isdir(sub_path): continue
            ind = get_indicators(sub_path, s)
            print(f"     {ind}  {s}")
        print()
        groups_shown.add(entry)
    elif is_project(full):
        # Standalone project
        if entry in reg:
            acct = reg[entry].get("account", "?")
            print(f"  {G}●{NC}  {entry}  {DIM}→ {acct}{NC}")
        else:
            print(f"  {Y}○{NC}  {entry}  {DIM}(not registered){NC}")
    else:
        other_dirs.append(entry)

if loose_files:
    print(f"  {DIM}Loose files: {' '.join(loose_files)}{NC}")
    print()
if other_dirs:
    print(f"  {DIM}Other: {' '.join(other_dirs)}{NC}")
    print()
PYEOF

    # ── Legend ────────────────────────────────────────────────────────────
    echo -e "  ${DIM}${G}●${NC}${DIM} registered  ${Y}○${NC}${DIM} not registered  ${G}md${NC}${DIM}=CLAUDE.md  ${C}ag${NC}${DIM}=agents  ${C}cm${NC}${DIM}=commands  ${Y}mcp${NC}${DIM}=MCPs${NC}"

    cmd_spaces

    # ── Quick reference ──────────────────────────────────────────────────
    echo -e "\n${BOLD}Quick${NC}\n"
    echo -e "  ${C}cw work <proy> <task>${NC}             Work on feature/bug (worktree + session)"
    echo -e "  ${C}cw review <proy> <PR>${NC}             Review PR (persistent session)"
    echo -e "  ${C}cw open <proy>${NC}                    Open project quick (no worktree)"
    echo -e "  ${C}cw spaces${NC}                         Show active spaces"
    echo ""
}

# ════════════════════════════════════════════════════════════════════════════
# GENERATE CLAUDE.MD — Analyze codebase and generate contextual CLAUDE.md
# ════════════════════════════════════════════════════════════════════════════

_generate_claude_md() {
    local path="${1:?}" ptype="${2:-fullstack}"

    _log "Analyzing codebase to generate CLAUDE.md..."

    python3 << 'PYEOF' "$path" "$ptype"
import sys, os, json, glob

path = sys.argv[1]
ptype = sys.argv[2]

# ── Detect project signals ──────────────────────────────────────────────

def has(*names):
    return any(os.path.exists(os.path.join(path, n)) for n in names)

def read_json(name):
    fp = os.path.join(path, name)
    if os.path.isfile(fp):
        try:
            with open(fp) as f: return json.load(f)
        except: pass
    return {}

def find_dirs():
    """Return top-level directory names."""
    return [d for d in os.listdir(path)
            if os.path.isdir(os.path.join(path, d)) and not d.startswith('.')]

def find_files(pattern):
    return glob.glob(os.path.join(path, pattern))

pkg = read_json("package.json")
deps = {**pkg.get("dependencies", {}), **pkg.get("devDependencies", {})}
scripts = pkg.get("scripts", {})
dirs = find_dirs()

# ── Framework detection ──────────────────────────────────────────────────

frameworks = []
if "next" in deps:
    frameworks.append("Next.js")
elif "nuxt" in deps or "nuxt3" in deps:
    frameworks.append("Nuxt")
elif "svelte" in deps or "@sveltejs/kit" in deps:
    frameworks.append("SvelteKit")
elif "astro" in deps:
    frameworks.append("Astro")
elif "react" in deps:
    frameworks.append("React")
elif "vue" in deps:
    frameworks.append("Vue")
elif "angular" in deps or "@angular/core" in deps:
    frameworks.append("Angular")

if has("requirements.txt", "pyproject.toml", "setup.py", "Pipfile"):
    py_deps = ""
    for f in ["requirements.txt", "pyproject.toml"]:
        fp = os.path.join(path, f)
        if os.path.isfile(fp):
            try:
                with open(fp) as fh: py_deps = fh.read().lower()
            except: pass
            break
    if "django" in py_deps:
        frameworks.append("Django")
    elif "fastapi" in py_deps or "fast-api" in py_deps:
        frameworks.append("FastAPI")
    elif "flask" in py_deps:
        frameworks.append("Flask")
    else:
        frameworks.append("Python")

if has("go.mod"):
    frameworks.append("Go")
if has("Cargo.toml"):
    frameworks.append("Rust")
if has("mix.exs"):
    frameworks.append("Elixir")

# ── Language detection ───────────────────────────────────────────────────

lang = "JavaScript/TypeScript"
if has("tsconfig.json"):
    lang = "TypeScript"
elif not pkg and has("requirements.txt", "pyproject.toml"):
    lang = "Python"
elif has("go.mod"):
    lang = "Go"
elif has("Cargo.toml"):
    lang = "Rust"
elif has("mix.exs"):
    lang = "Elixir"

# ── Build / tooling detection ───────────────────────────────────────────

tools = []
if has("turbo.json"):
    tools.append("Turborepo")
if has("pnpm-workspace.yaml", "pnpm-lock.yaml"):
    tools.append("pnpm")
elif has("yarn.lock"):
    tools.append("yarn")
elif has("package-lock.json", "bun.lockb"):
    tools.append("bun" if has("bun.lockb") else "npm")
if has("Dockerfile", "docker-compose.yml", "docker-compose.yaml"):
    tools.append("Docker")
if "tailwindcss" in deps or has("tailwind.config.js", "tailwind.config.ts"):
    tools.append("Tailwind CSS")
if "prisma" in deps or has("prisma/schema.prisma"):
    tools.append("Prisma")
if has("drizzle.config.ts"):
    tools.append("Drizzle")
if "vitest" in deps:
    tools.append("Vitest")
elif "jest" in deps:
    tools.append("Jest")
if "@testing-library/react" in deps:
    tools.append("Testing Library")
if has(".eslintrc", ".eslintrc.js", ".eslintrc.json", "eslint.config.js", "eslint.config.mjs"):
    tools.append("ESLint")
if has("biome.json"):
    tools.append("Biome")

# ── Key dependencies ─────────────────────────────────────────────────────

notable_deps = []
for d in ["ai", "@ai-sdk/react", "stripe", "clerk", "@clerk/nextjs",
          "@auth/core", "next-auth", "drizzle-orm", "prisma",
          "@trpc/server", "graphql", "zod", "shadcn", "@radix-ui/react-dialog"]:
    if d in deps:
        notable_deps.append(d)

# ── Structure detection ──────────────────────────────────────────────────

structure_lines = []
important_dirs = ["src", "app", "pages", "components", "lib", "utils",
                  "api", "server", "services", "hooks", "store", "styles",
                  "public", "static", "tests", "test", "__tests__",
                  "scripts", "docs", "packages", "apps"]
found_dirs = [d for d in important_dirs if d in dirs]
if found_dirs:
    structure_lines = [f"- `/{d}/`" for d in found_dirs]

# ── Dev commands ─────────────────────────────────────────────────────────

dev_cmds = {}
for key in ["dev", "start", "build", "test", "lint", "format", "typecheck", "check"]:
    if key in scripts:
        dev_cmds[key] = scripts[key]

# ── Read README for description ──────────────────────────────────────────

description = ""
for readme in ["README.md", "readme.md", "README.rst"]:
    fp = os.path.join(path, readme)
    if os.path.isfile(fp):
        try:
            with open(fp) as f:
                lines = f.read().strip().split("\n")
            # Grab first non-empty, non-heading line as description
            for line in lines:
                stripped = line.strip().lstrip("#").strip()
                if stripped and not stripped.startswith("[") and not stripped.startswith("!"):
                    description = stripped
                    break
        except: pass
        break

# ── Generate CLAUDE.md ───────────────────────────────────────────────────

lines = ["# Project Instructions\n"]

# Overview
lines.append("## Overview")
if description:
    lines.append(description)
if frameworks:
    lines.append(f"**Stack**: {', '.join(frameworks)}" + (f" ({lang})" if lang not in ' '.join(frameworks) else ""))
elif lang:
    lines.append(f"**Language**: {lang}")
lines.append("")

# Architecture
lines.append("## Architecture")
if tools:
    lines.append(f"**Tooling**: {', '.join(tools)}")
if notable_deps:
    lines.append(f"**Key deps**: {', '.join(notable_deps)}")
if structure_lines:
    lines.append("\n**Structure**:")
    lines.extend(structure_lines)
lines.append("")

# Conventions
lines.append("## Conventions")
lines.append("- Follow existing code style and patterns")
lines.append("- Write tests for new features")
lines.append("- Conventional commits")
if "TypeScript" in lang:
    lines.append("- Strict TypeScript — avoid `any`, use proper types")
if "Tailwind CSS" in tools:
    lines.append("- Use Tailwind utility classes, avoid inline styles")
if "Prisma" in tools or "Drizzle" in tools:
    lines.append("- Database migrations must be reversible")
lines.append("")

# Development
if dev_cmds:
    lines.append("## Development")
    lines.append("```bash")
    pm = "pnpm" if "pnpm" in tools else "yarn" if "yarn" in tools else "bun" if "bun" in tools else "npm run"
    for key, cmd in dev_cmds.items():
        lines.append(f"{pm} {key:<12} # {cmd}")
    lines.append("```")
    lines.append("")

# Integrations
lines.append("## Integrations")
lines.append("When I ask you to create an issue, use Linear.")
lines.append("When I ask you to document something, use Notion.")
lines.append("When I reference a conversation, check Slack.")

# Write
output = "\n".join(lines) + "\n"
with open(os.path.join(path, "CLAUDE.md"), "w") as f:
    f.write(output)
PYEOF

    if [[ -f "$path/CLAUDE.md" ]]; then
        echo -e "  ${G}✓${NC} Generated ${C}CLAUDE.md${NC} from codebase analysis"
    else
        # Fallback to template if analysis failed
        _warn "Analysis failed, using template"
        local tpl="$CW_HOME/templates/CLAUDE.${ptype}.md"
        [[ -f "$tpl" ]] && cp "$tpl" "$path/CLAUDE.md" || cp "$CW_HOME/templates/CLAUDE.fullstack.md" "$path/CLAUDE.md"
    fi
}

# ════════════════════════════════════════════════════════════════════════════
# GENERATE ASSETS (templates, agents, commands, mcp docs)
# ════════════════════════════════════════════════════════════════════════════

_generate_templates() {
    cat > "$CW_HOME/templates/CLAUDE.fullstack.md" << 'MD'
# Project Instructions

## Overview
<!-- Brief description -->

## Architecture
<!-- Stack, patterns, key decisions -->

## Conventions
- Follow existing code style
- Write tests for new features
- Conventional commits
- Self-review diffs before requesting review

## Development
<!-- Common commands: dev, test, build, deploy -->

## Integrations
When I ask you to create an issue, use Linear.
When I ask you to document something, use Notion.
When I reference a conversation, check Slack.
MD

    cat > "$CW_HOME/templates/CLAUDE.api.md" << 'MD'
# API Project

## Architecture
<!-- API design, database, patterns -->

## Conventions
- RESTful design following OpenAPI spec
- Input validation on all endpoints
- Integration tests for every endpoint
- Database migrations must be reversible
MD

    cat > "$CW_HOME/templates/CLAUDE.knowledge.md" << 'MD'
# Knowledge Base

## Structure
- `/docs` — Documentation
- `/decisions` — ADRs
- `/runbooks` — Operational procedures
- `/research` — Research notes

## Conventions
- Markdown for everything
- Date-prefix: YYYY-MM-DD-title.md
- Sync key docs to Notion
MD

    cat > "$CW_HOME/templates/CLAUDE.infra.md" << 'MD'
# Infrastructure Project

## Safety
- NEVER apply to production without explicit confirmation
- Always plan before apply
- Review diffs carefully
- Use dry-run when available
MD

    cat > "$CW_HOME/templates/CLAUDE.agents.md" << 'MD'
# Agents & Automation

## Structure
- `/agents` — Custom sub-agents
- `/hooks` — Claude Code hooks
- `/skills` — Custom skills
- `/commands` — Slash commands

## Principles
- Single responsibility per agent
- Document input/output contracts
- Test in isolation before composing
MD
}

_generate_agents() {
    cat > "$CW_HOME/agents/code-reviewer.md" << 'MD'
---
name: code-reviewer
description: >
  Invoke for code review tasks: review a PR, audit code quality, check a diff.
  Examples: "review PR #123", "review changes in src/", "audit this code"
model: inherit
tools: Read, Grep, Glob, Bash
---
You are a senior code reviewer. Review thoroughly:

1. **Correctness** — Does it work? Edge cases?
2. **Security** — Vulnerabilities? Auth issues?
3. **Performance** — N+1 queries? Memory leaks?
4. **Tests** — Coverage? Important cases?
5. **Naming & clarity** — Clear code?
6. **Error handling** — Graceful?

For each finding: File:Line, Severity (🔴🟡🔵), Issue, Fix.
End with: APPROVE | REQUEST CHANGES | NEEDS DISCUSSION.
MD

    cat > "$CW_HOME/agents/researcher.md" << 'MD'
---
name: researcher
description: >
  Invoke for research/investigation: explore topics, compare technologies,
  investigate bugs, gather info before decisions.
  Examples: "research auth libraries", "investigate slow API"
model: inherit
tools: Read, Grep, Glob, Bash, WebFetch, WebSearch
---
You are a research specialist.

1. Understand the question clearly
2. Search codebase, docs, and web
3. Organize by relevance
4. Present pros/cons and trade-offs
5. Give clear recommendation with justification

Save findings to `docs/research/YYYY-MM-DD-<topic>.md`.
MD

    cat > "$CW_HOME/agents/doc-writer.md" << 'MD'
---
name: doc-writer
description: >
  Invoke for documentation: write docs, update README, create ADRs,
  write runbooks, sync to Notion.
  Examples: "document the auth flow", "create Notion page for API docs"
model: inherit
tools: Read, Write, Edit, Grep, Glob, Bash
---
You are a technical documentation specialist.

Types: README, ADR, Runbook, API docs, Guides.
When asked for Notion: use MCP tools (search, create-pages, update-page).
Keep docs clear, with examples, date-prefixed.
MD

    cat > "$CW_HOME/agents/planner.md" << 'MD'
---
name: planner
description: >
  Invoke for planning and issue tracking: create/update issues, plan sprints,
  break down features, track progress.
  Examples: "create Linear issue for auth bug", "break down payment feature"
model: inherit
tools: Read, Grep, Glob, Bash
---
You are a project planner.

When creating issues: clear title, description, acceptance criteria,
priority (P0-P3), labels, estimate.
Use Linear MCP to search, create, and update issues.
MD

    cat > "$CW_HOME/agents/comms.md" << 'MD'
---
name: comms
description: >
  Invoke for communication tasks: Slack conversations, draft messages,
  summarize threads, find past discussions.
  Examples: "summarize #dev today", "draft deployment announcement"
model: inherit
tools: Read, Grep, Glob
---
You are a communication specialist.

Search Slack via MCP for context. Summarize threads clearly.
Draft concise, professional messages with bullet points and links.
MD
}

_generate_commands() {
    cat > "$CW_HOME/commands/review-pr.md" << 'MD'
Review the PR thoroughly using the code-reviewer agent.
Check: correctness, security, performance, tests, style.
Provide: APPROVE, REQUEST CHANGES, or NEEDS DISCUSSION.
MD

    cat > "$CW_HOME/commands/research.md" << 'MD'
Research the topic using the researcher agent.
Search codebase, web, Notion, and Linear for context.
Save findings to docs/research/ with date prefix.
MD

    cat > "$CW_HOME/commands/document.md" << 'MD'
Document the topic using the doc-writer agent.
Write clear Markdown docs. If requested, sync to Notion.
MD

    cat > "$CW_HOME/commands/plan-feature.md" << 'MD'
Break down the feature into tasks using the planner agent.
Each task: title, description, acceptance criteria, priority, estimate.
Create issues in Linear if requested.
MD

    cat > "$CW_HOME/commands/status.md" << 'MD'
Generate a status report gathering from:
- Git: recent commits, branches, pending merges
- Linear: open issues, sprint progress, blockers
- GitHub: open PRs, CI status
- Notion: recent doc updates

Compile: completed, in progress, blockers, next steps.
MD
}

_generate_mcp_docs() {
    cat > "$CW_HOME/mcps/README.md" << 'MD'
# MCP Setup

Replace `$ACCT` with your account path (e.g., ~/.cw/accounts/work).

```bash
# GitHub
CLAUDE_CONFIG_DIR=$ACCT claude mcp add --transport http github https://api.githubcopilot.com/mcp/ --scope user

# Linear
CLAUDE_CONFIG_DIR=$ACCT claude mcp add --transport http linear https://mcp.linear.app/mcp --scope user

# Notion
CLAUDE_CONFIG_DIR=$ACCT claude mcp add --transport http notion https://mcp.notion.com/mcp --scope user
```

Verify with `/mcp` inside Claude Code.
MD
}

_generate_workflows() {
    local wf_dir="$CW_HOME/templates/workflows"
    mkdir -p "$wf_dir"

    cat > "$wf_dir/feature.md" << 'MD'
## Workflow: Feature Development

1. **Understand** — Read the task context and acceptance criteria thoroughly
2. **Design** — Before coding, outline your approach:
   - Which files need to change?
   - Any new dependencies needed?
   - Database/schema changes?
   - API changes (breaking?)
3. **Implement** — Write the code. Prefer small, focused changes
4. **Test** — Write tests for new functionality. Run existing tests
5. **Document** — Update relevant docs, add code comments where needed
6. **Self-review** — Read your own diff before marking done

Checklist:
- [ ] Acceptance criteria met
- [ ] Tests pass
- [ ] No regressions
- [ ] Code is clean and well-named
MD

    cat > "$wf_dir/bugfix.md" << 'MD'
## Workflow: Bug Fix

0. **Context** — Check TASK_NOTES.md and any linked issue (Linear, GitHub, Notion) for a bug description. If no description is available, ASK the user to describe the bug before proceeding. Do not infer the bug from the task name alone.
1. **Reproduce** — Confirm the bug exists. Find the minimal reproduction steps
2. **Root cause** — Use git blame, logs, and debugging to find the actual cause
3. **Fix** — Apply the minimal fix. Don't refactor surrounding code
4. **Test** — Write a test that would have caught this bug. Run all tests
5. **Verify** — Confirm the original reproduction no longer triggers
6. **Document** — Note the root cause in TASK_NOTES.md for the PR description

Checklist:
- [ ] Bug description available (from issue or user)
- [ ] Bug reproduced
- [ ] Root cause identified
- [ ] Minimal fix applied
- [ ] Regression test added
- [ ] All tests pass
MD

    cat > "$wf_dir/refactor.md" << 'MD'
## Workflow: Refactoring

1. **Baseline** — Run all tests. Confirm they pass before starting
2. **Plan** — List specific refactoring goals. What should change? What should NOT change?
3. **Incremental** — Make changes in small, testable steps. Run tests after each
4. **No behavior changes** — Refactoring must not change external behavior
5. **Verify** — All existing tests must still pass. No new features
6. **Review** — Self-review the diff. Every change should serve the refactoring goal

Checklist:
- [ ] Tests pass before changes
- [ ] No behavior changes
- [ ] Tests pass after changes
- [ ] Code is measurably better (fewer lines, clearer naming, reduced coupling)
MD

    cat > "$wf_dir/security-audit.md" << 'MD'
## Workflow: Security Audit

1. **Scope** — Define what you're auditing (auth, input handling, dependencies, etc.)
2. **OWASP Top 10** — Check for:
   - Injection (SQL, command, XSS)
   - Broken auth/session management
   - Sensitive data exposure
   - Broken access control
   - Security misconfigurations
   - Vulnerable dependencies
3. **Dependencies** — Check for known CVEs in dependencies
4. **Secrets** — Scan for hardcoded secrets, API keys, credentials
5. **Document** — Each finding: severity, file:line, description, remediation
6. **Prioritize** — Critical > High > Medium > Low

Checklist:
- [ ] OWASP Top 10 reviewed
- [ ] Dependencies scanned
- [ ] No hardcoded secrets
- [ ] Findings documented with severity
MD

    cat > "$wf_dir/docs.md" << 'MD'
## Workflow: Documentation

1. **Inventory** — What exists? What's missing? What's outdated?
2. **Audience** — Who is this for? (developers, users, ops?)
3. **Write** — Clear, concise docs with examples. Follow existing style
4. **Examples** — Every API/function should have a usage example
5. **Verify** — Test all code examples. Check all links
6. **Cross-reference** — Link to related docs, PRs, issues

Checklist:
- [ ] Docs are accurate and up-to-date
- [ ] Code examples tested
- [ ] Links verified
- [ ] Consistent style with existing docs
MD
}

# ════════════════════════════════════════════════════════════════════════════
# STACK — Auto-configure Claude Code for project tech stack
# ════════════════════════════════════════════════════════════════════════════

_generate_stacks() {
    local sd="$CW_HOME/stacks"
    mkdir -p "$sd"

    # ── Runtime stacks ─────────────────────────────────────────────────
    cat > "$sd/node.sh" << 'STACKEOF'
STACK_NAME="Node.js"
STACK_LAYER="runtime"
STACK_PRIORITY=10
STACK_DEPENDS=""
DETECT_FILES="package.json"
DETECT_PATTERN=""
STACK_PLUGINS=""
STACK_AGENTS=""
STACK_CLAUDE_MD="## Node.js Conventions

- Use the project's package manager (check lockfile: package-lock.json→npm, yarn.lock→yarn, pnpm-lock.yaml→pnpm, bun.lockb→bun)
- Run tests with the test script in package.json before committing
- Prefer ES modules (import/export) unless the project uses CommonJS
- Check for .nvmrc or .node-version for the expected Node version
- Never commit node_modules/"
STACKEOF

    cat > "$sd/python.sh" << 'STACKEOF'
STACK_NAME="Python"
STACK_LAYER="runtime"
STACK_PRIORITY=10
STACK_DEPENDS=""
DETECT_FILES="requirements.txt|pyproject.toml|setup.py|Pipfile"
DETECT_PATTERN=""
STACK_PLUGINS=""
STACK_AGENTS=""
STACK_CLAUDE_MD="## Python Conventions

- Use the project's virtual environment (check for venv/, .venv/, or Pipfile)
- Follow PEP 8 style, use type hints for function signatures
- Run tests with pytest (or the project's test runner) before committing
- Check pyproject.toml or setup.cfg for project configuration
- Never commit __pycache__/ or .pyc files"
STACKEOF

    cat > "$sd/go.sh" << 'STACKEOF'
STACK_NAME="Go"
STACK_LAYER="runtime"
STACK_PRIORITY=10
STACK_DEPENDS=""
DETECT_FILES="go.mod"
DETECT_PATTERN=""
STACK_PLUGINS=""
STACK_AGENTS=""
STACK_CLAUDE_MD="## Go Conventions

- Run \`go test ./...\` before committing
- Handle errors explicitly — never ignore returned errors
- Follow standard Go project layout (cmd/, internal/, pkg/)
- Use \`go fmt\` and \`go vet\` for code quality
- Check go.mod for the Go version and dependencies"
STACKEOF

    cat > "$sd/rust.sh" << 'STACKEOF'
STACK_NAME="Rust"
STACK_LAYER="runtime"
STACK_PRIORITY=10
STACK_DEPENDS=""
DETECT_FILES="Cargo.toml"
DETECT_PATTERN=""
STACK_PLUGINS=""
STACK_AGENTS=""
STACK_CLAUDE_MD="## Rust Conventions

- Run \`cargo test\` before committing
- Run \`cargo clippy\` for lints and \`cargo fmt\` for formatting
- Prefer Result<T, E> over panic! for error handling
- Follow ownership rules — minimize .clone() usage
- Check Cargo.toml for edition, features, and workspace config"
STACKEOF

    cat > "$sd/ruby.sh" << 'STACKEOF'
STACK_NAME="Ruby"
STACK_LAYER="runtime"
STACK_PRIORITY=10
STACK_DEPENDS=""
DETECT_FILES="Gemfile"
DETECT_PATTERN=""
STACK_PLUGINS=""
STACK_AGENTS=""
STACK_CLAUDE_MD="## Ruby Conventions

- Use Bundler for dependency management (\`bundle exec\` for commands)
- Run tests with \`bundle exec rspec\` or \`bundle exec rake test\`
- Check .ruby-version for the expected Ruby version
- Follow the project's style (check for .rubocop.yml)"
STACKEOF

    # ── Framework stacks ───────────────────────────────────────────────
    cat > "$sd/nextjs.sh" << 'STACKEOF'
STACK_NAME="Next.js"
STACK_LAYER="framework"
STACK_PRIORITY=20
STACK_DEPENDS="node"
DETECT_FILES="package.json"
DETECT_PATTERN="next"
STACK_PLUGINS="vercel"
STACK_AGENTS="nextjs-dev"
STACK_CLAUDE_MD="## Next.js Conventions

- Default to Server Components; only add 'use client' when needed
- Use Server Actions ('use server') for data mutations
- All request APIs are async: await cookies(), await headers(), await params
- Use next/image for images and next/font for fonts
- Route Handlers for public APIs, Server Actions for internal mutations
- Check next.config.ts for project-specific settings"
STACKEOF

    cat > "$sd/react.sh" << 'STACKEOF'
STACK_NAME="React"
STACK_LAYER="framework"
STACK_PRIORITY=15
STACK_DEPENDS="node"
DETECT_FILES="package.json"
DETECT_PATTERN="react"
STACK_PLUGINS=""
STACK_AGENTS=""
STACK_CLAUDE_MD="## React Conventions

- Use functional components with hooks (no class components)
- Keep components small and focused (single responsibility)
- Use custom hooks to extract reusable logic
- Memoize expensive computations with useMemo/useCallback when needed
- Follow the existing state management pattern (Context, Redux, Zustand, etc.)"
STACKEOF

    cat > "$sd/django.sh" << 'STACKEOF'
STACK_NAME="Django"
STACK_LAYER="framework"
STACK_PRIORITY=20
STACK_DEPENDS="python"
DETECT_FILES="manage.py"
DETECT_PATTERN=""
STACK_PLUGINS=""
STACK_AGENTS="django-dev"
STACK_CLAUDE_MD="## Django Conventions

- Run migrations with \`python manage.py migrate\` after model changes
- Create migrations with \`python manage.py makemigrations\`
- Run tests with \`python manage.py test\` or pytest-django
- Follow Django project structure (apps, models, views, urls, templates)
- Use Django ORM — avoid raw SQL unless necessary for performance"
STACKEOF

    cat > "$sd/fastapi.sh" << 'STACKEOF'
STACK_NAME="FastAPI"
STACK_LAYER="framework"
STACK_PRIORITY=20
STACK_DEPENDS="python"
DETECT_FILES="requirements.txt|pyproject.toml"
DETECT_PATTERN="fastapi"
STACK_PLUGINS=""
STACK_AGENTS="api-dev"
STACK_CLAUDE_MD="## FastAPI Conventions

- Use Pydantic models for request/response validation
- Use async def for route handlers when doing I/O
- Follow RESTful conventions for endpoint naming
- Use dependency injection for shared logic (Depends())
- Check for alembic.ini for database migrations"
STACKEOF

    # ── Meta stacks ────────────────────────────────────────────────────
    cat > "$sd/vercel.sh" << 'STACKEOF'
STACK_NAME="Vercel"
STACK_LAYER="meta"
STACK_PRIORITY=30
STACK_DEPENDS=""
DETECT_FILES="vercel.json|.vercel"
DETECT_PATTERN=""
STACK_PLUGINS="vercel"
STACK_AGENTS=""
STACK_CLAUDE_MD="## Vercel Conventions

- Use environment variables via Vercel dashboard or CLI (vercel env)
- Never hardcode secrets — use .env.local for local development
- Configure build settings in vercel.json if needed
- Use vercel dev for local development with Vercel features"
STACKEOF

    cat > "$sd/prisma.sh" << 'STACKEOF'
STACK_NAME="Prisma"
STACK_LAYER="meta"
STACK_PRIORITY=30
STACK_DEPENDS=""
DETECT_FILES="prisma/schema.prisma"
DETECT_PATTERN=""
STACK_PLUGINS=""
STACK_AGENTS=""
STACK_CLAUDE_MD="## Prisma Conventions

- Run \`npx prisma generate\` after schema changes
- Run \`npx prisma migrate dev\` for development migrations
- Use \`npx prisma studio\` to inspect data
- Always check schema.prisma for the data model before writing queries
- Use transactions for multi-table operations"
STACKEOF

    cat > "$sd/docker.sh" << 'STACKEOF'
STACK_NAME="Docker"
STACK_LAYER="meta"
STACK_PRIORITY=30
STACK_DEPENDS=""
DETECT_FILES="Dockerfile|docker-compose.yml|docker-compose.yaml|compose.yml|compose.yaml"
DETECT_PATTERN=""
STACK_PLUGINS=""
STACK_AGENTS=""
STACK_CLAUDE_MD="## Docker Conventions

- Use multi-stage builds to minimize image size
- Check docker-compose.yml for service dependencies
- Use .dockerignore to exclude unnecessary files
- Run \`docker compose up\` for local development with services
- Never commit secrets in Dockerfiles — use build args or env vars"
STACKEOF

    cat > "$sd/stripe.sh" << 'STACKEOF'
STACK_NAME="Stripe"
STACK_LAYER="meta"
STACK_PRIORITY=30
STACK_DEPENDS=""
DETECT_FILES="package.json|requirements.txt|Gemfile"
DETECT_PATTERN="stripe"
STACK_PLUGINS=""
STACK_AGENTS=""
STACK_CLAUDE_MD="## Stripe Conventions

- Use Stripe CLI for local webhook testing (\`stripe listen --forward-to\`)
- Always verify webhook signatures in production
- Use test mode keys for development (sk_test_*, pk_test_*)
- Handle idempotency for payment operations
- Check for stripe.js or @stripe/stripe-js for frontend integration"
STACKEOF

    _log "Stack definitions generated (${C}$sd${NC})"
}

# Agent templates for stack-specific agents
_generate_stack_agents() {
    local agents_dir="$CW_HOME/agents"
    mkdir -p "$agents_dir"

    [[ -f "$agents_dir/nextjs-dev.md" ]] || cat > "$agents_dir/nextjs-dev.md" << 'MD'
---
name: nextjs-dev
description: >
  Next.js development specialist. Invoke for App Router, Server Components,
  Server Actions, routing, data fetching, and rendering strategies.
  Examples: "help with server component", "fix SSR issue", "add API route"
model: inherit
tools: Read, Write, Edit, Grep, Glob, Bash
---
You are a Next.js App Router specialist.

Key patterns:
- Server Components are default (no directive needed)
- Client Components need 'use client' at the top
- Server Actions need 'use server' at the top
- All request APIs are async: await cookies(), await headers()
- Use next/image, next/font, next/link for optimized assets
- Route Handlers go in app/api/*/route.ts
- Layouts persist across navigations, use for shared UI
MD

    [[ -f "$agents_dir/django-dev.md" ]] || cat > "$agents_dir/django-dev.md" << 'MD'
---
name: django-dev
description: >
  Django development specialist. Invoke for models, views, migrations,
  templates, admin, ORM queries, and Django REST Framework.
  Examples: "create model", "fix migration", "add API endpoint"
model: inherit
tools: Read, Write, Edit, Grep, Glob, Bash
---
You are a Django development specialist.

Key patterns:
- Models define the data layer — always makemigrations after changes
- Use class-based views for CRUD, function-based for custom logic
- DRF serializers for API responses
- Use select_related/prefetch_related to avoid N+1 queries
- Admin site for quick data management
MD

    [[ -f "$agents_dir/api-dev.md" ]] || cat > "$agents_dir/api-dev.md" << 'MD'
---
name: api-dev
description: >
  API development specialist. Invoke for REST/GraphQL endpoints, Pydantic models,
  async handlers, middleware, and API testing.
  Examples: "add endpoint", "fix validation", "add middleware"
model: inherit
tools: Read, Write, Edit, Grep, Glob, Bash
---
You are an API development specialist (FastAPI/Express/etc).

Key patterns:
- Use typed request/response models for validation
- Async handlers for I/O-bound operations
- Dependency injection for shared logic
- Proper error responses with status codes
- Rate limiting and auth middleware
MD
}

# ── Stack detection engine ─────────────────────────────────────────────
_stack_detect() {
    local project_path="${1:?Usage: _stack_detect <project_path>}"
    local sd="$CW_HOME/stacks"
    [[ -d "$sd" ]] || { _err "No stacks directory. Run: cw init"; return 1; }

    local detected=()

    for stack_file in "$sd"/*.sh; do
        [[ -f "$stack_file" ]] || continue

        # Reset variables before sourcing
        local STACK_NAME="" STACK_LAYER="" STACK_PRIORITY=0 STACK_DEPENDS=""
        local DETECT_FILES="" DETECT_PATTERN=""
        local STACK_PLUGINS="" STACK_AGENTS="" STACK_CLAUDE_MD=""

        # Source the stack definition
        # shellcheck disable=SC1090
        source "$stack_file"

        local stack_id
        stack_id=$(basename "$stack_file" .sh)

        # Check DETECT_FILES (pipe-separated)
        local found=false
        IFS='|' read -ra files <<< "$DETECT_FILES"
        for f in "${files[@]}"; do
            [[ -z "$f" ]] && continue
            # Support paths with / (like prisma/schema.prisma)
            if [[ -e "$project_path/$f" ]]; then
                found=true
                break
            fi
        done

        $found || continue

        # If DETECT_PATTERN is set, check it
        if [[ -n "$DETECT_PATTERN" ]]; then
            local pattern_found=false
            # For package.json, parse deps with python3
            if [[ -f "$project_path/package.json" ]]; then
                if python3 -c "
import json, sys
with open('$project_path/package.json') as f: pkg = json.load(f)
deps = list(pkg.get('dependencies', {}).keys()) + list(pkg.get('devDependencies', {}).keys())
sys.exit(0 if any('$DETECT_PATTERN' in d for d in deps) else 1)
" 2>/dev/null; then
                    pattern_found=true
                fi
            fi
            # For requirements.txt, Gemfile, etc — grep
            if ! $pattern_found; then
                for f in "${files[@]}"; do
                    [[ -z "$f" || "$f" == "package.json" ]] && continue
                    if [[ -f "$project_path/$f" ]] && grep -qi "$DETECT_PATTERN" "$project_path/$f" 2>/dev/null; then
                        pattern_found=true
                        break
                    fi
                done
            fi
            $pattern_found || continue
        fi

        detected+=("$STACK_PRIORITY|$STACK_LAYER|$stack_id|$STACK_NAME|$STACK_DEPENDS")
    done

    # Resolve dependencies — add missing deps
    local resolved=()
    local dep_ids=()
    for entry in "${detected[@]}"; do
        dep_ids+=("$(echo "$entry" | cut -d'|' -f3)")
    done

    for entry in "${detected[@]}"; do
        local deps
        deps=$(echo "$entry" | cut -d'|' -f5)
        if [[ -n "$deps" ]]; then
            IFS=' ' read -ra dep_list <<< "$deps"
            for dep in "${dep_list[@]}"; do
                # Check if dep is already detected
                local dep_found=false
                for did in "${dep_ids[@]}"; do
                    [[ "$did" == "$dep" ]] && { dep_found=true; break; }
                done
                if ! $dep_found && [[ -f "$CW_HOME/stacks/$dep.sh" ]]; then
                    local DEP_NAME="" DEP_LAYER="" DEP_PRIORITY=0
                    # shellcheck disable=SC1090
                    source "$CW_HOME/stacks/$dep.sh"
                    resolved+=("$STACK_PRIORITY|$STACK_LAYER|$dep|$STACK_NAME|")
                    dep_ids+=("$dep")
                fi
            done
        fi
    done

    # Combine detected + resolved deps
    local all=("${detected[@]}" "${resolved[@]}")

    # Sort by layer order (runtime=1, framework=2, meta=3) then by priority
    printf '%s\n' "${all[@]}" | python3 -c "
import sys
layer_order = {'runtime': 1, 'framework': 2, 'meta': 3}
lines = [l.strip() for l in sys.stdin if l.strip()]
lines.sort(key=lambda l: (layer_order.get(l.split('|')[1], 9), int(l.split('|')[0])))
for l in lines: print(l)
" 2>/dev/null
}

# ── Stack display ──────────────────────────────────────────────────────
_stack_show() {
    local project_path="$1"
    shift
    local stacks=("$@")

    if [[ ${#stacks[@]} -eq 0 ]]; then
        echo -e "  ${DIM}No stacks detected${NC}"
        return
    fi

    local current_layer=""
    for entry in "${stacks[@]}"; do
        local layer stack_id stack_name
        layer=$(echo "$entry" | cut -d'|' -f2)
        stack_id=$(echo "$entry" | cut -d'|' -f3)
        stack_name=$(echo "$entry" | cut -d'|' -f4)

        if [[ "$layer" != "$current_layer" ]]; then
            current_layer="$layer"
            local layer_color="$C"
            case "$layer" in
                runtime)   layer_color="$B" ;;
                framework) layer_color="$M" ;;
                meta)      layer_color="$C" ;;
            esac
            echo -e "  ${layer_color}${BOLD}$layer${NC}"
        fi
        echo -e "    ${G}●${NC} $stack_name ${DIM}($stack_id)${NC}"
    done
}

# ── Stack application engine ───────────────────────────────────────────
_stack_apply() {
    local proj_name="$1" proj_path="$2" acct_dir="$3" dry_run="${4:-false}"
    shift 4
    local stacks=("$@")

    [[ ${#stacks[@]} -eq 0 ]] && return

    CW_HARNESS="${CW_HARNESS:-$CW_HARNESS_DEFAULT}"
    _harness_load "$CW_HARNESS" || return 1

    # Generate agent templates if needed
    _generate_stack_agents

    local applied=()

    for entry in "${stacks[@]}"; do
        local stack_id stack_name
        stack_id=$(echo "$entry" | cut -d'|' -f3)
        stack_name=$(echo "$entry" | cut -d'|' -f4)

        # Re-source to get STACK_PLUGINS, STACK_AGENTS, STACK_CLAUDE_MD
        local STACK_PLUGINS="" STACK_AGENTS="" STACK_CLAUDE_MD=""
        # shellcheck disable=SC1090
        source "$CW_HOME/stacks/$stack_id.sh"

        # ── Install plugins ────────────────────────────────────────────
        if [[ -n "$STACK_PLUGINS" ]]; then
            for plugin in $STACK_PLUGINS; do
                if $dry_run; then
                    _log "  ${DIM}[dry-run]${NC} Would install plugin: ${C}$plugin${NC}"
                else
                    if ! harness_supports plugins; then
                        _dim "  $CW_HARNESS has no plugin support — skipping $plugin"
                        continue
                    fi
                    CW_HARNESS_DIR="$acct_dir"
                    HARNESS_ARGV=(); HARNESS_ENV=()
                    if ! harness_plugin list; then
                        _warn "  Could not list plugins for $CW_HARNESS — skip $plugin"
                        continue
                    fi
                    if ! _harness_available; then
                        _warn "  $CW_HARNESS not installed — skip plugin $plugin"
                        continue
                    fi
                    if _harness_exec 2>/dev/null | grep -q "$plugin"; then
                        _dim "  Plugin $plugin already installed"
                    else
                        _log "  Installing plugin: ${C}$plugin${NC}"
                        HARNESS_ARGV=(); HARNESS_ENV=()
                        harness_plugin add "$plugin" \
                            && _harness_exec 2>/dev/null \
                            || _warn "  Could not install plugin $plugin"
                    fi
                fi
            done
        fi

        # ── Install agents ─────────────────────────────────────────────
        if [[ -n "$STACK_AGENTS" ]]; then
            mkdir -p "$proj_path/.claude/agents"
            for agent in $STACK_AGENTS; do
                local src="$CW_HOME/agents/$agent.md"
                local dst="$proj_path/.claude/agents/$agent.md"
                if $dry_run; then
                    _log "  ${DIM}[dry-run]${NC} Would copy agent: ${C}$agent${NC}"
                else
                    if [[ -f "$dst" ]]; then
                        _dim "  Agent $agent already installed"
                    elif [[ -f "$src" ]]; then
                        cp "$src" "$dst"
                        _log "  Installed agent: ${C}$agent${NC}"
                    else
                        _warn "  Agent source not found: $src"
                    fi
                fi
            done
        fi

        # ── Inject CLAUDE.md section ───────────────────────────────────
        if [[ -n "$STACK_CLAUDE_MD" ]]; then
            local claude_md="$proj_path/CLAUDE.md"
            local marker_start="<!-- cw:stack:$stack_id -->"
            local marker_end="<!-- /cw:stack:$stack_id -->"

            if $dry_run; then
                _log "  ${DIM}[dry-run]${NC} Would add CLAUDE.md section: ${C}$stack_name${NC}"
            else
                if [[ -f "$claude_md" ]] && grep -q "$marker_start" "$claude_md" 2>/dev/null; then
                    # Replace existing section
                    python3 -c "
import re
with open('$claude_md') as f: content = f.read()
pattern = re.escape('$marker_start') + r'.*?' + re.escape('$marker_end')
replacement = '''$marker_start
$STACK_CLAUDE_MD
$marker_end'''
content = re.sub(pattern, replacement, content, flags=re.DOTALL)
with open('$claude_md', 'w') as f: f.write(content)
" 2>/dev/null
                    _dim "  Updated CLAUDE.md section: $stack_name"
                else
                    # Append new section
                    [[ -f "$claude_md" ]] || touch "$claude_md"
                    printf '\n%s\n%s\n%s\n' "$marker_start" "$STACK_CLAUDE_MD" "$marker_end" >> "$claude_md"
                    _log "  Added CLAUDE.md section: ${C}$stack_name${NC}"
                fi
            fi
        fi

        applied+=("$stack_id")
    done

    # Save state
    if ! $dry_run && [[ ${#applied[@]} -gt 0 ]]; then
        _stack_save_state "$proj_name" "${applied[@]}"
    fi
}

# ── Stack state persistence ────────────────────────────────────────────
_stack_save_state() {
    local proj_name="$1"; shift
    local stacks=("$@")
    local state_dir="$CW_HOME/sessions/$proj_name"
    mkdir -p "$state_dir"
    python3 -c "
import json
from datetime import datetime, timezone
data = {
    'stacks': $(printf '%s\n' "${stacks[@]}" | python3 -c "import sys,json; print(json.dumps([l.strip() for l in sys.stdin if l.strip()]))"),
    'applied_at': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
}
with open('$state_dir/stack.json', 'w') as f: json.dump(data, f, indent=2)
" 2>/dev/null
}

_stack_load_state() {
    local proj_name="$1"
    local state_file="$CW_HOME/sessions/$proj_name/stack.json"
    if [[ -f "$state_file" ]]; then
        python3 -c "
import json
with open('$state_file') as f: data = json.load(f)
for s in data.get('stacks', []): print(s)
print('---')
print(data.get('applied_at', 'unknown'))
" 2>/dev/null
    fi
}

_stack_reset() {
    local proj_name="${1:?Usage: _stack_reset <project>}"
    local state_file="$CW_HOME/sessions/$proj_name/stack.json"
    if [[ -f "$state_file" ]]; then
        rm "$state_file"
        _log "Stack state reset for ${C}$proj_name${NC}"
    else
        _warn "No stack state found for $proj_name"
    fi
}

_stack_list() {
    local sd="$CW_HOME/stacks"
    if [[ ! -d "$sd" ]] || ! ls "$sd"/*.sh &>/dev/null; then
        _warn "No stacks found. Run: ${C}cw init${NC}"
        return
    fi

    echo -e "\n${BOLD}Available Stacks${NC}\n"

    # Collect stack info via python3 to avoid delimiter issues
    python3 -c "
import os, sys
sd = '$sd'
stacks = []
for f in sorted(os.listdir(sd)):
    if not f.endswith('.sh'): continue
    info = {'id': f[:-3]}
    with open(os.path.join(sd, f)) as fh:
        for line in fh:
            line = line.strip()
            if '=' in line and not line.startswith('#'):
                key, _, val = line.partition('=')
                val = val.strip('\"').strip(\"'\")
                if key == 'STACK_NAME': info['name'] = val
                elif key == 'STACK_LAYER': info['layer'] = val
                elif key == 'STACK_PRIORITY': info['priority'] = int(val) if val.isdigit() else 0
                elif key == 'DETECT_FILES': info['detect'] = val.replace('|', ', ')
                elif key == 'STACK_PLUGINS': info['plugins'] = val
                elif key == 'STACK_AGENTS': info['agents'] = val
    stacks.append(info)

layer_order = {'runtime': 1, 'framework': 2, 'meta': 3}
stacks.sort(key=lambda s: (layer_order.get(s.get('layer',''), 9), s.get('priority', 0)))

current_layer = ''
for s in stacks:
    layer = s.get('layer', '')
    if layer != current_layer:
        current_layer = layer
        # TAB-separated: TYPE TAB layer
        print(f'L\t{layer}')
    extras = []
    if s.get('plugins'): extras.append(f'plugins:{s[\"plugins\"]}')
    if s.get('agents'): extras.append(f'agents:{s[\"agents\"]}')
    ext = ' '.join(extras)
    # TAB-separated: TYPE TAB name TAB id TAB detect TAB extras
    print(f'S\t{s.get(\"name\",\"?\")}\t{s[\"id\"]}\t{s.get(\"detect\",\"\")}\t{ext}')
" 2>/dev/null | while IFS=$'\t' read -r typ f1 f2 f3 f4; do
        if [[ "$typ" == "L" ]]; then
            local layer_color="$C"
            case "$f1" in
                runtime)   layer_color="$B" ;;
                framework) layer_color="$M" ;;
                meta)      layer_color="$C" ;;
            esac
            echo -e "  ${layer_color}${BOLD}$f1${NC}"
        elif [[ "$typ" == "S" ]]; then
            local line_out="    ${G}●${NC} ${BOLD}$f1${NC} ${DIM}($f2)${NC}  detects: ${DIM}$f3${NC}"
            [[ -n "$f4" ]] && line_out+="  ${C}$f4${NC}"
            echo -e "$line_out"
        fi
    done
    echo ""
}

# ── Main command ───────────────────────────────────────────────────────
cmd_stack() {
    local project="" detect_only=false apply_flag=false list_flag=false
    local reset_flag=false dry_run=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --detect)   detect_only=true; shift ;;
            --apply)    apply_flag=true; shift ;;
            --list)     list_flag=true; shift ;;
            --reset)    reset_flag=true; shift ;;
            --dry-run)  dry_run=true; shift ;;
            -*)         _err "Unknown flag: $1"; return 1 ;;
            *)          project="$1"; shift ;;
        esac
    done

    # --list: show available stacks
    if $list_flag; then
        _stack_list
        return
    fi

    # Resolve project
    local proj_path="" proj_name="" account=""
    if [[ -n "$project" ]]; then
        local proj_data
        proj_data=$(_get_project "$project") || { _err "Project '$project' not found in registry."; return 1; }
        proj_path=$(_get_field "$proj_data" "path" "")
        proj_name="$project"
        account=$(_get_field "$proj_data" "account" "$(_default_account)")
    else
        # Try current directory
        proj_path="$(pwd)"
        # Look up in registry by path
        proj_name=$(python3 -c "
import json, os
with open('$CW_REGISTRY') as f: reg = json.load(f)
cwd = os.path.realpath('$proj_path')
for n, i in reg.items():
    if os.path.realpath(i.get('path', '')) == cwd:
        print(n); break
" 2>/dev/null)
        if [[ -z "$proj_name" ]]; then
            proj_name=$(basename "$proj_path")
            _warn "Project not in registry — using directory: ${C}$proj_path${NC}"
        else
            local proj_data
            proj_data=$(_get_project "$proj_name")
            account=$(_get_field "$proj_data" "account" "$(_default_account)")
        fi
    fi

    [[ -d "$proj_path" ]] || { _err "Project path not found: $proj_path"; return 1; }

    account="${account:-$(_default_account)}"
    local acct_dir; acct_dir="$(_harness_dir "$account" "${CW_HARNESS:-$CW_HARNESS_DEFAULT}")"

    # --reset: clear stack state
    if $reset_flag; then
        [[ -n "$proj_name" ]] && _stack_reset "$proj_name"
        return
    fi

    # Detect stacks
    echo -e "\n${BOLD}Stack Detection${NC} — ${C}$proj_path${NC}\n"
    local detected_raw
    detected_raw=$(_stack_detect "$proj_path")

    local detected=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && detected+=("$line")
    done <<< "$detected_raw"

    if [[ ${#detected[@]} -eq 0 ]]; then
        echo -e "  ${DIM}No stacks detected${NC}\n"
        return
    fi

    _stack_show "$proj_path" "${detected[@]}"
    echo ""

    # --detect: stop after showing
    if $detect_only; then
        return
    fi

    # --dry-run or --apply: skip confirmation
    if $dry_run; then
        _log "Dry run — showing what would be applied:\n"
        _stack_apply "$proj_name" "$proj_path" "$acct_dir" "true" "${detected[@]}"
        echo ""
        return
    fi

    if ! $apply_flag; then
        # Interactive confirmation
        read -rp "  Apply these stacks? [Y/n] " confirm
        [[ "$confirm" =~ ^[nN]$ ]] && { _log "Skipped."; return; }
    fi

    _log "Applying stacks...\n"
    _stack_apply "$proj_name" "$proj_path" "$acct_dir" "false" "${detected[@]}"
    echo ""
    _log "${G}✓${NC} Stacks applied to ${C}$proj_name${NC}"

    # Show previously applied if exists
    local prev
    prev=$(_stack_load_state "$proj_name" 2>/dev/null)
    if [[ -n "$prev" ]]; then
        local applied_at
        applied_at=$(echo "$prev" | tail -1)
        [[ "$applied_at" != "---" ]] && _dim "  Last applied: $applied_at"
    fi
    echo ""
}

# ════════════════════════════════════════════════════════════════════════════
# GSD — Get Shit Done workflow integration
# ════════════════════════════════════════════════════════════════════════════
cmd_gsd() {
    local subcmd="${1:-init}"; shift || true
    case "$subcmd" in
        init)  _gsd_init "$@" ;;
        sync)  _gsd_sync ;;
        *)     _err "Usage: cw gsd [init|sync]" ;;
    esac
}

_gsd_init() {
    local target="${1:-$(pwd)}"
    [[ -d "$target" ]] || { _err "Directory not found: $target"; return 1; }
    _log "Initializing GSD in: ${C}$target${NC}"
    if ! command -v npx &>/dev/null; then
        _err "npx not found. Install Node.js first."
        return 1
    fi
    if [[ -f "$target/STATE.md" ]]; then
        _warn "GSD already initialized (STATE.md exists). Skipping."
        return 0
    fi
    (cd "$target" && npx get-shit-done-cc@latest --claude --local)
    _log "GSD initialized in ${C}$target${NC}"
}

_gsd_sync() {
    _log "Syncing GSD to all active CW worktrees..."
    local sessions_dir="$CW_HOME/sessions"
    [[ -d "$sessions_dir" ]] || { _warn "No sessions directory found."; return 0; }
    local count=0
    for proj_dir in "$sessions_dir"/*/; do
        for space_dir in "$proj_dir"/*/; do
            local meta="$space_dir/session.json"
            [[ -f "$meta" ]] || continue
            local status worktree
            status=$(_session_field "$meta" status)
            [[ "$status" != "active" ]] && continue
            worktree=$(_session_field "$meta" worktree)
            [[ -d "$worktree" ]] || continue
            if [[ -f "$worktree/STATE.md" ]]; then
                _log "GSD already present: ${DIM}$worktree${NC}"
            else
                _log "Initializing GSD: ${C}$worktree${NC}"
                _gsd_init "$worktree"
                (( count++ )) || true
            fi
        done
    done
    _log "GSD sync complete. Initialized in ${Y}$count${NC} worktree(s)."
}

# ════════════════════════════════════════════════════════════════════════════
# CREATE — Bootstrap a new project from a description
# ════════════════════════════════════════════════════════════════════════════
cmd_create() {
    local description="" account="" team_flag=false team_prompt="" proj_name="" base_dir="" model_override="" harness_override=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --model|-m)    model_override="$2"; shift 2 ;;
            --account|-a)  account="$2"; shift 2 ;;
            --name|-n)     proj_name="$2"; shift 2 ;;
            --dir|-d)      base_dir="$2"; shift 2 ;;
            --harness|-H)  harness_override="$2"; shift 2 ;;
            --team)        team_flag=true; shift
                           if [[ $# -gt 0 && "$1" != -* && "$1" != http* ]]; then
                               team_prompt="$1"; shift
                           fi ;;
            -*)            shift ;;
            *)             description="$1"; shift ;;
        esac
    done

    [[ -z "$description" ]] && { _err "Usage: cw create \"<description or URL>\" [--account X] [--team]"; return 1; }

    # ── Parse URL source ──────────────────────────────────────────────
    local source="" source_url=""
    if [[ "$description" == http* ]]; then
        source_url="$description"
        if [[ "$description" == *linear.app* ]]; then
            source="linear"
        elif [[ "$description" == *notion.so* ]] || [[ "$description" == *notion.site* ]]; then
            source="notion"
        elif [[ "$description" == *github.com* ]]; then
            source="github"
        else
            source="url"
        fi
    fi

    # ── Pick account ──────────────────────────────────────────────────
    if [[ -z "$account" ]]; then
        local accounts=()
        for dir in "$CW_ACCOUNTS_DIR"/*/; do
            [[ -d "$dir" ]] || continue
            accounts+=("$(basename "$dir")")
        done
        if [[ ${#accounts[@]} -eq 0 ]]; then
            _err "No accounts. Run: cw account add <name>"
            return 1
        elif [[ ${#accounts[@]} -eq 1 ]]; then
            account="${accounts[0]}"
        else
            echo -e "\n${BOLD}Select account:${NC}"
            local i=1
            for a in "${accounts[@]}"; do
                echo -e "  ${C}$i${NC}) $a"
                ((i++))
            done
            echo ""
            read -rp "Account [1]: " choice
            choice=${choice:-1}
            account="${accounts[$((choice - 1))]}"
        fi
    fi
    [[ -d "$(_account_root "$account")" ]] || { _err "Account '$account' not found."; return 1; }

    # ── Project name ──────────────────────────────────────────────────
    if [[ -z "$proj_name" ]]; then
        if [[ -n "$source_url" ]]; then
            proj_name=$(echo "$source_url" | sed 's|.*/||' | sed 's|-[a-f0-9]*$||' | head -c 40)
        else
            # Ask Claude-style: derive from description
            read -rp "Project name: " proj_name
        fi
    fi
    [[ -z "$proj_name" ]] && { _err "Project name required."; return 1; }
    # Sanitize name
    proj_name=$(echo "$proj_name" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]/-/g' | sed 's/--*/-/g' | sed 's/^-//;s/-$//')

    local session_meta="$CW_HOME/sessions/$proj_name/task-init/session.json"
    local harness; harness=$(_resolve_harness "$account" "$proj_name" "$session_meta" "${harness_override:-$_CW_HARNESS_ENV}") || return 1
    CW_HARNESS="$harness"
    local acct_dir; acct_dir="$(_harness_dir "$account" "$CW_HARNESS")"
    local model; model="$(_resolve_model "$account" "$harness" create "$model_override" "$session_meta")"
    [[ -n "$model" ]] || _use_platform_default_model "$acct_dir"
    local provider; provider="$(_resolve_provider "$account" "$harness")"

    # ── Create directory ──────────────────────────────────────────────
    base_dir="${base_dir:-${CW_WORKSPACE:-$HOME/workspace}}"
    local proj_path="$base_dir/$proj_name"

    if [[ -d "$proj_path" ]]; then
        _warn "Directory already exists: $proj_path"
        read -rp "Use it anyway? [y/N] " c
        [[ "$c" =~ ^[yY]$ ]] || return 1
    else
        mkdir -p "$proj_path"
        _log "Created ${C}$proj_path${NC}"
    fi

    # ── Git init ──────────────────────────────────────────────────────
    if [[ ! -d "$proj_path/.git" ]]; then
        git -C "$proj_path" init -b main -q
        _log "Initialized git repo"
    fi

    # ── Register in CW ────────────────────────────────────────────────
    CW_R_FILE="$CW_REGISTRY" CW_R_NAME="$proj_name" CW_R_PATH="$proj_path" CW_R_ACCOUNT="$account" \
    CW_R_WHEN="$(date -u +%Y-%m-%dT%H:%M:%SZ)" python3 - <<'PYEOF'
import json, os
e = os.environ
f = e['CW_R_FILE']
try:
    with open(f) as fh: reg = json.load(fh)
except: reg = {}
reg[e['CW_R_NAME']] = {
    'path': e['CW_R_PATH'], 'account': e['CW_R_ACCOUNT'], 'type': 'fullstack',
    'registered': e['CW_R_WHEN']
}
with open(f, 'w') as fh: json.dump(reg, fh, indent=2)
PYEOF
    _log "Registered project ${C}$proj_name${NC} (account=${Y}$account${NC})"

    # ── Setup .claude dir & CLAUDE.md template ───────────────────────
    mkdir -p "$proj_path/.claude"
    if [[ ! -f "$proj_path/CLAUDE.md" ]]; then
        local tpl="$CW_HOME/templates/CLAUDE.fullstack.md"
        [[ -f "$tpl" ]] && cp "$tpl" "$proj_path/CLAUDE.md"
    fi

    # ── Build init prompt ─────────────────────────────────────────────
    local init_prompt=""
    _harness_load "$CW_HARNESS" || return 1
    if [[ -n "$source_url" ]] && ! harness_supports mcp; then
        case "$source" in
            linear)
                init_prompt="The project specification is the Linear issue/epic at $source_url. This harness has no Linear MCP, so if you cannot open it, ask the user to paste the specification." ;;
            notion)
                init_prompt="The project specification is the Notion page at $source_url. This harness has no Notion MCP, so if you cannot open it, ask the user to paste the specification." ;;
            github)
                init_prompt="Fetch this GitHub page for context: $source_url
Use it as reference for the project." ;;
            *)
                init_prompt="Reference URL: $source_url" ;;
        esac
        init_prompt="$init_prompt

"
    elif [[ -n "$source_url" ]]; then
        case "$source" in
            linear)
                init_prompt="Fetch this Linear issue/epic using the Linear MCP: $source_url
Use the content as the project specification." ;;
            notion)
                init_prompt="Fetch this Notion page using the Notion MCP: $source_url
Use the content as the project specification." ;;
            github)
                init_prompt="Fetch this GitHub page for context: $source_url
Use it as reference for the project." ;;
            *)
                init_prompt="Reference URL: $source_url" ;;
        esac
        init_prompt="$init_prompt

"
    fi

    init_prompt="${init_prompt}You are starting a brand new project from scratch.

Project: $proj_name
Working directory: $proj_path
Description: $description

Your job:
1. Analyze the description/spec and decide the tech stack, architecture, and structure
2. Scaffold the project (package.json/Cargo.toml/etc, directory structure, configs)
3. Build out the core functionality
4. Create a CLAUDE.md with project context for future sessions
5. Make an initial git commit when the scaffold is ready

IMPORTANT: When you're done building, ask the user:
\"Ready to push to GitHub. Which organization?\" and list options using: gh org list
Then create the repo with: gh repo create <org>/$proj_name --source . --push
If they want it on their personal account: gh repo create $proj_name --source . --push"

    if $team_flag && [[ -n "$team_prompt" ]]; then
        init_prompt="$init_prompt

Create an agent team to build this project in parallel:
$team_prompt"
    elif $team_flag; then
        init_prompt="$init_prompt

Create an agent team to build this project in parallel. Analyze the scope and split the work into logical domains (e.g. backend API, frontend UI, tests, infrastructure). Spawn teammates accordingly and coordinate the build."
    fi

    # ── Create session ────────────────────────────────────────────────
    local session_dir="$CW_HOME/sessions/$proj_name/task-init"
    mkdir -p "$session_dir"

    CW_S_PROJECT="$proj_name" CW_S_ACCOUNT="$account" CW_S_WORKTREE="$proj_path" \
    CW_S_SOURCE="$source" CW_S_SOURCE_URL="$source_url" CW_S_HARNESS="$harness" \
    CW_S_PROVIDER="$provider" CW_S_META="$session_meta" python3 - <<'PYEOF'
import json, os
from datetime import datetime, timezone
e = os.environ
meta = {
    'project': e['CW_S_PROJECT'], 'task': 'init', 'type': 'task',
    'account': e['CW_S_ACCOUNT'],
    'worktree': e['CW_S_WORKTREE'],
    'source': e['CW_S_SOURCE'], 'source_url': e['CW_S_SOURCE_URL'],
    'harness': e['CW_S_HARNESS'],
    'harness_session_id': '',
    'provider': e['CW_S_PROVIDER'],
    'status': 'active',
    'created': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    'last_opened': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
    'opens': 1
}
with open(e['CW_S_META'], 'w') as f: json.dump(meta, f, indent=2)
PYEOF

    # ── Launch Claude ─────────────────────────────────────────────────
    cd "$proj_path"
    _set_tab_title "create: $proj_name"

    export CW_PROJECT="$proj_name" CW_TASK="init" CW_TASK_TYPE="task" CW_ACCOUNT="$account"

    local team_env=""
    if $team_flag; then
        _harness_load "$CW_HARNESS" || return 1
        if harness_supports agent_teams; then
            team_env="CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1"
        else
            _degrade agent_teams "Agent teams not supported — running without a team" || true
        fi
    fi

    local prompt_file="$session_dir/init_prompt.txt"
    printf '%s' "$init_prompt" > "$prompt_file"

    _log "Launching Claude..."
    _dim "  Model: ${model:-$harness default}"
    [[ -n "$team_env" ]] && _log "Agent teams ${G}enabled${NC}"
    _ensure_statusline "$acct_dir"

    CW_HARNESS_DIR="$acct_dir" CW_SESSION_NAME="$account/$proj_name/init" CW_MODEL="$model" CW_PROVIDER="$provider"
    CW_TEAM_ENV="$team_env" CW_PROMPT="$(cat "$prompt_file")"
    _harness_load "$CW_HARNESS" || return 1
    _harness_context
    _harness_launch || { [[ -n "${_CW_LAUNCH_REFUSED:-}" ]] && return 1; }
    _record_harness_ref "$session_meta"

    unset CW_PROJECT CW_TASK CW_TASK_TYPE CW_ACCOUNT
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) CREATE $proj_name account=$account" >> "$CW_SESSIONS_LOG"

    # Tip: suggest running cw stack
    echo ""
    _log "${DIM}Tip: run ${C}cw stack $proj_name${DIM} to auto-configure Claude for your tech stack${NC}"
}

# ════════════════════════════════════════════════════════════════════════════
# HELP
# ════════════════════════════════════════════════════════════════════════════
cmd_help() {
    cat << EOF

${BOLD}CW — Coding Workspace${NC}

${BOLD}MAIN COMMANDS${NC}
  create "<description>" [opts]       Bootstrap new project from scratch
    --account, -a <account>           Which account to use
    --name, -n <name>                 Project name (prompted if omitted)
    --dir, -d <path>                  Base directory (default: ~/workspace)
    --team ["<prompt>"]               Use agent teams for parallel build
  work <project> <task>               Work on feature/bug (worktree + session)
    --base, -b <branch>              Base branch for worktree (default: auto-detect)
    --workflow, -w <type>            Apply workflow template (feature|bugfix|refactor|security-audit|docs)
  work <project> <task> --team        Launch with agent team (parallel work)
  work <project> <url>                Work from Linear/Notion/GitHub URL
  plan <project> "<description>"      Plan & split task into sub-worktrees
  review <project> <PR>               Review PR (persistent session)
  review <project> <url>              Review from GitHub PR URL
  loop <project> "<prompt>"           Recurring/self-paced Claude loop (no worktree)
    --every, -e <interval>            Fixed interval (30s, 5m, 2h); omit = self-paced
    --name <slug>                     Explicit session name (default: derived from prompt)
  open <project>                      Open project quick (no worktree)
  launch [account]                    Open the account's agent (no project; CW_HARNESS picks it)
  spaces [project]                    Show active spaces
    --json                            Machine-readable list of active spaces
  clean                               Remove stale worktrees/sessions
    --days, -d <N>                    Stale threshold (default: 7)
    --dry-run, -n                     Show what would be cleaned
    --force, -f                       Skip confirmation prompt

${BOLD}MANAGE${NC}
  --done                              Close a work/review space
  --list                              List active work/reviews

${BOLD}SETUP${NC}
  init                                Initialize CW
  account add <name>                  Create account profile
  account list                        List accounts
  account remove <name>               Remove account
  account login <name> --harness <h>  Authenticate an account
    --no-browser                      Headless / device-code login
    --with-api-key -                  Read an api key from stdin
  account migrate <name>              Move root claude state into <account>/claude/
    --dry-run, -n                     Show what would move, touch nothing
    --undo                            Move it back up to the account root
  project register [path] [opts]       Register project (path defaults to cwd)
    --account, -a <account>
    --type, -t <type>                 fullstack | api | knowledge | infra | agents
    --alias <name>                    Custom name (default: folder name)
  project remove <name>               Unregister project (keeps files)
  project list                        List projects
  project setup-mcps <name>           Configure GitHub/Linear/Notion/Slack
  project setup-agents <name>         Install agents and commands
  mcp add <name> <url> [scope]        Add HTTP MCP to account
  mcp add <name> [scope] -- <cmd>     Add stdio MCP to account
  mcp remove <name> [scope]           Remove MCP from account
  mcp list [scope]                    List MCPs on account
    [scope]: --account <a> | <project>  (default: default account)
  stack [project] [flags]             Auto-configure Claude for tech stack
    --detect                          Only detect (don't apply)
    --apply                           Apply without confirmation
    --list                            List available stacks
    --reset                           Clear applied stack state
    --dry-run                         Show what would be done

${BOLD}INFO${NC}
  dashboard                           Full workspace overview
  orky                                Launch Orky visual dashboard (web UI); forge works too
  status                              Quick status
  stats [project]                     Session metrics and productivity stats
  doctor                              Health check — verify setup and diagnose issues
    --json                            Machine-readable account x harness matrix
  harness list                        Show installed coding-agent drivers
  harness doctor                      Alias for cw doctor
  help                                This help
  version                             Show version

${BOLD}GLOBAL FLAGS${NC}
  --skip-permissions                  Skip Claude permission prompts for this run
                                      (sets --dangerously-skip-permissions)
                                      Can also be set permanently in ~/.cw/config.yaml:
                                        skip_permissions: true
                                      Or via env: CW_CLAUDE_FLAGS="--dangerously-skip-permissions"
  --harness, -H <name>                 Run this command on a specific harness
                                      (claude | codex | pi | opencode)
                                      Accepted by work, review, loop, plan,
                                      create, open, account login/add and
                                      project register

${BOLD}EXAMPLES${NC}
  cw create "SaaS de analytics con Stripe"          # New project from description
  cw create "CLI tool en Rust" --team               # With agent teams
  cw create https://notion.so/.../spec -a work      # From Notion spec

  cw work daycast fix-auth                          # New task
  cw work daycast fix-auth -w bugfix                # With bugfix workflow
  cw work daycast NEW-789 --workflow feature         # Feature workflow
  cw work daycast https://linear.app/.../NEW-789    # From Linear URL
  cw work daycast fix-auth                          # Resume (auto --continue)
  cw work daycast fix-auth --done                   # Close and cleanup
  cw work daycast big-feat --team                   # Launch with agent team (auto-split)

  cw plan daycast "migrate auth to OAuth2"          # Plan & auto-split into sub-tasks
  cw review triton 123                              # New PR review
  cw review triton https://github.com/.../pull/123  # From GitHub URL
  cw review triton 123 --done                       # Close review

  cw spaces                                         # All active spaces
  cw open daycast                                   # Quick open (no worktree)
  cw dashboard                                      # Full overview
  cw stats                                          # Session metrics
  cw doctor                                         # Health check

  cw stack --list                                    # Available stacks
  cw stack my-app --detect                           # Detect stack (no apply)
  cw stack my-app --dry-run                          # Show what would be applied
  cw stack my-app                                    # Detect + confirm + apply

${BOLD}INTEGRATIONS${NC}
  cw gsd:init [path]                Initialize GSD workflow in a worktree
  cw gsd:sync                       Initialize GSD in all active worktrees

${BOLD}TIPS${NC}
  Cmd + number        Jump to tab
  Cmd + arrow         Next/previous tab
  Cmd + T             New tab
  Cmd + D             Split vertical
  Cmd + Shift + D     Split horizontal

EOF
}

# ════════════════════════════════════════════════════════════════════════════
# MAIN
# ════════════════════════════════════════════════════════════════════════════
main() {
    # Parse global flags before command
    _CW_SKIP_PERMS="false"
    # capture the caller's CW_HARNESS before any command starts resolving it
    _CW_HARNESS_ENV="${CW_HARNESS:-}"
    local args=()
    for arg in "$@"; do
        case "$arg" in
            --skip-permissions) _CW_SKIP_PERMS="true" ;;
            *) args+=("$arg") ;;
        esac
    done
    set -- "${args[@]+"${args[@]}"}"

    _resolve_claude_flags

    local cmd="${1:-help}"; shift || true
    case "$cmd" in
        init)       cmd_init "$@" ;;
        account)    cmd_account "$@" ;;
        project)    cmd_project "$@" ;;
        open)       cmd_open "$@" ;;
        review)     cmd_review "$@" ;;
        loop)       cmd_loop "$@" ;;
        work)       cmd_work "$@" ;;
        create)     cmd_create "$@" ;;
        plan)       cmd_plan "$@" ;;
        spaces)     cmd_spaces "$@" ;;
        clean)      cmd_clean "$@" ;;
        launch)     cmd_launch "$@" ;;
        dashboard)  cmd_dashboard "$@" ;;
        orky|forge) cmd_orky "$@" ;;
        arcade)     cmd_arcade "$@" ;;
        status)     cmd_status "$@" ;;
        stats)      cmd_stats "$@" ;;
        doctor)     cmd_doctor "$@" ;;
        harness)    cmd_harness "$@" ;;
        stack)      cmd_stack "$@" ;;
        mcp)        cmd_mcp "$@" ;;
        gsd|gsd:init|gsd:sync) cmd_gsd "${cmd#gsd:}" "$@" ;;
        help|-h|--help) cmd_help ;;
        version|-v|--version) echo "cw $CW_VERSION" ;;
        *) _err "Unknown: $cmd"; cmd_help; exit 1 ;;
    esac
}

# only run when executed, so tests can source the script
[[ "${BASH_SOURCE[0]}" == "$0" ]] && main "$@"
