#!/usr/bin/env bash
# GitHub Enterprise Git operations using a GitHub App installation token.
# Actions: clone, add, commit, fetch, pull, push, ls-remote, submodule, check,
#          session, token, revoke, config (plus plain git pass-through)
#
# Sourced by bin/rk, which runs with `set -euo pipefail`.
# Compatible with bash 3.2+ (macOS) and later.
#
# Exit codes: 0 success, 1 general error, 2 usage/configuration error,
#             3 network/API error (authentication, permission, availability).

# Configuration keys that may be set in the environment or a config file.
_GHA_CONFIG_KEYS="GH_APP_ID GH_APP_INSTALLATION_ID GH_APP_PRIVATE_KEY GH_HOST GH_API_URL GIT_USER_NAME GIT_USER_EMAIL GIT_APP_PROFILE GIT_APP_RETRIES GIT_APP_RETRY_DELAY GIT_APP_LOG_LEVEL GIT_APP_LOG_FILE"

_GHA_ENV_KEYS=""          # config keys that were set in the environment (env wins over files)
_GHA_LOG_LEVEL=2          # 0=error 1=warn 2=info 3=debug
_GHA_CLI_LEVEL=""         # level forced by --verbose/--quiet
_GHA_CONFIG_FILE=""       # explicit --config / GIT_APP_CONFIG
_GHA_CLI_PROFILE=""       # --profile
_GHA_PROFILE=""           # effective profile ("" = none)
_GHA_PROFILES=""          # profile names found in config files
_GHA_DRY_RUN=0            # 1 = validate locally only, no network, no token
_GHA_TOKEN=""             # installation token (memory only)
_GHA_JWT=""               # App JWT (memory only)
_GHA_SESSION_REUSED=0     # 1 = token came from an enclosing `git-app session`
_GHA_EXTRA_PERMS=""       # extra App permissions requested with token/session (e.g. "pull_requests issues")
_GHA_KEEP_TOKEN=0         # 1 = do not revoke the token on exit (`git-app token`)
_GHA_TOKEN_EXPIRES=""     # expires_at of the minted token (informational)
_GHA_TMP_DIR=""
_GHA_API_BASE=""
_GHA_ASKPASS=""
_GHA_REPO_OWNER=""
_GHA_REPO_NAME=""
_GHA_HTTP_CODE=""
_GHA_HTTP_BODY=""
_GHA_NORMALIZED_URL=""
_GHA_RCFG_K=()            # per-process git config keys for remotes (_gha_remote_cfg)
_GHA_RCFG_V=()            # ... and their values
_GHA_CFG_ENV=()           # GIT_CONFIG_COUNT/KEY_n/VALUE_n built from them
_GHA_KEY_FILE=""
_GHA_PROXY=""             # proxy from git's http.<GH_HOST>.proxy (passed to curl)
_GHA_TOKEN_REPOS=""       # lower-case "owner/repo" list _GHA_TOKEN is valid for ("*" = all)

# Submodule update state (_gha_sm_update).
_GHA_SM_OPTS=()           # git submodule update options passed through (no --recursive)
_GHA_SM_INIT=0            # 1 = --init
_GHA_SM_RECURSIVE=0       # 1 = --recursive (git-app walks the levels itself)
_GHA_SM_REMOTE=0          # 1 = --remote
_GHA_SM_NOFETCH=0         # 1 = -N/--no-fetch given by the user
_GHA_SM_DEPTH=""          # --depth value, also used for git-app's own fetches
_GHA_SM_QUIET=0           # 1 = -q/--quiet
_GHA_SM_GH_NAMES=()       # submodules on GH_HOST: name, path, clean URL, owner/repo
_GHA_SM_GH_PATHS=()
_GHA_SM_GH_URLS=()
_GHA_SM_GH_REPOS=()
_GHA_SM_OTHER_PATHS=()    # submodules on other hosts (no token)

# Parsed config entries, in file/precedence order (parallel arrays).
_GHA_CFG_N=0
_GHA_CFG_SEC=()
_GHA_CFG_KEY=()
_GHA_CFG_VAL=()
_GHA_CFG_SRC=()

# Result of _gha_parse_git_args: positional arguments and git pass-through options.
_GHA_POS=()
_GHA_OPTS=()
# Git command (without the leading `git -c credential.helper=`) to execute.
_GHA_CMD=()

# --------------------------------------------------------------------------
# Help / version
# --------------------------------------------------------------------------
git_app_usage() {
    cat <<EOF
Usage:
    rk git-app [global options] <action> [action options] [args]
    git-app    [global options] <action> [action options] [args]

Actions:
    clone [git-clone options] <https-repo-url> [directory]
    add [paths...]                    (default: add -A)
    commit "message" | commit [git-commit options]
    fetch [git-fetch options] [remote] [refspec...]
    pull  [git-pull options]  [remote] [refspec...]
    push  [git-push options]  [remote] [refspec...]
    ls-remote [remote | repo-url]     List references in a remote repository
    submodule update [--init] [--recursive] [--remote] [git options] [--] [<path>...]
                                      Clone/fetch submodules on GH_HOST with ONE
                                      token for all their repositories. Other
                                      hosts use your own git credentials.
    submodule <init|status|sync|...>  Plain 'git submodule', no token
    check [repo-url | remote]         Validate configuration, App, installation
                                      and (optionally) repository access
    session [--write] [--pull-requests] [--issues] [--all-repos | --repo <url|remote>] [-- command [args...]]
                                      Mint ONE token, run a command or shell with
                                      it, and revoke it on exit. git-app calls
                                      made inside reuse the token.
    token [--write] [--pull-requests] [--issues] [--all-repos | --repo <url|remote>]
                                      Mint ONE token and print ONLY the token on
                                      stdout. It is NOT revoked: it stays valid
                                      until it expires (1 hour). Use it as
                                          TOKEN=\$(git-app token --all-repos)
                                          TOKEN=\$(git-app token --repo <url>)
                                      Revoke early with: git-app revoke
    revoke                            Revoke the token in \$GH_APP_TOKEN (or stdin)
    config [show]                     Show effective configuration and sources
    config init                       Create a config file template
    config profiles                   List profile names
    config <git config args>          Any other arguments run 'git config' in the
                                      current directory, e.g.
                                          git-app config --global advice.detachedHead false
                                      Values with credentials (user:secret@,
                                      x-access-token, gh*_ tokens) are refused.
    <other git command> [args]        e.g. status, checkout, switch, log: run as
                                      'git <command>' in the current directory,
                                      without a token
    help | version

Global options (before the action):
    --profile <name>  Use the [name] section of the config files
    --config <file>   Extra config file (highest file precedence)
    --dry-run         Validate locally, show what would happen; no network
                      calls, no token minted, nothing modified
    --verbose         Debug logging
    --quiet           Only warnings and errors
    -h, --help        Show this help
    -V, --version     Show version

Git options are passed through to git after the action, for example:
    git-app clone --depth 1 --branch main https://host/org/repo.git
    git-app fetch --prune --tags origin
    git-app pull --rebase origin main
    git-app push --force-with-lease origin main
    git-app push --tags origin
Options that take a value work as "--opt value" for the common ones and always
as "--opt=value". Use "--" to end options. Options that could redirect the
token to another server or run external programs (--repo, --upload-pack,
--receive-pack, --exec, and clone -c/--config for credential/url/hook keys)
are refused. "push" with no refspec pushes the current branch, except with
--tags/--all/--mirror; "push --delete" always needs an explicit branch.
clone --recurse-submodules (or --recursive) clones first, then runs the
authenticated "submodule update --init --recursive" in the new working tree.

Configuration (environment variables override config files):
    GH_APP_ID            GitHub App ID (or client ID)
    GH_APP_INSTALLATION_ID   App installation ID
    GH_APP_PRIVATE_KEY       Path to the App private-key PEM (unencrypted, mode 600)
    GH_HOST              e.g. https://github.example.com (or https://github.com)
    GH_API_URL           API base URL (auto-detected: https://api.github.com or \$GH_HOST/api/v3)
    GIT_USER_NAME / GIT_USER_EMAIL   Commit identity (both required for commit and push)
    GIT_APP_PROFILE      Default profile (same as --profile)
    GIT_APP_RETRIES      Retries on HTTP 429/5xx (default 3, 0 disables)
    GIT_APP_RETRY_DELAY  Base back-off in seconds (default 2, doubles per retry)
    GIT_APP_LOG_LEVEL    error | warn | info | debug (default: info)
    GIT_APP_LOG_FILE     Also append logs (tokens redacted) to this file

Config files, lowest to highest precedence:
    /etc/rk-cli-utils/git-app.conf
    \${XDG_CONFIG_HOME:-~/.config}/rk-cli-utils/git-app.conf
    \$GIT_APP_CONFIG or --config <file>
Files hold KEY=VALUE lines. Keys before any [section] are defaults; a [name]
section holds a profile whose values override the defaults. A top-level
GIT_APP_PROFILE=name selects the default profile. Files are parsed, never
executed, and secrets (tokens) are never read from them.
Any key the environment and these files leave unset is read from git config:
git-app.<key> in lower case with "_" as "-" (e.g. git-app.gh-app-id), profiles
as [git-app "<name>"], and GIT_USER_NAME/GIT_USER_EMAIL also from
user.name/user.email. A required key found nowhere is an error.
GIT_APP_LOG_LEVEL=warn (or --quiet) hides git-app's INFO lines everywhere.

Notes:
    push requires the App to have Contents: Read and write permission.
    token/session request Contents: read by default. --write raises Contents to
    write; --pull-requests and --issues each add that permission as write. The
    flags combine, and the App must already hold every permission requested.
    Run add/commit/fetch/pull/push from inside the target Git working tree.
    "origin" is the Git remote name, not the local directory name.
    A session token is held in memory and in the environment of the session
    command only (GIT_APP_SESSION_*); it is valid for the one repository.
    "token" output is a live credential: keep it in a variable, never in a file
    in the repo, an image layer or a log. For docker build prefer a build
    secret (docker build --secret id=gh_token,env=TOKEN) over --build-arg.
    Shell completion: see completions/ (installed by the packages).
    Exit codes: 0 ok, 1 error, 2 usage/config error, 3 network/API error.
EOF
}

git_app_version() {
    printf 'git-app (rk-cli-utils) %s\n' "${VERSION:-dev}"
}

# --------------------------------------------------------------------------
# Logging (stderr, with secret redaction)
# --------------------------------------------------------------------------
_gha_level_num() {
    case "$1" in
        error) echo 0 ;;
        warn | warning) echo 1 ;;
        info) echo 2 ;;
        debug) echo 3 ;;
        *) return 1 ;;
    esac
}

_gha_redact() {
    local msg="$1"
    if [[ -n "$_GHA_TOKEN" ]]; then msg="${msg//"$_GHA_TOKEN"/***REDACTED***}"; fi
    if [[ -n "$_GHA_JWT" ]]; then msg="${msg//"$_GHA_JWT"/***REDACTED***}"; fi
    # Defence in depth: mask anything that looks like a GitHub token or a JWT.
    if [[ "$msg" == *gh?_* || "$msg" == *eyJ* ]]; then
        msg="$(printf '%s' "$msg" | sed -E \
            -e 's/gh[pousr]_[A-Za-z0-9]{16,}/***REDACTED***/g' \
            -e 's/eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*/***REDACTED***/g')"
    fi
    printf '%s' "$msg"
}

_gha_log() {
    local level="$1" n msg tag
    shift
    n="$(_gha_level_num "$level")" || n=2
    if (( n > _GHA_LOG_LEVEL )); then return 0; fi
    msg="$(_gha_redact "$*")"
    tag="$(printf '%s' "$level" | tr '[:lower:]' '[:upper:]')"
    printf '[git-app] %-5s %s\n' "$tag" "$msg" >&2
    if [[ -n "${GIT_APP_LOG_FILE:-}" ]]; then
        (
            umask 077
            printf '%s %-5s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$tag" "$msg" \
                >> "$GIT_APP_LOG_FILE"
        ) 2>/dev/null || true
    fi
    return 0
}

# _gha_fail <exit-code> <message> [hint]
_gha_fail() {
    local code="$1"
    _gha_log error "$2"
    if [[ -n "${3:-}" ]]; then _gha_log error "  hint: $3"; fi
    exit "$code"
}

# --------------------------------------------------------------------------
# Small helpers
# --------------------------------------------------------------------------
_gha_stat_mode() { stat -L -c '%a' "$1" 2>/dev/null || stat -L -f '%Lp' "$1" 2>/dev/null; }
_gha_stat_uid() { stat -L -c '%u' "$1" 2>/dev/null || stat -L -f '%u' "$1" 2>/dev/null; }

_gha_lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# Shell-quote a command for display.
_gha_quote_cmd() {
    local out="" a
    for a in "$@"; do out="$out $(printf '%q' "$a")"; done
    printf '%s' "${out# }"
}

_gha_require_commands() {
    local c
    for c in "$@"; do
        command -v "$c" >/dev/null 2>&1 || _gha_fail 2 "Required command not found: $c"
    done
}

_gha_user_config_path() {
    printf '%s/rk-cli-utils/git-app.conf' "${XDG_CONFIG_HOME:-$HOME/.config}"
}

# --------------------------------------------------------------------------
# Configuration management (files, profiles, precedence)
# --------------------------------------------------------------------------
_gha_load_config_file() {
    local file="$1" mode uid line key val lineno=0 section=""
    local re='^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=(.*)$'
    local sre='^[[:space:]]*\[([A-Za-z0-9._-]+)\][[:space:]]*(#.*)?$'

    mode="$(_gha_stat_mode "$file")" || mode=""
    uid="$(_gha_stat_uid "$file")" || uid=""
    [[ -n "$mode" && -n "$uid" ]] || _gha_fail 2 "Cannot inspect config file: $file"
    if [[ "$uid" != "$(id -u)" && "$uid" != "0" ]]; then
        _gha_fail 2 "Config file must be owned by you or root: $file"
    fi
    if (( (8#$mode & 8#022) != 0 )); then
        _gha_fail 2 "Config file is writable by group/others ($mode): $file" "chmod go-w '$file'"
    fi

    _gha_log debug "Loading config file: $file"
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        line="${line%$'\r'}"
        if [[ "$line" =~ ^[[:space:]]*(#|$) ]]; then continue; fi
        if [[ "$line" =~ $sre ]]; then
            section="${BASH_REMATCH[1]}"
            case " $_GHA_PROFILES " in
                *" $section "*) ;;
                *) _GHA_PROFILES="$_GHA_PROFILES $section" ;;
            esac
            continue
        fi
        if ! [[ "$line" =~ $re ]]; then
            _gha_fail 2 "$file:$lineno: invalid line (expected KEY=VALUE or [profile])"
        fi
        key="${BASH_REMATCH[2]}"
        val="${BASH_REMATCH[3]}"
        val="${val#"${val%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"
        if [[ ${#val} -ge 2 && ( "${val:0:1}" == '"' || "${val:0:1}" == "'" ) \
            && "${val: -1}" == "${val:0:1}" ]]; then
            val="${val:1:${#val}-2}"
        fi

        case " $_GHA_CONFIG_KEYS " in
            *" $key "*) ;;
            *)
                case "$key" in
                    *TOKEN* | *SECRET* | *PASSWORD*)
                        _gha_fail 2 "$file:$lineno: secret key '$key' is not allowed in config files" \
                            "Tokens are generated per operation and are never read from configuration."
                        ;;
                esac
                _gha_log warn "$file:$lineno: ignoring unknown key '$key'"
                continue
                ;;
        esac
        if [[ "$key" == "GIT_APP_PROFILE" && -n "$section" ]]; then
            _gha_log warn "$file:$lineno: GIT_APP_PROFILE is only valid outside [sections]; ignored"
            continue
        fi

        _GHA_CFG_SEC[_GHA_CFG_N]="$section"
        _GHA_CFG_KEY[_GHA_CFG_N]="$key"
        _GHA_CFG_VAL[_GHA_CFG_N]="$val"
        _GHA_CFG_SRC[_GHA_CFG_N]="$file"
        _GHA_CFG_N=$((_GHA_CFG_N + 1))
    done < "$file"
}

# Apply parsed entries: defaults first, then the selected profile on top.
# Environment variables always win.
_gha_apply_config() {
    local pass i key sec val src
    for pass in base profile; do
        for ((i = 0; i < _GHA_CFG_N; i++)); do
            sec="${_GHA_CFG_SEC[i]}"
            key="${_GHA_CFG_KEY[i]}"
            if [[ "$pass" == "base" ]]; then
                [[ -z "$sec" ]] || continue
            else
                [[ -n "$_GHA_PROFILE" && "$sec" == "$_GHA_PROFILE" ]] || continue
            fi
            [[ "$key" != "GIT_APP_PROFILE" ]] || continue
            case " $_GHA_ENV_KEYS " in *" $key "*) continue ;; esac

            val="${_GHA_CFG_VAL[i]}"
            case "$key" in
                GH_APP_PRIVATE_KEY | GIT_APP_LOG_FILE)
                    if [[ "$val" == "~/"* ]]; then val="$HOME/${val#\~/}"; fi ;;
            esac
            src="${_GHA_CFG_SRC[i]}"
            if [[ -n "$sec" ]]; then src="$src [$sec]"; fi
            printf -v "$key" '%s' "$val"
            printf -v "_GHA_SRC_$key" '%s' "$src"
        done
    done
}

# --------------------------------------------------------------------------
# git config as a second source
# --------------------------------------------------------------------------
# Every git-app key can also be set in git config, in a "git-app" section:
#     GH_APP_ID  ->  git-app.gh-app-id      (lower case, "_" -> "-")
#     [git-app "work"] gh-host = ...        (profile "work")
# GIT_USER_NAME / GIT_USER_EMAIL also fall back to git's user.name / user.email.
# git config is read with git's normal scopes (system, global, local).

# _gha_git_cfg_name <KEY>: the git config variable name for a git-app key.
_gha_git_cfg_name() {
    local n
    n="$(_gha_lower "$1")"
    printf '%s' "${n//_/-}"
}

# _gha_git_cfg_get <git-config-key>
# Prints "<origin><TAB><value>" for the effective value, or nothing.
_gha_git_cfg_get() {
    git config --show-origin --get "$1" 2>/dev/null || true
}

# Profile names defined as [git-app "<name>"] sections in git config.
_gha_git_cfg_profiles() {
    local key p
    while IFS= read -r key; do
        p="${key#git-app.}"
        [[ "$p" == *.* ]] || continue
        p="${p%.*}"
        [[ "$p" =~ ^[A-Za-z0-9._-]+$ ]] || continue
        case " $_GHA_PROFILES " in
            *" $p "*) ;;
            *) _GHA_PROFILES="$_GHA_PROFILES $p" ;;
        esac
    done < <(git config --name-only --get-regexp '^git-app\.' 2>/dev/null || true)
}

# Fills every key that the environment and the git-app config files left
# unset from git config: git-app.<profile>.<key>, then git-app.<key>, then (for
# the commit identity) user.name / user.email.
_gha_apply_git_config() {
    local k name cand out origin val
    local -a cands=()
    for k in $_GHA_CONFIG_KEYS; do
        [[ -z "${!k}" ]] || continue
        [[ "$k" != "GIT_APP_PROFILE" ]] || continue
        name="$(_gha_git_cfg_name "$k")"
        cands=()
        if [[ -n "$_GHA_PROFILE" ]]; then cands+=("git-app.${_GHA_PROFILE}.${name}"); fi
        cands+=("git-app.${name}")
        case "$k" in
            GIT_USER_NAME) cands+=("user.name") ;;
            GIT_USER_EMAIL) cands+=("user.email") ;;
        esac
        for cand in "${cands[@]}"; do
            out="$(_gha_git_cfg_get "$cand")"
            [[ -n "$out" ]] || continue
            origin="${out%%$'\t'*}"
            val="${out#*$'\t'}"
            [[ -n "$val" ]] || continue
            case "$k" in
                GH_APP_PRIVATE_KEY)
                    # Only a path: a PEM key does not belong in git config.
                    if grep -q "BEGIN .*PRIVATE KEY" <<< "$val"; then
                        _gha_fail 2 "git config $cand contains a private key; set it to the path of the PEM file instead."
                    fi
                    if [[ "$val" == \~/* ]]; then val="$HOME/${val#\~/}"; fi ;;
                GIT_APP_LOG_FILE)
                    if [[ "$val" == \~/* ]]; then val="$HOME/${val#\~/}"; fi ;;
            esac
            printf -v "$k" '%s' "$val"
            printf -v "_GHA_SRC_$k" '%s' "git config $cand (${origin#file:})"
            break
        done
    done
}

_gha_load_config() {
    local k f i profile_src="" out
    _GHA_ENV_KEYS=""
    for k in $_GHA_CONFIG_KEYS; do
        if [[ -n "${!k:-}" ]]; then
            _GHA_ENV_KEYS="$_GHA_ENV_KEYS $k"
            printf -v "_GHA_SRC_$k" '%s' "environment"
        else
            printf -v "$k" '%s' ""
            printf -v "_GHA_SRC_$k" '%s' "unset"
        fi
    done

    for f in "/etc/rk-cli-utils/git-app.conf" "$(_gha_user_config_path)"; do
        if [[ -f "$f" ]]; then _gha_load_config_file "$f"; fi
    done

    f="${_GHA_CONFIG_FILE:-${GIT_APP_CONFIG:-}}"
    if [[ -n "$f" ]]; then
        [[ -f "$f" ]] || _gha_fail 2 "Config file not found: $f"
        _gha_load_config_file "$f"
    fi
    _gha_git_cfg_profiles

    # Profile: --profile > environment > top-level GIT_APP_PROFILE in files
    # > git config git-app.git-app-profile.
    _GHA_PROFILE=""
    if [[ -n "$_GHA_CLI_PROFILE" ]]; then
        _GHA_PROFILE="$_GHA_CLI_PROFILE"
        profile_src="--profile"
    elif [[ -n "$GIT_APP_PROFILE" ]]; then
        _GHA_PROFILE="$GIT_APP_PROFILE"
        profile_src="environment"
    else
        for ((i = 0; i < _GHA_CFG_N; i++)); do
            if [[ -z "${_GHA_CFG_SEC[i]}" && "${_GHA_CFG_KEY[i]}" == "GIT_APP_PROFILE" ]]; then
                _GHA_PROFILE="${_GHA_CFG_VAL[i]}"
                profile_src="${_GHA_CFG_SRC[i]}"
            fi
        done
        if [[ -z "$_GHA_PROFILE" ]]; then
            out="$(_gha_git_cfg_get git-app.git-app-profile)"
            if [[ -n "$out" ]]; then
                _GHA_PROFILE="${out#*$'\t'}"
                out="${out%%$'\t'*}"
                profile_src="git config git-app.git-app-profile (${out#file:})"
            fi
        fi
    fi
    if [[ -n "$_GHA_PROFILE" ]]; then
        [[ "$_GHA_PROFILE" =~ ^[A-Za-z0-9._-]+$ ]] ||
            _gha_fail 2 "Invalid profile name: $_GHA_PROFILE"
        case " $_GHA_PROFILES " in
            *" $_GHA_PROFILE "*) ;;
            *) _gha_fail 2 "Profile '$_GHA_PROFILE' not found in the git-app config files or git config." \
                "Available profiles:${_GHA_PROFILES:- (none)}. Define a [$_GHA_PROFILE] section in $(_gha_user_config_path), or a [git-app \"$_GHA_PROFILE\"] section in git config." ;;
        esac
    fi
    GIT_APP_PROFILE="$_GHA_PROFILE"
    _GHA_SRC_GIT_APP_PROFILE="${profile_src:-unset}"

    _gha_apply_config
    _gha_apply_git_config

    # Defaults and validation for retry/log settings.
    if [[ -z "$GIT_APP_RETRIES" ]]; then
        GIT_APP_RETRIES=3
        _GHA_SRC_GIT_APP_RETRIES="default"
    fi
    if [[ -z "$GIT_APP_RETRY_DELAY" ]]; then
        GIT_APP_RETRY_DELAY=2
        _GHA_SRC_GIT_APP_RETRY_DELAY="default"
    fi
    [[ "$GIT_APP_RETRIES" =~ ^[0-9]+$ && "$GIT_APP_RETRIES" -le 10 ]] ||
        _gha_fail 2 "GIT_APP_RETRIES must be a number from 0 to 10: $GIT_APP_RETRIES"
    [[ "$GIT_APP_RETRY_DELAY" =~ ^[0-9]+$ && "$GIT_APP_RETRY_DELAY" -le 30 ]] ||
        _gha_fail 2 "GIT_APP_RETRY_DELAY must be a number from 0 to 30: $GIT_APP_RETRY_DELAY"

    # Log level: CLI flag > config/env > default.
    if [[ -n "$_GHA_CLI_LEVEL" ]]; then
        _GHA_LOG_LEVEL="$(_gha_level_num "$_GHA_CLI_LEVEL")"
    elif [[ -n "$GIT_APP_LOG_LEVEL" ]]; then
        _GHA_LOG_LEVEL="$(_gha_level_num "$GIT_APP_LOG_LEVEL")" ||
            _gha_fail 2 "Invalid GIT_APP_LOG_LEVEL: $GIT_APP_LOG_LEVEL" "Use error, warn, info or debug."
    fi
}

_gha_config_show() {
    local k src val display_val
    printf '%-20s %-40s %s\n' "KEY" "VALUE" "SOURCE"
    for k in $_GHA_CONFIG_KEYS; do
        val="${!k}"
        display_val="$val"
        if [[ "$k" == "GH_APP_PRIVATE_KEY" ]] && grep -q "BEGIN .*PRIVATE KEY" <<< "$val"; then
            display_val="(in-memory PEM key)"
        fi
        src="_GHA_SRC_$k"
        printf '%-20s %-40s %s\n' "$k" "${display_val:--}" "${!src}"
    done
}

_gha_config_profiles() {
    local p
    for p in $_GHA_PROFILES; do printf '%s\n' "$p"; done
}

_gha_config_init() {
    local path dir
    path="$(_gha_user_config_path)"
    dir="$(dirname "$path")"
    [[ ! -e "$path" ]] || _gha_fail 2 "Config file already exists: $path"
    mkdir -p "$dir"
    chmod 700 "$dir"
    (
        umask 077
        cat > "$path" <<'CONF_EOF'
# git-app configuration (KEY=VALUE, no shell expansion).
# Environment variables override these values.
# Never put tokens here; they are generated per operation.

# --- Defaults (used when no profile overrides them) ---
GH_APP_ID=
GH_APP_INSTALLATION_ID=
GH_APP_PRIVATE_KEY=~/.ssh/github-app-private-key.pem
GH_HOST=https://github.example.com
# GH_API_URL=https://github.example.com/api/v3

# GIT_USER_NAME=Your Name
# GIT_USER_EMAIL=you@example.com

# GIT_APP_RETRIES=3
# GIT_APP_RETRY_DELAY=2
# GIT_APP_LOG_LEVEL=info
# GIT_APP_LOG_FILE=~/.local/state/rk-cli-utils/git-app.log

# Profile used when --profile / GIT_APP_PROFILE are not given:
# GIT_APP_PROFILE=work

# --- Profiles: select with --profile <name>; values override the defaults ---
# [work]
# GH_HOST=https://github.work.example.com
# GH_APP_ID=1234
# GH_APP_INSTALLATION_ID=5678
# GH_APP_PRIVATE_KEY=~/.ssh/work-app.pem
#
# [oss]
# GH_HOST=https://github.com
# GH_API_URL=https://api.github.com
# GH_APP_ID=4321
# GH_APP_INSTALLATION_ID=8765
# GH_APP_PRIVATE_KEY=~/.ssh/oss-app.pem
CONF_EOF
    )
    _gha_log info "Created config template: $path (mode 600)"
}

_gha_require_remote_config() {
    local k missing=""
    for k in GH_APP_ID GH_APP_PRIVATE_KEY GH_HOST; do
        if [[ -z "${!k}" ]]; then missing="$missing $k"; fi
    done
    [[ -z "$missing" ]] || _gha_fail 2 "Missing required configuration:$missing" \
        "Not found in the environment, the git-app config files ($(_gha_user_config_path)) or git config (git-app.<key>, e.g. git config --global git-app.gh-app-id 1234). 'rk git-app config init' creates a template."

    [[ "$GH_APP_ID" =~ ^[A-Za-z0-9._-]+$ ]] ||
        _gha_fail 2 "GH_APP_ID contains invalid characters."
    if [[ -n "$GH_APP_INSTALLATION_ID" ]]; then
        [[ "$GH_APP_INSTALLATION_ID" =~ ^[0-9]+$ ]] ||
            _gha_fail 2 "GH_APP_INSTALLATION_ID must be numeric."
    fi

    _gha_configure_api_base
}

# Validate and establish the API base URL.
# Enforces strict origin and path boundaries to prevent credential leakage.
_gha_configure_api_base() {
    GH_HOST="${GH_HOST%/}"
    [[ "$GH_HOST" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] ||
        _gha_fail 2 "GH_HOST must look like https://host (HTTPS only, no path): $GH_HOST"

    local host_authority="${GH_HOST#https://}"
    local host_lower="$(_gha_lower "$GH_HOST")"

    if [[ -n "${GH_API_URL:-}" ]]; then
        local api_url="${GH_API_URL%/}"
        [[ "$api_url" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/.*)?$ ]] ||
            _gha_fail 2 "GH_API_URL must be a valid HTTPS URL: $GH_API_URL"

        if [[ "$api_url" == *"@"* ]]; then
            _gha_fail 2 "GH_API_URL must not contain embedded user credentials: $GH_API_URL"
        fi

        if [[ "$host_lower" == "https://github.com" ]]; then
            local api_lower="$(_gha_lower "$api_url")"
            if [[ "$api_lower" != "https://api.github.com" &&
                  "$api_lower" != "https://api.github.com/api/v3" ]]; then
                _gha_fail 2 "Invalid GH_API_URL for github.com: $GH_API_URL" \
                    "For github.com, the API endpoint is https://api.github.com (or leave GH_API_URL unset)."
            fi
        else
            local api_authority="${api_url#https://}"
            api_authority="${api_authority%%/*}"
            if [[ "$(_gha_lower "$api_authority")" != "$(_gha_lower "$host_authority")" ]]; then
                _gha_fail 2 "GH_API_URL host ($api_authority) does not match GH_HOST ($host_authority)." \
                    "For GitHub Enterprise, API requests must target the configured enterprise host."
            fi
            local api_path="${api_url#https://"$api_authority"}"
            if [[ -z "$api_path" || "$api_path" != /api* ]]; then
                _gha_fail 2 "GH_API_URL for GitHub Enterprise must point to an API path (e.g. ${GH_HOST}/api/v3): $GH_API_URL"
            fi
        fi
        _GHA_API_BASE="$api_url"
    elif [[ "$host_lower" == "https://github.com" ]]; then
        _GHA_API_BASE="https://api.github.com"
    else
        _GHA_API_BASE="${GH_HOST}/api/v3"
    fi

    # Use the proxy git uses for this host (http.<host>.proxy), as git clone does.
    # An explicit HTTPS_PROXY/https_proxy in the environment takes precedence.
    _GHA_PROXY=""
    if [[ -z "${HTTPS_PROXY:-}${https_proxy:-}" ]]; then
        _GHA_PROXY="$(git config --get-urlmatch http.proxy "${GH_HOST}/" 2>/dev/null || true)"
        local proxy_re='^(https?|socks5h?)://[^"[:space:]]+$'
        if [[ -n "$_GHA_PROXY" && ! "$_GHA_PROXY" =~ $proxy_re ]]; then
            _gha_fail 2 "Git http.proxy for $GH_HOST is not a valid proxy URL." \
                "Check: git config --get-urlmatch http.proxy ${GH_HOST}/"
        fi
    fi
}

# --------------------------------------------------------------------------
# Private key protection
# --------------------------------------------------------------------------
_gha_check_private_key() {
    local key="$GH_APP_PRIVATE_KEY" mode

    # Support raw PEM content directly in GH_APP_PRIVATE_KEY
    if grep -q "BEGIN .*PRIVATE KEY" <<< "$key"; then
        openssl pkey -noout -passin pass: <<< "$key" >/dev/null 2>&1 ||
            _gha_fail 2 "GH_APP_PRIVATE_KEY is not a valid unencrypted PEM key." \
                "Passphrase-protected keys are not supported."

        _GHA_KEY_FILE="${_GHA_TMP_DIR}/app.pem"
        (
            umask 077
            printf "%s\n" "$key" > "$_GHA_KEY_FILE"
        )
        chmod 600 "$_GHA_KEY_FILE"
        return 0
    fi

    if [[ "$key" == "~/"* ]]; then
        key="$HOME/${key#\~/}"
    fi

    [[ -f "$key" ]] || _gha_fail 2 "Private key not found (or not a regular file): $key"
    [[ -r "$key" ]] || _gha_fail 2 "Private key is not readable: $key"

    mode="$(_gha_stat_mode "$key")" || mode=""
    if [[ -n "$mode" ]] && (( (8#$mode & 8#077) != 0 )); then
        if [[ "${GIT_APP_INSECURE_KEY_PERMS:-}" == "1" ]]; then
            _gha_log warn "Private key permissions are too open ($mode): $key"
        else
            _gha_fail 2 "Private key permissions are too open ($mode): $key" \
                "Run: chmod 600 '$key'  (or set GIT_APP_INSECURE_KEY_PERMS=1 for read-only secret mounts)"
        fi
    fi

    # -passin pass: and </dev/null stop openssl from ever prompting on a TTY.
    openssl pkey -in "$key" -noout -passin pass: </dev/null >/dev/null 2>&1 ||
        _gha_fail 2 "Private key is not a valid unencrypted PEM key: $key" \
            "Download the key from the GitHub App settings page; passphrase-protected keys are not supported."

    _GHA_KEY_FILE="$key"
}

# --------------------------------------------------------------------------
# GitHub API access, retry and error explanation
# --------------------------------------------------------------------------
_gha_base64url() {
    openssl base64 -A | tr '+/' '-_' | tr -d '='
}

# Secrets go to curl on stdin (--config -) so they never appear in argv/ps.
# Usage: _gha_curl_with_bearer <bearer-token> <curl args...>
_gha_curl_with_bearer() {
    local bearer="$1"
    shift
    {
        printf 'header = "Authorization: Bearer %s"\n' "$bearer"
        if [[ -n "$_GHA_PROXY" ]]; then printf 'proxy = "%s"\n' "$_GHA_PROXY"; fi
    } | curl --config - "$@"
}

_gha_make_jwt() {
    local now iat exp h p s
    # 9-minute JWT (GitHub maximum is 10); iat is back-dated 60s for clock skew.
    now="$(date +%s)"
    iat=$((now - 60))
    exp=$((now + 540))
    h="$(printf '%s' '{"alg":"RS256","typ":"JWT"}' | _gha_base64url)"
    p="$(printf '{"iat":%s,"exp":%s,"iss":"%s"}' "$iat" "$exp" "$GH_APP_ID" | _gha_base64url)"
    # -passin pass: makes an encrypted key fail instead of prompting on the TTY.
    s="$(printf '%s' "${h}.${p}" |
        openssl dgst -sha256 -sign "$_GHA_KEY_FILE" -passin pass: -binary 2>/dev/null |
        _gha_base64url)" || s=""
    [[ -n "$s" ]] || _gha_fail 2 "Failed to sign the App JWT with GH_APP_PRIVATE_KEY." \
        "Verify the key is the App's RSA private key."
    _GHA_JWT="${h}.${p}.${s}"
}

_gha_json() {
    printf '%s' "$_GHA_HTTP_BODY" | jq -r "$1" 2>/dev/null || true
}

_gha_api_message() {
    _gha_json '.message // empty' | tr -d '\000-\037' | cut -c1-200
}

_gha_explain_curl() {
    local rc="$1" err="$2" hint
    err="$(printf '%s' "$err" | tr -d '\000-\037' | cut -c1-200)"
    case "$rc" in
        6) hint="Could not resolve the host. Check GH_HOST/GH_API_URL, DNS and VPN." ;;
        7) hint="Connection failed. Check GH_HOST/GH_API_URL, firewall, proxy and VPN." ;;
        28) hint="The request timed out. The server or network may be slow or unreachable." ;;
        35 | 51 | 58 | 60 | 77 | 82 | 83 | 90 | 91)
            hint="TLS/certificate problem. Install the CA that signed the server certificate; certificate validation is never disabled." ;;
        *) hint="See curl exit code $rc (man curl, EXIT CODES)." ;;
    esac
    _gha_fail 3 "Network error talking to GitHub (curl exit $rc${err:+: $err})" "$hint"
}

# Retry on rate limiting and server errors. A 403 is retried only when GitHub
# says when to come back (Retry-After header, secondary rate limit).
# _gha_is_retryable <http-code> <header-file>
_gha_is_retryable() {
    case "$1" in
        429 | 5??) return 0 ;;
        403) [[ -f "$2" ]] && tr -d '\r' < "$2" | grep -qi '^retry-after:' ;;
        *) return 1 ;;
    esac
}

# Seconds to wait before retry number <attempt> (0-based): Retry-After if sent,
# otherwise exponential back-off with jitter. Capped at 60 seconds.
# _gha_retry_wait <attempt> <header-file>
_gha_retry_wait() {
    local attempt="$1" hdr="$2" ra="" base="${GIT_APP_RETRY_DELAY:-2}" w i
    if [[ -f "$hdr" ]]; then
        ra="$(tr -d '\r' < "$hdr" | awk 'tolower($1)=="retry-after:" {print $2; exit}')"
    fi
    if [[ "$ra" =~ ^[0-9]+$ ]]; then
        w="$ra"
    else
        w="$base"
        for ((i = 0; i < attempt; i++)); do w=$((w * 2)); done
        w=$((w + RANDOM % (base / 2 + 1)))
    fi
    if (( w > 60 )); then w=60; fi
    printf '%s' "$w"
}

# _gha_api <METHOD> <url> <bearer> [json-body]
# Sets _GHA_HTTP_CODE and _GHA_HTTP_BODY. Retries 429/5xx with back-off.
# Exits on transport-level failure.
_gha_api() {
    local method="$1" url="$2" bearer="$3" data="${4:-}" out rc errtxt wait
    local attempt=0 max="${GIT_APP_RETRIES:-3}"
    local errfile="${_GHA_TMP_DIR}/curl.err" hdr="${_GHA_TMP_DIR}/curl.hdr"
    local -a args=(--silent --show-error --proto =https --connect-timeout 15 --max-time 60
        --request "$method" --header "Accept: application/vnd.github+json"
        --dump-header "$hdr" --write-out $'\n%{http_code}')
    if [[ -n "$data" ]]; then
        args+=(--header "Content-Type: application/json" --data "$data")
    fi

    while :; do
        _gha_log debug "API $method $url"
        rc=0
        out="$(_gha_curl_with_bearer "$bearer" "${args[@]}" "$url" 2>"$errfile")" || rc=$?
        if (( rc != 0 )); then
            errtxt="$(cat "$errfile" 2>/dev/null || true)"
            _gha_explain_curl "$rc" "$errtxt"
        fi
        _GHA_HTTP_CODE="${out##*$'\n'}"
        _GHA_HTTP_BODY="${out%$'\n'*}"
        _gha_log debug "API response: HTTP $_GHA_HTTP_CODE"

        if (( attempt < max )) && _gha_is_retryable "$_GHA_HTTP_CODE" "$hdr"; then
            wait="$(_gha_retry_wait "$attempt" "$hdr")"
            attempt=$((attempt + 1))
            _gha_log warn "HTTP $_GHA_HTTP_CODE from $method ${url#"$_GHA_API_BASE"}; retry $attempt/$max in ${wait}s"
            sleep "$wait"
            continue
        fi
        break
    done
}

# _gha_http_fail <context>   (never returns)
_gha_http_fail() {
    local context="$1" msg detail=""
    msg="$(_gha_api_message)"
    if [[ -n "$msg" ]]; then detail=" - GitHub says: $msg"; fi
    case "$_GHA_HTTP_CODE" in
        3??)
            _gha_fail 3 "$context: received unexpected HTTP redirect (HTTP $_GHA_HTTP_CODE)$detail" \
                "API redirects are rejected to prevent credential forwarding." ;;
        401)
            _gha_fail 3 "$context: authentication failed (HTTP 401)$detail" \
                "Check GH_APP_ID, that GH_APP_PRIVATE_KEY is this App's key, and that the system clock is accurate (the JWT is time-limited)." ;;
        403)
            _gha_fail 3 "$context: access denied (HTTP 403)$detail" \
                "The App may be suspended or lack permission, or you may be rate-limited or blocked by an IP allow list." ;;
        404)
            _gha_fail 3 "$context: not found (HTTP 404)$detail" \
                "Check GH_APP_INSTALLATION_ID, GH_HOST/GH_API_URL, and that the App is installed on this repository." ;;
        422)
            _gha_fail 3 "$context: request rejected (HTTP 422)$detail" \
                "The repository is not part of this installation, or the App lacks a requested permission (Contents${_GHA_EXTRA_PERMS:+, plus:$_GHA_EXTRA_PERMS}). Grant it in the App settings and accept the update on the installation." ;;
        429)
            _gha_fail 3 "$context: rate limited (HTTP 429)$detail" \
                "Still limited after ${GIT_APP_RETRIES:-3} retries. Wait, or raise GIT_APP_RETRIES / GIT_APP_RETRY_DELAY." ;;
        5??)
            _gha_fail 3 "$context: GitHub server error (HTTP $_GHA_HTTP_CODE)$detail" \
                "Still failing after ${GIT_APP_RETRIES:-3} retries. Try again later." ;;
        *)
            _gha_fail 3 "$context: unexpected response (HTTP ${_GHA_HTTP_CODE:-none})$detail" ;;
    esac
}

# --------------------------------------------------------------------------
# URL parsing and normalization (decoupled from API validation)
# --------------------------------------------------------------------------
_gha_parse_repo_url() {
    local raw_url="$1" url="$1" host_part="" path_part=""
    _GHA_REPO_OWNER=""
    _GHA_REPO_NAME=""
    _GHA_NORMALIZED_URL=""

    local host_authority="${GH_HOST#https://}"
    local host_name="${host_authority%%:*}"

    # Reject unencrypted HTTP
    if [[ "$url" =~ ^http:// ]]; then
        _gha_fail 2 "Insecure HTTP remote URL is not supported: $raw_url" \
            "Use HTTPS or SSH remote format."
    fi

    if [[ "$url" =~ ^https:// ]]; then
        local stripped="${url#https://}"
        stripped="${stripped#*@}"  # Drop embedded credentials (user:token@), if any
        host_part="${stripped%%/*}"
        path_part="${stripped#"$host_part"}"
        path_part="${path_part#/}"

        if [[ "$(_gha_lower "$host_part")" != "$(_gha_lower "$host_authority")" &&
              "$(_gha_lower "$host_part")" != "$(_gha_lower "$host_name")" ]]; then
            _gha_fail 2 "Remote URL host '$host_part' does not match configured GH_HOST ($GH_HOST): $raw_url" \
                "Select the appropriate --profile or update GH_HOST in your configuration."
        fi
    elif [[ "$url" =~ ^ssh:// ]]; then
        local stripped="${url#ssh://}"
        stripped="${stripped#*@}"  # Remove user if present (e.g. git@)
        host_part="${stripped%%/*}"
        local host_without_port="${host_part%%:*}"
        path_part="${stripped#"$host_part"}"
        path_part="${path_part#/}"

        if [[ "$(_gha_lower "$host_without_port")" != "$(_gha_lower "$host_name")" ]]; then
            _gha_fail 2 "SSH remote host '$host_without_port' does not match configured GH_HOST ($GH_HOST): $raw_url" \
                "Select the appropriate --profile or update GH_HOST in your configuration."
        fi
    elif [[ "$url" =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+: ]]; then
        # SCP-like SSH syntax: git@github.com:owner/repo.git
        host_part="${url#*@}"
        host_part="${host_part%%:*}"
        path_part="${url#*:}"

        if [[ "$(_gha_lower "$host_part")" != "$(_gha_lower "$host_name")" ]]; then
            _gha_fail 2 "SSH remote host '$host_part' does not match configured GH_HOST ($GH_HOST): $raw_url" \
                "Select the appropriate --profile or update GH_HOST in your configuration."
        fi
    else
        _gha_fail 2 "Unsupported or invalid repository URL format: $raw_url" \
            "Expected HTTPS (https://$host_authority/owner/repo) or SSH (git@$host_name:owner/repo.git)."
    fi

    # Clean path: strip leading and trailing slashes, and .git suffix
    while [[ "$path_part" == /* ]]; do path_part="${path_part#/}"; done
    while [[ "$path_part" == */ ]]; do path_part="${path_part%/}"; done
    path_part="${path_part%.git}"

    if [[ ! "$path_part" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
        _gha_fail 2 "Expected repository in 'owner/repository' format: $raw_url" \
            "Parsed path '$path_part' is not in 'owner/repo' format."
    fi

    _GHA_REPO_OWNER="${path_part%%/*}"
    _GHA_REPO_NAME="${path_part##*/}"
    _GHA_NORMALIZED_URL="https://${host_authority}/${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}.git"
}

_gha_validate_app() {
    local slug
    _gha_api GET "${_GHA_API_BASE}/app" "$_GHA_JWT"
    [[ "$_GHA_HTTP_CODE" == "200" ]] || _gha_http_fail "GitHub App lookup"
    slug="$(_gha_json '.slug // .name // empty')"
    _gha_log info "App credentials valid (app: ${slug:-unknown})"
}

# Sets GH_APP_INSTALLATION_ID from the repository when it was not configured.
# GET /repos/{owner}/{repo}/installation returns the App installation that
# covers the repository. Without a repository there is nothing to look up.
_gha_resolve_installation() {
    [[ -z "$GH_APP_INSTALLATION_ID" ]] || return 0
    [[ -n "$_GHA_REPO_NAME" ]] ||
        _gha_fail 2 "GH_APP_INSTALLATION_ID is not set and no repository was given to look it up." \
            "Set GH_APP_INSTALLATION_ID, or pass a repository."
    _gha_api GET "${_GHA_API_BASE}/repos/${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}/installation" "$_GHA_JWT"
    [[ "$_GHA_HTTP_CODE" == "200" ]] ||
        _gha_http_fail "Installation lookup for ${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}"
    GH_APP_INSTALLATION_ID="$(_gha_json '.id | select(type == "number") | tostring')"
    [[ "$GH_APP_INSTALLATION_ID" =~ ^[0-9]+$ ]] ||
        _gha_fail 3 "Could not find the App installation for ${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}." \
            "Check that the App is installed on this repository."
    _gha_log info "Resolved installation $GH_APP_INSTALLATION_ID for ${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}"
}

_gha_validate_installation() {
    local login suspended
    _gha_api GET "${_GHA_API_BASE}/app/installations/${GH_APP_INSTALLATION_ID}" "$_GHA_JWT"
    [[ "$_GHA_HTTP_CODE" == "200" ]] || _gha_http_fail "Installation lookup"

    suspended="$(_gha_json '.suspended_at // empty')"
    [[ -z "$suspended" ]] ||
        _gha_fail 3 "Installation $GH_APP_INSTALLATION_ID is suspended (since $suspended)." \
            "Ask an organization owner to unsuspend the App."

    login="$(_gha_json '.account.login // empty')"
    if [[ -n "$_GHA_REPO_OWNER" && -n "$login" ]] &&
        [[ "$(_gha_lower "$login")" != "$(_gha_lower "$_GHA_REPO_OWNER")" ]]; then
        _gha_fail 2 "Installation $GH_APP_INSTALLATION_ID belongs to '$login' but the repository owner is '$_GHA_REPO_OWNER'." \
            "Use the installation ID of the App on '$_GHA_REPO_OWNER' (or select another --profile)."
    fi
    _gha_log info "Installation $GH_APP_INSTALLATION_ID valid (account: ${login:-unknown})"
}

# Human-readable permission list, e.g. "contents: write, pull_requests: write".
_gha_perm_label() {
    local label="contents: $1" p
    for p in $_GHA_EXTRA_PERMS; do label="$label, $p: write"; done
    printf '%s' "$label"
}

# _gha_mint_token <read|write> [repo-name...]
# Without repository names the token is for _GHA_REPO_NAME (or, when that is
# empty, for every repository of the installation). With names, ONE token is
# minted for all of them; they must belong to _GHA_REPO_OWNER's installation.
# Extra permissions come from _GHA_EXTRA_PERMS (space-separated, each set to write).
_gha_mint_token() {
    local perm="$1" request granted token p
    shift
    local -a repos=()
    if [[ $# -gt 0 ]]; then
        repos=("$@")
    elif [[ -n "$_GHA_REPO_NAME" ]]; then
        repos=("$_GHA_REPO_NAME")
    fi
    local -a extra=()
    for p in $_GHA_EXTRA_PERMS; do extra+=("$p"); done
    # Permissions object: contents plus each extra permission set to write.
    local perms
    perms="$(printf '%s\n' ${extra[@]+"${extra[@]}"} | jq -R -s --arg perm "$perm" \
        'split("\n") | map(select(length > 0)) | map({(.): "write"}) | add + {contents: $perm}')"
    if [[ ${#repos[@]} -gt 0 ]]; then
        request="$(printf '%s\n' "${repos[@]}" | jq -R -s --argjson perms "$perms" \
            '{repositories: (split("\n") | map(select(length > 0))), permissions: $perms}')"
        local for_label="${_GHA_REPO_OWNER}/${repos[0]}"
        if [[ ${#repos[@]} -gt 1 ]]; then
            for_label="${#repos[@]} repositories of ${_GHA_REPO_OWNER}: $(printf '%s, ' "${repos[@]}")"
            for_label="${for_label%, }"
        fi
        _gha_log info "Requesting installation token ($(jq -r 'to_entries | map("\(.key): \(.value)") | join(", ")' <<< "$perms")) for $for_label"
    else
        request="$(jq -n --argjson perms "$perms" '{permissions: $perms}')"
        _gha_log info "Requesting installation token ($(jq -r 'to_entries | map("\(.key): \(.value)") | join(", ")' <<< "$perms")) for all installation repositories"
    fi
    _gha_api POST "${_GHA_API_BASE}/app/installations/${GH_APP_INSTALLATION_ID}/access_tokens" \
        "$_GHA_JWT" "$request"
    [[ "$_GHA_HTTP_CODE" == "201" ]] || _gha_http_fail "Token request"

    token="$(_gha_json '.token | select(type == "string" and length > 0)')"
    [[ -n "$token" ]] || _gha_fail 3 "GitHub returned no installation token." \
        "Check the App installation and permissions."
    _GHA_TOKEN="$token"
    _GHA_TOKEN_EXPIRES="$(_gha_json '.expires_at // empty')"
    _GHA_JWT=""

    granted="$(_gha_json '.permissions.contents // empty')"
    if [[ "$perm" == "write" && "$granted" != "write" ]] ||
        [[ "$perm" == "read" && "$granted" != "read" && "$granted" != "write" ]]; then
        _gha_fail 3 "Token does not carry the required Contents permission (wanted $perm, got '${granted:-none}')." \
            "Grant the App the Contents permission ($perm) in its settings and accept the update on the installation."
    fi
    local extra_granted
    for p in ${extra[@]+"${extra[@]}"}; do
        extra_granted="$(_gha_json ".permissions.\"$p\" // empty")"
        if [[ "$extra_granted" != "write" ]]; then
            _gha_fail 3 "Token does not carry the required $p permission (wanted write, got '${extra_granted:-none}')." \
                "Grant the App the $p permission (write) in its settings and accept the update on the installation."
        fi
    done
    _gha_log debug "Token granted contents: $granted (expires $(_gha_json '.expires_at // "unknown"'))"
}

_gha_validate_repo() {
    local perm="$1" archived can_push
    _gha_api GET "${_GHA_API_BASE}/repos/${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}" "$_GHA_TOKEN"
    [[ "$_GHA_HTTP_CODE" == "200" ]] ||
        _gha_http_fail "Repository ${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}"
    if [[ "$perm" == "write" ]]; then
        archived="$(_gha_json '.archived // false')"
        [[ "$archived" != "true" ]] ||
            _gha_fail 3 "Repository ${_GHA_REPO_OWNER}/${_GHA_REPO_NAME} is archived and read-only."
        can_push="$(_gha_json '.permissions.push // empty')"
        [[ "$can_push" != "false" ]] ||
            _gha_fail 3 "The App installation cannot push to ${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}." \
                "Check the App's Contents permission and the repository selection of the installation."
    fi
    _gha_log info "Repository access verified: ${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}"
}

# Full validation + token minting for the repository already parsed into
# _GHA_REPO_OWNER/_GHA_REPO_NAME. _gha_mint_and_validate <read|write>
_gha_mint_and_validate() {
    _gha_check_private_key
    _gha_make_jwt
    _gha_resolve_installation
    _gha_validate_installation
    _gha_mint_token "$1"
    if [[ -n "$_GHA_REPO_NAME" ]]; then
        _gha_validate_repo "$1"
    fi
}

# --------------------------------------------------------------------------
# Session token reuse
# --------------------------------------------------------------------------
# Reuse the token of an enclosing `git-app session` when it is for the same
# host and repository, has enough permission and is not about to expire.
# _gha_session_reuse <read|write>
_gha_session_reuse() {
    local need="$1" now exp want have
    [[ -n "${GIT_APP_SESSION_TOKEN:-}" ]] || return 1
    [[ "${GIT_APP_SESSION_HOST:-}" == "$GH_HOST" ]] || return 1

    want="$(_gha_lower "${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}")"
    have="$(_gha_lower "${GIT_APP_SESSION_REPO:-}")"
    if [[ "$have" != "*" && "$want" != "$have" ]]; then
        _gha_log info "Session token is for '${GIT_APP_SESSION_REPO:-?}', not '${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}'; requesting a separate token"
        return 1
    fi

    exp="${GIT_APP_SESSION_EXPIRES:-0}"
    [[ "$exp" =~ ^[0-9]+$ ]] || return 1
    now="$(date +%s)"
    if (( exp - now <= 60 )); then
        _gha_log info "Session token is about to expire; requesting a new token"
        return 1
    fi
    if [[ "$need" == "write" && "${GIT_APP_SESSION_PERM:-}" != "write" ]]; then
        _gha_log info "Session token is read-only; requesting a separate write token"
        return 1
    fi

    _GHA_TOKEN="$GIT_APP_SESSION_TOKEN"
    _GHA_SESSION_REUSED=1
    if [[ "$have" == "*" ]]; then _GHA_TOKEN_REPOS="*"; else _GHA_TOKEN_REPOS="$have"; fi
    _gha_log info "Reusing session token for ${2:-${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}} (about $(((exp - now) / 60)) min left)"
    return 0
}

# Checks with the App JWT that <owner>/<name> is covered by installation
# GH_APP_INSTALLATION_ID, so a repository missing from it is named.
# _gha_check_repo_installed <owner> <name> [what, e.g. "submodule libs/a"]
_gha_check_repo_installed() {
    local owner="$1" name="$2" what="${3:+ ($3)}" id
    _gha_api GET "${_GHA_API_BASE}/repos/${owner}/${name}/installation" "$_GHA_JWT"
    case "$_GHA_HTTP_CODE" in
        200)
            id="$(_gha_json '.id | select(type == "number") | tostring')"
            [[ "$id" == "$GH_APP_INSTALLATION_ID" ]] ||
                _gha_fail 3 "Repository ${owner}/${name}${what} is in App installation ${id:-?}, not $GH_APP_INSTALLATION_ID." \
                    "One token covers one installation. Update these submodules separately (e.g. with another --profile)."
            ;;
        404)
            _gha_fail 3 "Repository ${owner}/${name}${what} is not accessible to the GitHub App (HTTP 404)." \
                "Add it to the repository selection of installation $GH_APP_INSTALLATION_ID, or check the submodule URL." ;;
        *) _gha_http_fail "Installation lookup for ${owner}/${name}" ;;
    esac
}

# Revokes the current token (unless it belongs to a session or is kept) and
# forgets it.
_gha_revoke_token() {
    if [[ -n "$_GHA_TOKEN" && "$_GHA_SESSION_REUSED" != "1" && "$_GHA_KEEP_TOKEN" != "1" ]]; then
        local code
        code="$(_gha_curl_with_bearer "$_GHA_TOKEN" \
            --silent --show-error \
            --connect-timeout 10 --max-time 30 \
            --output /dev/null --write-out '%{http_code}' \
            --request DELETE "${_GHA_API_BASE}/installation/token" \
            --header "Accept: application/vnd.github+json" 2>/dev/null || true)"
        if [[ "$code" == "204" ]]; then
            _gha_log info "Installation token revoked"
        else
            _gha_log warn "Token revocation returned HTTP ${code:-no response}; it expires within 1 hour"
        fi
    fi
    _GHA_TOKEN=""
    _GHA_TOKEN_REPOS=""
    _GHA_SESSION_REUSED=0
}

# Makes _GHA_TOKEN valid for every <name> of <owner>: keeps the current token
# when it already covers them, otherwise reuses a session token or mints ONE
# new token for all of them (revoking the previous one).
# _gha_mint_for_repos <read|write> <owner> <name...>
_gha_mint_for_repos() {
    local perm="$1" owner="$2" name r covered=1 want="" label
    shift 2
    for name in "$@"; do want="$want $(_gha_lower "$owner/$name")"; done
    want="${want# }"

    if [[ -n "$_GHA_TOKEN" ]]; then
        if [[ "$_GHA_TOKEN_REPOS" != "*" ]]; then
            for r in $want; do
                case " $_GHA_TOKEN_REPOS " in *" $r "*) ;; *) covered=0 ;; esac
            done
        fi
        if (( covered )); then
            _gha_log debug "Current token already covers: $want"
            return 0
        fi
        _gha_revoke_token
    fi

    _GHA_REPO_OWNER="$owner"
    _GHA_REPO_NAME="$1"
    label="$owner/$1"
    if [[ $# -gt 1 ]]; then label="$# repositories of $owner"; fi
    if [[ $# -eq 1 || "${GIT_APP_SESSION_REPO:-}" == "*" ]]; then
        if _gha_session_reuse "$perm" "$label"; then return 0; fi
    elif [[ -n "${GIT_APP_SESSION_TOKEN:-}" ]]; then
        _gha_log info "Session token is for '${GIT_APP_SESSION_REPO:-?}', not for all of: $want; requesting a separate token"
    fi

    _gha_check_private_key
    _gha_make_jwt
    _gha_resolve_installation
    _gha_validate_installation
    for name in "$@"; do
        _gha_check_repo_installed "$owner" "$name" "$(_gha_sm_label "$owner/$name")"
    done
    _gha_mint_token "$perm" "$@"
    for name in "$@"; do
        _GHA_REPO_NAME="$name"
        _gha_validate_repo "$perm"
    done
    _GHA_TOKEN_REPOS="$want"
}

# --------------------------------------------------------------------------
# Git option pass-through
# --------------------------------------------------------------------------
# Options that take a separate value, per action (for "--opt value" parsing).
_gha_value_options() {
    case "$1" in
        clone) printf ' -b --branch --depth --filter -o --origin --reference --reference-if-able --separate-git-dir -j --jobs --shallow-since --shallow-exclude --template -c --config --server-option --bundle-uri --revision --ref-format ' ;;
        fetch) printf ' --depth --deepen --shallow-since --shallow-exclude -j --jobs --filter -o --server-option --negotiation-tip --refmap ' ;;
        pull) printf ' --depth --deepen --shallow-since --shallow-exclude -j --jobs --filter -s --strategy -X --strategy-option -o --server-option ' ;;
        push) printf ' -o --push-option ' ;;
        *) printf ' ' ;;
    esac
}

# Refuse options that could send the token to another server or run programs.
# git accepts unambiguous abbreviations of long options, so prefixes count.
# _gha_deny_option <action> <name>
_gha_deny_option() {
    local action="$1" name="$2" d denied
    case "$action" in
        clone) denied="-u --upload-pack --repo" ;;
        fetch | pull) denied="--upload-pack --repo" ;;
        push) denied="--receive-pack --exec --repo" ;;
        *) return 0 ;;
    esac
    for d in $denied; do
        # Exact match, an abbreviated long option, or a short option with its
        # value attached (git accepts "-u/bin/prog" as well as "-u /bin/prog").
        if [[ "$name" == "$d" ]] ||
            { [[ "$name" == --?* && "$d" == --* && "$d" == "$name"* ]]; } ||
            { [[ "$d" != --* && "$name" != --* && "$name" == "$d"* ]]; }; then
            _gha_fail 2 "Option '$name' is not allowed with git-app $action." \
                "It could send the installation token to another server or run an external program."
        fi
    done
}

# Refuse clone -c/--config values that change credentials, URLs or run programs.
# _gha_check_config_value <key=value>
_gha_check_config_value() {
    local k
    k="$(_gha_lower "${1%%=*}")"
    case "$k" in
        credential.* | url.* | http.* | core.askpass | core.sshcommand | core.gitproxy | \
            core.hookspath | core.fsmonitor | core.pager | core.editor | include.* | \
            includeif.* | alias.* | protocol.* | filter.* | remote.*.url | remote.*.pushurl | \
            remote.*.proxy | remote.*.uploadpack | remote.*.receivepack | remote.*.vcs)
            _gha_fail 2 "Configuration key '${1%%=*}' is not allowed in clone -c/--config." \
                "It could expose the installation token or run an external program."
            ;;
    esac
}

# Split arguments into git options (_GHA_OPTS) and positionals (_GHA_POS).
# _gha_parse_git_args <action> <args...>
_gha_parse_git_args() {
    local action="$1" a name valopts
    shift
    _GHA_POS=()
    _GHA_OPTS=()
    valopts="$(_gha_value_options "$action")"

    while [[ $# -gt 0 ]]; do
        a="$1"
        if [[ "$a" == "--" ]]; then
            shift
            while [[ $# -gt 0 ]]; do _GHA_POS+=("$1"); shift; done
            break
        elif [[ "$a" == -?* ]]; then
            name="${a%%=*}"
            _gha_deny_option "$action" "$name"
            if [[ "$action" == "clone" ]]; then
                # -c key=value, --config=key=value and abbreviations of --config
                if [[ "$a" == -c?* && "$a" != --* ]]; then
                    _gha_check_config_value "${a#-c}"
                elif [[ "$name" == "--config="* ]]; then
                    :
                elif [[ "$a" == --?*=* && "--config" == "$name"* ]]; then
                    _gha_check_config_value "${a#*=}"
                fi
            fi
            _GHA_OPTS+=("$a")
            shift
            if [[ "$a" != *=* && "$valopts" == *" $name "* ]]; then
                [[ $# -gt 0 ]] || _gha_fail 2 "Option $name requires a value."
                if [[ "$action" == "clone" && ( "$name" == "-c" || ( "$name" == --?* && "--config" == "$name"* ) ) ]]; then
                    _gha_check_config_value "$1"
                fi
                _GHA_OPTS+=("$1")
                shift
            fi
        else
            _GHA_POS+=("$a")
            shift
        fi
    done
}

# True when any pass-through option equals one of the given names.
_gha_has_opt() {
    local i o want
    for ((i = 0; i < ${#_GHA_OPTS[@]}; i++)); do
        o="${_GHA_OPTS[i]}"
        o="${o%%=*}"
        for want in "$@"; do
            if [[ "$o" == "$want" ]]; then return 0; fi
        done
    done
    return 1
}

# --------------------------------------------------------------------------
# Cleanup and git execution
# --------------------------------------------------------------------------
_gha_cleanup() {
    local rc=$?
    trap - EXIT

    # Revoke the installation token as soon as this operation ends, unless it
    # belongs to an enclosing session (the session owner revokes it).
    _gha_revoke_token

    if [[ -n "$_GHA_TMP_DIR" && -d "$_GHA_TMP_DIR" ]]; then rm -rf "$_GHA_TMP_DIR"; fi
    _GHA_TOKEN=""
    _GHA_JWT=""
    exit "$rc"
}

_gha_configure_identity() {
    local repo_dir="$1"
    # An identity from git's own user.name/user.email is used by git anyway;
    # copying it into the repository would only pin it there.
    if [[ "${_GHA_SRC_GIT_USER_NAME:-}" == "git config user."* &&
          "${_GHA_SRC_GIT_USER_EMAIL:-}" == "git config user."* ]]; then
        _gha_log debug "Commit identity comes from git config user.name/user.email; not writing it to $repo_dir"
        return 0
    fi
    if [[ -n "${GIT_USER_NAME:-}" && -n "${GIT_USER_EMAIL:-}" ]]; then
        if [[ ! -d "$repo_dir" ]]; then
            _gha_log warn "Cannot set commit identity: directory not found: $repo_dir"
            return 0
        fi
        git -C "$repo_dir" config --local user.name "$GIT_USER_NAME"
        git -C "$repo_dir" config --local user.email "$GIT_USER_EMAIL"
        _gha_log info "Configured local commit identity: $GIT_USER_NAME <$GIT_USER_EMAIL>"
    fi
}

# The token is handed only to this git process, through GIT_ASKPASS.
# It is never placed in a URL, git config, credential store or command line.
_gha_git() {
    local gh_host_nohash="${GH_HOST#https://}"
    local gh_host_name="${gh_host_nohash%%:*}"
    GH_APP_TOKEN="$_GHA_TOKEN" \
    GH_APP_HOST="$gh_host_nohash" \
    GIT_TERMINAL_PROMPT=0 \
    GIT_ASKPASS="$_GHA_ASKPASS" \
    GIT_ASKPASS_REQUIRE=force \
        git -c credential.helper= \
            -c "url.https://${gh_host_nohash}/.insteadOf=git@${gh_host_name}:" \
            -c "url.https://${gh_host_nohash}/.insteadOf=ssh://git@${gh_host_name}/" \
            "$@"
}

# Lists the remotes of <repo_dir> that are on GH_HOST, one per line, and warns
# about the rest. The stored URL of a remote is used for its host check only.
# _gha_managed_remotes <repo_dir>
_gha_managed_remotes() {
    local repo_dir="$1" name url host
    local gh_host_nohash="${GH_HOST#https://}"
    local gh_host_name="${gh_host_nohash%%:*}"
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        url="$(git -C "$repo_dir" remote get-url "$name" 2>/dev/null)" || continue
        url="${url#*://}"
        url="${url#*@}"          # drop any embedded credential
        host="${url%%/*}"
        host="${host%%:*}"
        if [[ "$(_gha_lower "$host")" == "$(_gha_lower "$gh_host_name")" ]]; then
            printf '%s\n' "$name"
        else
            _gha_log warn "Skipping remote '$name': host '$host' is not GH_HOST ($gh_host_name)"
        fi
    done < <(git -C "$repo_dir" remote)
}

# _gha_url_key <url>: "host/owner/repo" in lower case, without scheme,
# credentials, user, port or .git suffix. Prints nothing for unknown forms.
_gha_url_key() {
    local u="$1" h p
    case "$u" in
        https://*) u="${u#https://}"; u="${u#*@}"; h="${u%%/*}"; p="${u#*/}" ;;
        ssh://*) u="${u#ssh://}"; u="${u#*@}"; h="${u%%/*}"; p="${u#*/}" ;;
        *@*:*) u="${u#*@}"; h="${u%%:*}"; p="${u#*:}" ;;
        *) return 0 ;;
    esac
    h="${h%%:*}"
    while [[ "$p" == /* ]]; do p="${p#/}"; done
    while [[ "$p" == */ ]]; do p="${p%/}"; done
    p="${p%.git}"
    _gha_lower "$h/$p"
}

# Config pairs that make git use <clean> for <remote> in this process only.
# Appends to _GHA_RCFG_K / _GHA_RCFG_V. Nothing is written to any config file.
#
# - remote.<remote>.url / pushurl = <clean>. Setting these through GIT_CONFIG_*
#   ADDS a value; the stored URL stays first in the list and fetch/pull use it.
# - url.<clean>.insteadOf = <stored value>, for each stored url/pushurl of the
#   same repository (e.g. one with an embedded x-access-token or an SSH form),
#   so the stored values also resolve to <clean> and the App token is used.
# - url.<clean>.insteadOf = <clean>: git applies the longest matching
#   insteadOf prefix, once. A full-URL identity rule beats host-wide rules
#   such as url."git@host:".insteadOf "https://host/" (which would send the
#   operation over SSH) without changing the user's configuration.
# _gha_remote_cfg <repo_dir> <remote> <clean-url>
_gha_remote_cfg() {
    local repo_dir="$1" remote="$2" clean="$3" key v
    local stored_push=0 mapped_push=0
    key="$(_gha_url_key "$clean")"

    _GHA_RCFG_K+=("url.${clean}.insteadOf" "remote.${remote}.url")
    _GHA_RCFG_V+=("$clean" "$clean")

    while IFS= read -r v; do
        [[ -n "$v" && "$v" != "$clean" ]] || continue
        [[ "$(_gha_url_key "$v")" == "$key" ]] || continue
        _GHA_RCFG_K+=("url.${clean}.insteadOf")
        _GHA_RCFG_V+=("$v")
    done < <(git -C "$repo_dir" config --local --get-all "remote.${remote}.url" 2>/dev/null || true)

    while IFS= read -r v; do
        [[ -n "$v" ]] || continue
        stored_push=$((stored_push + 1))
        [[ "$(_gha_url_key "$v")" == "$key" ]] || continue
        mapped_push=$((mapped_push + 1))
        if [[ "$v" != "$clean" ]]; then
            _GHA_RCFG_K+=("url.${clean}.insteadOf")
            _GHA_RCFG_V+=("$v")
        fi
    done < <(git -C "$repo_dir" config --local --get-all "remote.${remote}.pushurl" 2>/dev/null || true)

    # Stored push URLs that all point at this repository now resolve to <clean>;
    # adding another pushurl would make git push twice.
    if (( stored_push == 0 || mapped_push != stored_push )); then
        _GHA_RCFG_K+=("remote.${remote}.pushurl")
        _GHA_RCFG_V+=("$clean")
    fi
}

# Sets _GHA_CFG_ENV (GIT_CONFIG_COUNT/KEY_n/VALUE_n) from _GHA_RCFG_K / _GHA_RCFG_V.
_gha_rcfg_to_env() {
    local i n=${#_GHA_RCFG_K[@]}
    _GHA_CFG_ENV=("GIT_CONFIG_COUNT=$n")
    for ((i = 0; i < n; i++)); do
        _GHA_CFG_ENV+=("GIT_CONFIG_KEY_$i=${_GHA_RCFG_K[i]}" "GIT_CONFIG_VALUE_$i=${_GHA_RCFG_V[i]}")
    done
}

# Pushes and pulls go to the remote by name, pinned to the clean, normalized
# URL (see _gha_remote_cfg). Values go through the environment, not argv, so
# stored credentials never appear in the process list.
# _gha_git_remote <repo_dir> <remote> <git args...>
_gha_git_remote() {
    local repo_dir="$1" remote="$2"; shift 2
    _GHA_RCFG_K=(); _GHA_RCFG_V=()
    _gha_remote_cfg "$repo_dir" "$remote" "$_GHA_NORMALIZED_URL"
    _gha_rcfg_to_env
    ( export "${_GHA_CFG_ENV[@]}"; _gha_git "$@" )
}

# clone and ls-remote take the clean URL directly; pin it against host-wide
# insteadOf rewrites (e.g. HTTPS -> SSH) with the full-URL identity rule.
# _gha_git_url <git args...>
_gha_git_url() {
    _GHA_RCFG_K=("url.${_GHA_NORMALIZED_URL}.insteadOf")
    _GHA_RCFG_V=("$_GHA_NORMALIZED_URL")
    _gha_rcfg_to_env
    ( export "${_GHA_CFG_ENV[@]}"; _gha_git "$@" )
}

# Runs git (with the App token) and the config pairs in _GHA_CFG_ENV.
# _gha_git_env <repo_dir> <git args...>
_gha_git_env() {
    local repo_dir="$1"; shift
    local gh_host_nohash="${GH_HOST#https://}"
    local gh_host_name="${gh_host_nohash%%:*}"
    env "${_GHA_CFG_ENV[@]}" \
        GH_APP_TOKEN="$_GHA_TOKEN" \
        GH_APP_HOST="$gh_host_nohash" \
        GIT_TERMINAL_PROMPT=0 \
        GIT_ASKPASS="$_GHA_ASKPASS" \
        GIT_ASKPASS_REQUIRE=force \
        git -c credential.helper= \
            -c "url.https://${gh_host_nohash}/.insteadOf=git@${gh_host_name}:" \
            -c "url.https://${gh_host_nohash}/.insteadOf=ssh://git@${gh_host_name}/" \
            -C "$repo_dir" "$@"
}

_gha_write_askpass() {
    _GHA_ASKPASS="${_GHA_TMP_DIR}/askpass.sh"
    cat > "$_GHA_ASKPASS" <<'ASKPASS_EOF'
#!/bin/sh
# Answer only for the configured GitHub host. Git may contact other hosts
# (submodules, HTTP redirects); the token must never be sent to them.
h="${1#*\'}"; h="${h%%\'*}"
h="${h#*://}"; h="${h##*@}"; h="${h%%/*}"
h="$(printf '%s' "$h" | tr '[:upper:]' '[:lower:]')"
w="$(printf '%s' "$GH_APP_HOST" | tr '[:upper:]' '[:lower:]')"
[ -n "$h" ] && [ "$h" = "$w" ] || exit 1
case "$1" in
    *Username*) printf '%s\n' 'x-access-token' ;;
    *Password*) printf '%s\n' "$GH_APP_TOKEN" ;;
    *) exit 1 ;;
esac
ASKPASS_EOF
    chmod 700 "$_GHA_ASKPASS"
}

# Repository URL from an explicit https URL, or from a remote of the current
# working tree (default: origin). Prints nothing when it cannot be determined.
_gha_detect_repo_url() {
    local target="${1:-}" top url=""
    if [[ "$target" == https://* || "$target" == http://* || "$target" == git@* || "$target" == ssh://* ]]; then
        url="$target"
    elif top="$(git rev-parse --show-toplevel 2>/dev/null)"; then
        url="$(git -C "$top" remote get-url "${target:-origin}" 2>/dev/null)" || url=""
    fi
    printf '%s' "$url"
}

# --------------------------------------------------------------------------
# Submodules
# --------------------------------------------------------------------------
# Git does not hand the parent's url.*.insteadOf / -c settings to submodule
# child processes on every version, but it does keep environment variables
# such as GIT_ASKPASS. So git-app never relies on a rewrite reaching a child:
#  - a submodule that still has to be cloned gets -c submodule.<name>.url=<clean
#    HTTPS URL> on the parent `git submodule update`; git passes that URL to the
#    child clone on its command line, and askpass answers for it;
#  - a submodule that is already cloned is fetched by git-app itself (same
#    pinning as `git-app fetch`) before `git submodule update` runs;
#  - submodules on other hosts run in a separate plain `git submodule update`
#    whose environment has no token at all.
# Nothing is written to .git/config or .gitmodules beyond what git itself
# records for --init.

# _gha_host_of_url <url>: lower-case host of an https/http/ssh/scp-style URL;
# prints nothing for local paths and unknown forms.
_gha_host_of_url() {
    local u="$1" re='^[A-Za-z0-9._-]+@([A-Za-z0-9.-]+):'
    case "$u" in
        *://*)
            u="${u#*://}"; u="${u%%/*}"; u="${u##*@}"
            _gha_lower "${u%%:*}" ;;
        *)
            if [[ "$u" =~ $re ]]; then _gha_lower "${BASH_REMATCH[1]}"; fi ;;
    esac
}

# _gha_sm_resolve_url <superproject-top> <url>
# Absolute URL of a submodule URL. "./" and "../" URLs resolve against the
# superproject's default remote (remote of the current branch, else origin),
# as git does. Prints the URL unchanged when it is not relative, and nothing
# when it cannot be resolved (git then resolves it against the local path).
_gha_sm_resolve_url() {
    local top="$1" url="$2" base branch remote=""
    case "$url" in ./* | ../*) ;; *) printf '%s' "$url"; return 0 ;; esac
    branch="$(git -C "$top" symbolic-ref --quiet --short HEAD 2>/dev/null)" || branch=""
    if [[ -n "$branch" ]]; then
        remote="$(git -C "$top" config --get "branch.${branch}.remote" 2>/dev/null)" || remote=""
    fi
    base="$(git -C "$top" remote get-url "${remote:-origin}" 2>/dev/null)" || return 0
    while [[ "$base" == */ ]]; do base="${base%/}"; done
    while :; do
        case "$url" in
            ./*) url="${url#./}" ;;
            ../*)
                url="${url#../}"
                if [[ "$base" == *://* ]]; then
                    [[ "${base#*://}" == */* ]] || return 0
                    base="${base%/*}"
                elif [[ "$base" == *:*/* || "$base" != *:* ]]; then
                    [[ "$base" == */* ]] || return 0
                    base="${base%/*}"
                else
                    base="${base%%:*}:"   # git@host:repo.git -> git@host:
                fi
                ;;
            *) break ;;
        esac
    done
    if [[ "$base" == *: ]]; then printf '%s%s' "$base" "$url"; else printf '%s/%s' "$base" "$url"; fi
}

# Submodule path for "owner/repo" (for messages), from the current level.
_gha_sm_label() {
    local i want
    want="$(_gha_lower "$1")"
    for ((i = 0; i < ${#_GHA_SM_GH_REPOS[@]}; i++)); do
        if [[ "$(_gha_lower "${_GHA_SM_GH_REPOS[i]}")" == "$want" ]]; then
            printf 'submodule %s' "${_GHA_SM_GH_PATHS[i]}"
            return 0
        fi
    done
}

# _gha_sm_gitlinks <dir> [git ls-files options/pathspecs...]
# Prints the gitlink (submodule) paths of the index, NUL-terminated.
# A pathspec that matches nothing is an error, as in git.
_gha_sm_gitlinks() {
    local dir="$1" entry out
    shift
    out="${_GHA_TMP_DIR}/ls-files"
    git -C "$dir" ls-files -s -z "$@" > "$out" ||
        _gha_fail 2 "No submodule matches the given path(s)."
    while IFS= read -r -d '' entry; do
        if [[ "${entry%% *}" == "160000" ]]; then printf '%s\0' "${entry#*$'\t'}"; fi
    done < "$out"
}

# _gha_sm_collect <superproject-top> [path...]
# Sorts the submodules of <top> (all, or the given top-relative paths) into
# those on GH_HOST (_GHA_SM_GH_*) and the others (_GHA_SM_OTHER_PATHS).
# Uninitialised submodules are left out unless --init was given, as in git.
_gha_sm_collect() {
    local top="$1" path name url host i entry key gh_name
    shift
    _GHA_SM_GH_NAMES=(); _GHA_SM_GH_PATHS=(); _GHA_SM_GH_URLS=(); _GHA_SM_GH_REPOS=()
    _GHA_SM_OTHER_PATHS=()
    gh_name="${GH_HOST#https://}"
    gh_name="$(_gha_lower "${gh_name%%:*}")"

    local -a paths=() map_names=() map_paths=()
    if [[ $# -gt 0 ]]; then
        paths=("$@")
    else
        while IFS= read -r -d '' path; do paths+=("$path"); done < <(_gha_sm_gitlinks "$top")
    fi
    [[ ${#paths[@]} -gt 0 ]] || return 0

    # path -> name, from .gitmodules (submodule.<name>.path = <path>)
    if [[ -f "$top/.gitmodules" ]]; then
        while IFS= read -r -d '' entry; do
            key="${entry%%$'\n'*}"
            key="${key#submodule.}"
            map_names+=("${key%.path}")
            map_paths+=("${entry#*$'\n'}")
        done < <(git -C "$top" config --file .gitmodules -z --get-regexp '^submodule\..*\.path$' 2>/dev/null || true)
    fi

    for path in "${paths[@]}"; do
        name=""
        for ((i = 0; i < ${#map_paths[@]}; i++)); do
            if [[ "${map_paths[i]}" == "$path" ]]; then name="${map_names[i]}"; break; fi
        done
        if [[ -z "$name" ]]; then
            _gha_log warn "No .gitmodules entry for submodule path '$path'; leaving it to git"
            _GHA_SM_OTHER_PATHS+=("$path")
            continue
        fi
        # The URL in .git/config (set by init/sync) wins over .gitmodules.
        url="$(git -C "$top" config --local --get "submodule.${name}.url" 2>/dev/null)" || url=""
        if [[ -z "$url" ]]; then
            if [[ "$_GHA_SM_INIT" != "1" ]]; then
                _gha_log debug "Submodule '$path' is not initialised; skipped (use --init)"
                continue
            fi
            url="$(git -C "$top" config --file .gitmodules --get "submodule.${name}.url" 2>/dev/null)" || url=""
        fi
        url="$(_gha_sm_resolve_url "$top" "$url")"
        host="$(_gha_host_of_url "$url")"
        if [[ -n "$host" && "$host" == "$gh_name" && "$url" != http://* ]]; then
            [[ "$name" != *[=$'\n']* ]] ||
                _gha_fail 2 "Submodule name '$name' contains '=' or a newline; git-app cannot pass its URL safely."
            _gha_parse_repo_url "$url"
            _GHA_SM_GH_NAMES+=("$name")
            _GHA_SM_GH_PATHS+=("$path")
            _GHA_SM_GH_URLS+=("$_GHA_NORMALIZED_URL")
            _GHA_SM_GH_REPOS+=("${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}")
        else
            local where="a local or unsupported URL"
            if [[ -n "$host" ]]; then where="host '$host'"; fi
            if [[ "$url" == http://* ]]; then where="an insecure http:// URL"; fi
            _gha_log warn "Submodule '$path' is on $where, not GH_HOST ($gh_name): it runs with your own git credentials; the App token is not used."
            _GHA_SM_OTHER_PATHS+=("$path")
        fi
    done
}

# Fetches an already cloned submodule on GH_HOST with the App token, so the
# `git submodule update` child never has to fetch through a stored SSH URL or
# a URL with an embedded credential. Without --remote only a submodule that
# lacks its recorded commit is fetched (git would fetch it too).
# _gha_sm_prefetch <top> <path> <clean-url>
_gha_sm_prefetch() {
    local top="$1" path="$2" clean="$3" dir sha branch remote="" real
    dir="$top/$path"
    [[ -e "$dir/.git" ]] || return 0
    real="$(cd "$dir" && pwd -P)"
    [[ "$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" == "$real" ]] || return 0
    sha="$(git -C "$top" rev-parse --verify --quiet ":$path" 2>/dev/null)" || sha=""
    if [[ "$_GHA_SM_REMOTE" != "1" && -n "$sha" ]] &&
        git -C "$dir" cat-file -e "${sha}^{commit}" 2>/dev/null; then
        return 0
    fi
    branch="$(git -C "$dir" symbolic-ref --quiet --short HEAD 2>/dev/null)" || branch=""
    if [[ -n "$branch" ]]; then
        remote="$(git -C "$dir" config --get "branch.${branch}.remote" 2>/dev/null)" || remote=""
    fi
    remote="${remote:-origin}"
    if ! git -C "$dir" remote get-url "$remote" >/dev/null 2>&1; then
        _gha_log warn "Submodule '$path' has no remote '$remote'; leaving the fetch to git"
        return 0
    fi
    local -a fopts=()
    if [[ "$_GHA_SM_QUIET" == "1" ]]; then fopts+=(--quiet); fi
    if [[ -n "$_GHA_SM_DEPTH" ]]; then fopts+=(--depth "$_GHA_SM_DEPTH"); fi
    _gha_log info "Fetching submodule '$path' from $clean"
    _GHA_NORMALIZED_URL="$clean"
    _gha_git_remote "$dir" "$remote" -C "$dir" fetch ${fopts[@]+"${fopts[@]}"} "$remote" ||
        _gha_fail 1 "Fetch failed in submodule path '$path'."
    if [[ -n "$sha" ]] && ! git -C "$dir" cat-file -e "${sha}^{commit}" 2>/dev/null; then
        # The recorded commit is not on a branch tip: fetch it directly, as git does.
        _gha_git_remote "$dir" "$remote" -C "$dir" fetch ${fopts[@]+"${fopts[@]}"} "$remote" "$sha" ||
            _gha_fail 1 "Fetch of commit $sha failed in submodule path '$path'."
    fi
}

# Updates the submodules of one superproject level, then (with --recursive)
# the levels below it, discovering each level after the one above is checked
# out. Each level's GH_HOST repositories are covered by ONE token.
# _gha_sm_update <superproject-top> <level> [top-relative path...]
_gha_sm_update() {
    local top="$1" level="$2" i owner path
    shift 2
    (( level <= 10 )) ||
        _gha_fail 2 "Submodules are nested more than 10 levels deep under $top; stopping."

    local -a qopt=()
    if [[ "$_GHA_SM_QUIET" == "1" ]]; then qopt=(--quiet); fi
    if [[ "$_GHA_SM_INIT" == "1" ]]; then
        # Plain git: records the .gitmodules URL in .git/config, exactly as
        # `git submodule update --init` would. No network, no token.
        if [[ "$_GHA_DRY_RUN" == "1" ]]; then
            _gha_log info "Would run: $(_gha_quote_cmd git -C "$top" submodule ${qopt[@]+"${qopt[@]}"} init -- "$@")"
        else
            git -C "$top" submodule ${qopt[@]+"${qopt[@]}"} init -- "$@"
        fi
    fi

    _gha_sm_collect "$top" "$@"
    # Copy: deeper levels reuse the globals.
    local -a names=() paths=() urls=() repos=() others=() repo_names=()
    if [[ ${#_GHA_SM_GH_NAMES[@]} -gt 0 ]]; then
        names=("${_GHA_SM_GH_NAMES[@]}"); paths=("${_GHA_SM_GH_PATHS[@]}")
        urls=("${_GHA_SM_GH_URLS[@]}"); repos=("${_GHA_SM_GH_REPOS[@]}")
    fi
    if [[ ${#_GHA_SM_OTHER_PATHS[@]} -gt 0 ]]; then others=("${_GHA_SM_OTHER_PATHS[@]}"); fi

    if [[ ${#names[@]} -eq 0 && ${#others[@]} -eq 0 ]]; then
        _gha_log info "No initialised submodules to update in $top"
        return 0
    fi

    local -a update_opts=()
    if [[ ${#_GHA_SM_OPTS[@]} -gt 0 ]]; then update_opts=("${_GHA_SM_OPTS[@]}"); fi

    if [[ ${#names[@]} -gt 0 ]]; then
        # One token per installation: every repository must have the same owner.
        owner="${repos[0]%%/*}"
        for ((i = 0; i < ${#repos[@]}; i++)); do
            if [[ "$(_gha_lower "${repos[i]%%/*}")" != "$(_gha_lower "$owner")" ]]; then
                _gha_fail 2 "Submodules on $GH_HOST belong to different owners ('$owner' for ${paths[0]}, '${repos[i]%%/*}' for ${paths[i]})." \
                    "One token covers one App installation. Update them separately: git-app submodule update <path>, with the matching --profile."
            fi
            case " ${repo_names[*]:-} " in
                *" ${repos[i]#*/} "*) ;;
                *) repo_names+=("${repos[i]#*/}") ;;
            esac
        done

        local -a cargs=()
        _GHA_RCFG_K=(); _GHA_RCFG_V=()
        for ((i = 0; i < ${#names[@]}; i++)); do
            cargs+=(-c "submodule.${names[i]}.url=${urls[i]}")
            # Where git does pass config to the child clone, this full-URL
            # rule also beats host-wide https -> ssh insteadOf rewrites.
            _GHA_RCFG_K+=("url.${urls[i]}.insteadOf"); _GHA_RCFG_V+=("${urls[i]}")
        done
        local -a gh_opts=()
        if [[ ${#update_opts[@]} -gt 0 ]]; then gh_opts=("${update_opts[@]}"); fi
        if [[ "$_GHA_SM_REMOTE" == "1" && "$_GHA_SM_NOFETCH" != "1" ]]; then
            gh_opts+=(--no-fetch)   # git-app fetched them already (_gha_sm_prefetch)
        fi
        local -a cmd=(-C "$top" submodule ${qopt[@]+"${qopt[@]}"} update ${gh_opts[@]+"${gh_opts[@]}"} -- "${paths[@]}")

        if [[ "$_GHA_DRY_RUN" == "1" ]]; then
            _gha_log info "Would mint ONE token (contents: read) for ${#repo_names[@]} repositor$([[ ${#repo_names[@]} -eq 1 ]] && printf 'y' || printf 'ies') of $owner on $GH_HOST: $(printf '%s, ' "${repo_names[@]}" | sed 's/, $//')"
            for ((i = 0; i < ${#names[@]}; i++)); do
                _gha_log info "  ${paths[i]} -> ${urls[i]}"
            done
            _gha_log info "Would run: git -c credential.helper= $(_gha_quote_cmd "${cargs[@]}" "${cmd[@]}")"
            _gha_log info "  with GIT_CONFIG_* (environment): url.<clean-url>.insteadOf=<clean-url> for each, so global insteadOf rewrites cannot turn them into SSH"
        else
            _gha_mint_for_repos read "$owner" "${repo_names[@]}"
            if [[ -z "$_GHA_ASKPASS" ]]; then _gha_write_askpass; fi
            if [[ "$_GHA_SM_NOFETCH" != "1" ]]; then
                for ((i = 0; i < ${#names[@]}; i++)); do
                    _gha_sm_prefetch "$top" "${paths[i]}" "${urls[i]}"
                done
            fi
            _gha_rcfg_to_env
            _gha_log info "Updating submodules on $GH_HOST in $top: ${paths[*]}"
            ( export "${_GHA_CFG_ENV[@]}"; _gha_git "${cargs[@]}" "${cmd[@]}" ) ||
                _gha_fail 1 "git submodule update failed in $top."
        fi
    fi

    if [[ ${#others[@]} -gt 0 ]]; then
        local -a ocmd=(git -C "$top" submodule ${qopt[@]+"${qopt[@]}"} update ${update_opts[@]+"${update_opts[@]}"} -- "${others[@]}")
        if [[ "$_GHA_DRY_RUN" == "1" ]]; then
            _gha_log info "Would run without the App token: $(_gha_quote_cmd "${ocmd[@]}")"
        else
            # No token in this environment, not even an enclosing session's.
            env -u GIT_APP_SESSION_TOKEN -u GH_APP_TOKEN "${ocmd[@]}" ||
                _gha_fail 1 "git submodule update failed in $top (submodules not on $GH_HOST)."
        fi
    fi

    if [[ "$_GHA_SM_RECURSIVE" == "1" ]]; then
        local -a all=() pending=()
        if [[ ${#paths[@]} -gt 0 ]]; then all+=("${paths[@]}"); fi
        if [[ ${#others[@]} -gt 0 ]]; then all+=("${others[@]}"); fi
        for path in "${all[@]}"; do
            if [[ -f "$top/$path/.gitmodules" && -e "$top/$path/.git" ]]; then
                _gha_sm_update "$top/$path" $((level + 1))
            elif [[ ! -e "$top/$path/.git" ]]; then
                pending+=("$path")
            fi
        done
        if [[ "$_GHA_DRY_RUN" == "1" && ${#pending[@]} -gt 0 ]]; then
            _gha_log info "Nested submodules of ${pending[*]} are known only after checkout; a real run updates them level by level, minting a token for each level"
        fi
    fi
}

# --------------------------------------------------------------------------
# Plain git pass-through
# --------------------------------------------------------------------------
# True when a pass-through git command creates commits or annotated tags and
# so needs the commit identity.
# _gha_needs_identity <git-command> [args...]
_gha_needs_identity() {
    local gcmd="$1" a
    shift
    case "$gcmd" in
        merge | rebase | cherry-pick | am | revert) return 0 ;;
        stash)
            case "${1:-push}" in push | save | -*) return 0 ;; esac
            return 1 ;;
        tag)
            for a in "$@"; do
                case "$a" in
                    --) break ;;
                    --annotate | --sign | --local-user* | --message* | --file*) return 0 ;;
                    --*) ;;
                    -?*) if [[ "$a" == -*[asumF]* ]]; then return 0; fi ;;
                esac
            done
            return 1 ;;
    esac
    return 1
}

# Runs `git <command> <args>` in the current directory (so relative pathspecs
# resolve as in git), with no token.
_gha_passthrough() {
    local top
    if _gha_needs_identity "$@" && top="$(git rev-parse --show-toplevel 2>/dev/null)"; then
        # Same sources as git-app's own actions: environment, git-app config
        # files, git config.
        _gha_load_config
        if [[ -n "$GIT_USER_NAME" && -n "$GIT_USER_EMAIL" ]]; then
            _gha_configure_identity "$top"
        fi
    fi
    exec git "$@"
}

# Refuses `git config` values that embed credentials: git-app's model is that
# tokens are minted per operation and never stored in configuration.
# _gha_config_check_value <key> <value>
_gha_config_check_value() {
    local key="$1" val="$2"
    local cred_re='[A-Za-z][A-Za-z0-9+.-]*://[^/@[:space:]]*:[^/@[:space:]]*@'
    local tok_re='gh[pousr]_[A-Za-z0-9]{16,}'
    if [[ "$val" =~ $cred_re || "$val" =~ $tok_re || "$(_gha_lower "$val")" == *x-access-token* ]]; then
        _gha_fail 2 "Refusing to store a credential in git config ('$key')." \
            "git-app supplies tokens per operation. Store the URL without credentials, e.g. https://host/org/repo.git."
    fi
}

# Checks the value(s) a `git config` command would write.
_gha_config_reject_credentials() {
    local a writes=1
    local -a pos=()
    while [[ $# -gt 0 ]]; do
        a="$1"; shift
        case "$a" in
            --) while [[ $# -gt 0 ]]; do pos+=("$1"); shift; done ;;
            --get | --get-all | --get-regexp | --get-urlmatch | --get-color | --get-colorbool | \
                -l | --list | --unset | --unset-all | --remove-section | --rename-section | -e | --edit)
                writes=0 ;;
            -f | --file | --blob | --type | --default | --value)
                if [[ $# -gt 0 ]]; then shift; fi ;;
            --comment)
                if [[ $# -gt 0 ]]; then _gha_config_check_value "--comment" "$1"; shift; fi ;;
            --comment=*) _gha_config_check_value "--comment" "${a#--comment=}" ;;
            -*) ;;
            *) pos+=("$a") ;;
        esac
    done
    [[ ${#pos[@]} -gt 0 ]] || return 0
    # Subcommand form (git 2.46+): git config set|get|list|unset|...
    case "${pos[0]}" in
        set)
            if [[ ${#pos[@]} -ge 3 ]]; then _gha_config_check_value "${pos[1]}" "${pos[2]}"; fi
            return 0 ;;
        get | list | unset | rename-section | remove-section | edit) return 0 ;;
    esac
    if [[ "$writes" == "1" && ${#pos[@]} -ge 2 ]]; then
        _gha_config_check_value "${pos[0]}" "${pos[1]}"
    fi
    return 0
}

# --------------------------------------------------------------------------
# Entry point
# --------------------------------------------------------------------------
git_app() {
    # Never let shell tracing leak tokens.
    case "$-" in *x*) set +x ;; esac

    local action=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --verbose) _GHA_CLI_LEVEL="debug"; shift ;;
            --quiet) _GHA_CLI_LEVEL="warn"; shift ;;
            --dry-run) _GHA_DRY_RUN=1; shift ;;
            --profile)
                [[ $# -ge 2 ]] || _gha_fail 2 "--profile requires a name"
                _GHA_CLI_PROFILE="$2"; shift 2 ;;
            --profile=*) _GHA_CLI_PROFILE="${1#--profile=}"; shift ;;
            --config)
                [[ $# -ge 2 ]] || _gha_fail 2 "--config requires a file"
                _GHA_CONFIG_FILE="$2"; shift 2 ;;
            --config=*) _GHA_CONFIG_FILE="${1#--config=}"; shift ;;
            -h | --help | help) git_app_usage; return 0 ;;
            -V | --version | version) git_app_version; return 0 ;;
            -*)
                git_app_usage >&2
                _gha_fail 2 "Unknown option: $1" ;;
            *) action="$1"; shift; break ;;
        esac
    done
    if [[ -z "$action" ]]; then git_app_usage; return 0; fi

    # Log level for the commands that run before the configuration is loaded
    # (pass-through, git config). _gha_load_config applies it again later,
    # including a level set in a config file or git config.
    if [[ -n "$_GHA_CLI_LEVEL" ]]; then
        _GHA_LOG_LEVEL="$(_gha_level_num "$_GHA_CLI_LEVEL")"
    elif [[ -n "${GIT_APP_LOG_LEVEL:-}" ]]; then
        _GHA_LOG_LEVEL="$(_gha_level_num "$GIT_APP_LOG_LEVEL")" || _GHA_LOG_LEVEL=2
    fi

    case "$action" in
        clone | add | commit | fetch | pull | push | ls-remote | check | session | token | revoke | sps) ;;
        config)
            # show/init/profiles are git-app's own configuration; anything
            # else is `git config`, run from the current directory, no token.
            case "${1:-}" in
                "" | show | init | profiles) ;;
                *)
                    _gha_config_reject_credentials "$@"
                    if [[ "$_GHA_DRY_RUN" == "1" ]]; then
                        _gha_log info "DRY RUN: would run: $(_gha_quote_cmd git config "$@")"
                        return 0
                    fi
                    exec git config "$@"
                    ;;
            esac
            ;;
        submodule)
            # Only `update` touches the network; every other subcommand
            # (init, status, summary, foreach, deinit, absorbgitdirs,
            # set-url, set-branch, sync, add) is plain git, no token.
            local -a sm_lead=()
            while [[ "${1:-}" == "-q" || "${1:-}" == "--quiet" ]]; do sm_lead+=("$1"); shift; done
            if [[ "${1:-}" != "update" ]]; then
                if [[ "$_GHA_DRY_RUN" == "1" ]]; then
                    _gha_log info "DRY RUN: would run: $(_gha_quote_cmd git submodule ${sm_lead[@]+"${sm_lead[@]}"} "$@")"
                    return 0
                fi
                exec git submodule ${sm_lead[@]+"${sm_lead[@]}"} "$@"
            fi
            shift
            if [[ ${#sm_lead[@]} -gt 0 ]]; then set -- "${sm_lead[@]}" "$@"; fi
            ;;
        *)
            # Passthrough standard git commands (status, checkout, branch,
            # switch, diff, log, ...) in the current directory, no token.
            _gha_passthrough "$action" "$@"
            ;;
    esac

    _gha_load_config

    if [[ -n "$GIT_USER_NAME" || -n "$GIT_USER_EMAIL" ]]; then
        [[ -n "$GIT_USER_NAME" && -n "$GIT_USER_EMAIL" ]] ||
            _gha_fail 2 "Set both GIT_USER_NAME and GIT_USER_EMAIL, or leave both unset."
    fi
    # Every commit and push must be attributable to a known identity.
    case "$action" in
        commit | push)
            [[ -n "$GIT_USER_NAME" && -n "$GIT_USER_EMAIL" ]] ||
                _gha_fail 2 "GIT_USER_NAME and GIT_USER_EMAIL are required for '$action'." \
                    "Not found in the environment, the git-app config files or git config (git-app.git-user-name / git-app.git-user-email, or user.name / user.email)."
            local email_re='^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}$'
            [[ "$GIT_USER_EMAIL" =~ $email_re ]] ||
                _gha_fail 2 "GIT_USER_EMAIL is not a valid email address: $GIT_USER_EMAIL" \
                    "Use the form name@domain.tld."
            ;;
    esac

    local repo_dir=""
    case "$action" in
        sps)
            case "${1:-}" in
                init)
                    cat <<'EOF'
export GH_APP_ID="$(get_secret git-app-id 2>/dev/null || get_env git-app-id 2>/dev/null)"
export GH_APP_INSTALLATION_ID="$(get_secret git-app-installation-id 2>/dev/null || get_env git-app-installation-id 2>/dev/null)"
export GH_HOST="$(get_secret git-host 2>/dev/null || get_env git-host 2>/dev/null)"
export GIT_USER_NAME="$(get_secret git-user-name 2>/dev/null || get_env git-user-name 2>/dev/null)"
export GIT_USER_EMAIL="$(get_secret git-user-email 2>/dev/null || get_env git-user-email 2>/dev/null)"
export GH_APP_PRIVATE_KEY="$(get_secret git-app-private-key 2>/dev/null || get_secret git-cert 2>/dev/null || get_env git-app-private-key 2>/dev/null || get_env git-cert 2>/dev/null)"
EOF
                    return 0
                    ;;
                *)
                    _gha_fail 2 "Usage: rk git-app sps init" ;;
            esac
            ;;
        config)
            case "${1:-}" in
                "" | show)
                    printf 'Profile: %s\n' "${_GHA_PROFILE:-(none)}"
                    _gha_config_show ;;
                init) _gha_config_init ;;
                profiles) _gha_config_profiles ;;
                *) _gha_fail 2 "Usage: rk git-app config [show|init|profiles]" ;;
            esac
            return 0
            ;;
        revoke)
            # Revoke a token previously printed by `git-app token`. Only the host
            # is needed; the token comes from $GH_APP_TOKEN or the first stdin line.
            [[ $# -eq 0 ]] || _gha_fail 2 "Usage: rk git-app revoke   (token in \$GH_APP_TOKEN or on stdin)"
            _gha_require_commands curl
            [[ -n "$GH_HOST" ]] || _gha_fail 2 "Missing required configuration: GH_HOST" \
                "Set GH_HOST or a config file ($(_gha_user_config_path))."
            _gha_configure_api_base
            _GHA_TOKEN="${GH_APP_TOKEN:-}"
            if [[ -z "$_GHA_TOKEN" && ! -t 0 ]]; then IFS= read -r _GHA_TOKEN || true; fi
            [[ -n "$_GHA_TOKEN" ]] || _gha_fail 2 "No token to revoke." \
                "Set GH_APP_TOKEN or pipe the token on stdin."
            [[ "$_GHA_TOKEN" =~ ^[A-Za-z0-9_.-]+$ ]] || { _GHA_TOKEN=""; _gha_fail 2 "The token has an unexpected format."; }
            if [[ "$_GHA_DRY_RUN" == "1" ]]; then
                _gha_log info "DRY RUN: would revoke the token (DELETE ${_GHA_API_BASE}/installation/token)"
                _GHA_TOKEN=""
                return 0
            fi
            local rcode
            rcode="$(_gha_curl_with_bearer "$_GHA_TOKEN" \
                --silent --show-error \
                --connect-timeout 10 --max-time 30 \
                --output /dev/null --write-out '%{http_code}' \
                --request DELETE "${_GHA_API_BASE}/installation/token" \
                --header "Accept: application/vnd.github+json" 2>/dev/null || true)"
            _GHA_TOKEN=""
            case "$rcode" in
                204) _gha_log info "Installation token revoked"; return 0 ;;
                401) _gha_fail 3 "Token already expired or revoked (HTTP 401)." ;;
                *) _gha_fail 3 "Token revocation failed (HTTP ${rcode:-no response})." ;;
            esac
            ;;
        add)
            repo_dir="$(git rev-parse --show-toplevel 2>/dev/null)" ||
                _gha_fail 2 "Run 'rk git-app add' from inside a Git working tree."
            if [[ "$_GHA_DRY_RUN" == "1" ]]; then
                _gha_log info "DRY RUN: git add --dry-run (nothing is staged)"
                if [[ "$#" -gt 0 ]]; then
                    git -C "$repo_dir" add --dry-run "$@"
                else
                    git -C "$repo_dir" add --dry-run -A
                fi
                return 0
            fi
            _gha_configure_identity "$repo_dir"
            if [[ "$#" -gt 0 ]]; then
                git -C "$repo_dir" add "$@"
            else
                git -C "$repo_dir" add -A
            fi
            _gha_log info "Changes staged successfully"
            return 0
            ;;
        commit)
            repo_dir="$(git rev-parse --show-toplevel 2>/dev/null)" ||
                _gha_fail 2 "Run 'rk git-app commit' from inside a Git working tree."
            [[ "$#" -gt 0 ]] ||
                _gha_fail 2 "Usage: rk git-app commit \"commit message\" (or: commit -m \"commit message\")"
            if [[ "$_GHA_DRY_RUN" == "1" ]]; then
                _gha_log info "DRY RUN: git commit --dry-run (nothing is committed)"
                if [[ "$1" == -* ]]; then
                    git -C "$repo_dir" commit --dry-run "$@" || true
                else
                    git -C "$repo_dir" commit --dry-run -m "$*" || true
                fi
                return 0
            fi
            _gha_configure_identity "$repo_dir"
            if [[ "$1" == -* ]]; then
                git -C "$repo_dir" commit "$@"
            else
                git -C "$repo_dir" commit -m "$*"
            fi
            _gha_log info "Commit created successfully"
            return 0
            ;;
    esac

    # ---- Network operations (clone/fetch/pull/push/check/session) ----
    _gha_require_commands openssl curl jq
    _gha_require_remote_config

    trap _gha_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    _GHA_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gh-app-git.XXXXXX")" ||
        _gha_fail 1 "Could not create temporary directory."
    chmod 700 "$_GHA_TMP_DIR"

    local remote="origin" repo_url="" destination="" perm="read" target="" n i
    local clone_recurse=0 clone_sm_shallow=0 clone_sm_remote=0 clone_no_wt=0 clone_sm_quiet=0
    local -a clone_sm_opts=() clone_sm_paths=() sm_pathspecs=()
    local -a fetch_all_remotes=() fetch_all_args=()
    local -a refspecs=()
    local -a session_cmd=()
    _GHA_CMD=()

    case "$action" in
        clone)
            _gha_parse_git_args clone "$@"
            n=${#_GHA_POS[@]}
            [[ $n -ge 1 ]] || _gha_fail 2 "Usage: rk git-app clone [git-clone options] <repo-url> [directory]"
            [[ $n -le 2 ]] || _gha_fail 2 "Too many arguments for clone: ${_GHA_POS[2]}"
            repo_url="${_GHA_POS[0]}"
            destination="${_GHA_POS[1]:-}"
            _gha_parse_repo_url "$repo_url"
            # --recurse-submodules / --recursive: git clone would fetch the
            # submodules in child processes that git-app cannot authenticate.
            # Clone without them, then run the authenticated submodule update.
            local -a copts=()
            local o oname cvalopts
            cvalopts="$(_gha_value_options clone)"
            for ((i = 0; i < ${#_GHA_OPTS[@]}; i++)); do
                o="${_GHA_OPTS[i]}"
                oname="${o%%=*}"
                if [[ "$o" != *=* && "$cvalopts" == *" $oname "* ]]; then
                    copts+=("$o" "${_GHA_OPTS[i + 1]}")
                    case "$oname" in -j | --jobs) clone_sm_opts+=(--jobs "${_GHA_OPTS[i + 1]}") ;; esac
                    i=$((i + 1))
                    continue
                fi
                if [[ "$oname" == --recurs* && ( "--recurse-submodules" == "$oname"* || "--recursive" == "$oname"* ) ]]; then
                    clone_recurse=1
                    if [[ "$o" == *=* ]]; then clone_sm_paths+=("${o#*=}"); fi
                    continue
                fi
                case "$o" in
                    --no-recurse-submodules) clone_recurse=0; clone_sm_paths=(); continue ;;
                    --shallow-submodules) clone_sm_shallow=1; continue ;;
                    --no-shallow-submodules) clone_sm_shallow=0; continue ;;
                    --remote-submodules) clone_sm_remote=1; continue ;;
                    --no-remote-submodules) clone_sm_remote=0; continue ;;
                    --bare | --mirror | -n | --no-checkout) clone_no_wt=1 ;;
                    -q | --quiet) clone_sm_quiet=1 ;;
                    -j?*) clone_sm_opts+=(--jobs "${o#-j}") ;;
                    --jobs=*) clone_sm_opts+=("$o") ;;
                esac
                copts+=("$o")
            done
            if [[ "$clone_recurse" == "1" && "$clone_no_wt" == "1" ]]; then
                _gha_log warn "No working tree (--bare/--mirror/--no-checkout): submodules are not updated"
                clone_recurse=0
            fi
            _GHA_CMD=(clone ${copts[@]+"${copts[@]}"} -- "$_GHA_NORMALIZED_URL")
            if [[ -n "$destination" ]]; then _GHA_CMD+=("$destination"); fi
            ;;
        fetch | pull | push)
            repo_dir="$(git rev-parse --show-toplevel 2>/dev/null)" ||
                _gha_fail 2 "Run 'rk git-app $action' from inside the Git working tree."
            _gha_parse_git_args "$action" "$@"
            n=${#_GHA_POS[@]}

            if [[ "$action" == "fetch" ]] && _gha_has_opt --all; then
                if [[ $n -gt 0 ]]; then
                    _gha_fail 2 "fetch --all does not take a repository argument: ${_GHA_POS[0]}"
                fi
                # For fetch --all across multiple remotes, mint an installation-wide token
                _GHA_REPO_OWNER=""
                _GHA_REPO_NAME=""
                # Only the remotes on GH_HOST are fetched (the others are skipped
                # with a warning), by name. git refuses "--all <names>" (it reads
                # the names as refspecs), so --all becomes --multiple <names>.
                local name o
                while IFS= read -r name; do
                    if [[ -n "$name" ]]; then fetch_all_remotes+=("$name"); fi
                done < <(_gha_managed_remotes "$repo_dir")
                [[ ${#fetch_all_remotes[@]} -gt 0 ]] ||
                    _gha_fail 2 "No remotes on $GH_HOST to fetch from." \
                        "Add a remote on $GH_HOST, or fetch other remotes with 'git fetch <remote>'."
                fetch_all_args=(fetch)
                for o in ${_GHA_OPTS[@]+"${_GHA_OPTS[@]}"}; do
                    [[ "$o" == "--all" ]] || fetch_all_args+=("$o")
                done
                fetch_all_args+=(--multiple "${fetch_all_remotes[@]}")
                _GHA_CMD=(-C "$repo_dir" "${fetch_all_args[@]}")
            else
                remote="${_GHA_POS[0]:-origin}"
                for ((i = 1; i < n; i++)); do refspecs+=("${_GHA_POS[i]}"); done

                if [[ "$action" == "push" ]]; then
                    repo_url="$(git -C "$repo_dir" remote get-url --push "$remote" 2>/dev/null)" ||
                        _gha_fail 2 "Git remote '$remote' is not configured in this repository."
                    perm="write"
                else
                    repo_url="$(git -C "$repo_dir" remote get-url "$remote" 2>/dev/null)" ||
                        _gha_fail 2 "Git remote '$remote' is not configured in this repository."
                fi
                _gha_parse_repo_url "$repo_url"

                if [[ ${#refspecs[@]} -eq 0 ]]; then
                    if [[ "$action" == "push" ]] && _gha_has_opt --delete -d; then
                        _gha_fail 2 "push --delete needs an explicit branch." \
                            "e.g. rk git-app push --delete $remote old-branch"
                    elif [[ "$action" == "push" ]] && _gha_has_opt --tags --all --mirror; then
                        : # these push sets of refs; do not add the current branch
                    elif [[ "$action" == "pull" || "$action" == "push" ]]; then
                        local cur_branch
                        cur_branch="$(git -C "$repo_dir" symbolic-ref --quiet --short HEAD)" ||
                            _gha_fail 2 "Cannot determine the current branch." \
                                "Supply a branch, e.g. 'rk git-app $action $remote main'."
                        refspecs+=("$cur_branch")
                    fi
                fi
                _GHA_CMD=(-C "$repo_dir" "$action" ${_GHA_OPTS[@]+"${_GHA_OPTS[@]}"} "$remote"
                    ${refspecs[@]+"${refspecs[@]}"})
            fi
            ;;
        ls-remote)
            # Split options from positionals; the first positional is a URL or remote name.
            _gha_parse_git_args ls-remote "$@"
            target="${_GHA_POS[0]:-origin}"
            repo_url="$(_gha_detect_repo_url "$target")"
            if [[ -z "$repo_url" && -n "${_GHA_POS[0]:-}" ]]; then repo_url="${_GHA_POS[0]}"; fi
            [[ -n "$repo_url" ]] || _gha_fail 2 "Usage: rk git-app ls-remote [repo-url | remote] [args...]"
            _gha_parse_repo_url "$repo_url"
            # Pass the clean URL, never the remote name, so git does not read a stored token.
            local -a lsrest=()
            for ((i = 1; i < ${#_GHA_POS[@]}; i++)); do lsrest+=("${_GHA_POS[i]}"); done
            _GHA_CMD=(ls-remote ${_GHA_OPTS[@]+"${_GHA_OPTS[@]}"} "$_GHA_NORMALIZED_URL" ${lsrest[@]+"${lsrest[@]}"})
            ;;
        submodule)
            # git-app submodule update [options] [--] [<path>...]
            repo_dir="$(git rev-parse --show-toplevel 2>/dev/null)" ||
                _gha_fail 2 "Run 'rk git-app submodule update' from inside a Git working tree."
            _GHA_SM_OPTS=()
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --) shift; while [[ $# -gt 0 ]]; do sm_pathspecs+=("$1"); shift; done; break ;;
                    --init) _GHA_SM_INIT=1; _GHA_SM_OPTS+=("$1") ;;
                    --recursive) _GHA_SM_RECURSIVE=1 ;;
                    --remote) _GHA_SM_REMOTE=1; _GHA_SM_OPTS+=("$1") ;;
                    -N | --no-fetch) _GHA_SM_NOFETCH=1; _GHA_SM_OPTS+=("$1") ;;
                    -q | --quiet) _GHA_SM_QUIET=1 ;;
                    --depth)
                        [[ $# -ge 2 ]] || _gha_fail 2 "Option --depth requires a value."
                        _GHA_SM_DEPTH="$2"; _GHA_SM_OPTS+=("$1" "$2"); shift ;;
                    --depth=*) _GHA_SM_DEPTH="${1#--depth=}"; _GHA_SM_OPTS+=("$1") ;;
                    --reference | -j | --jobs | --filter | --ref-format)
                        [[ $# -ge 2 ]] || _gha_fail 2 "Option $1 requires a value."
                        _GHA_SM_OPTS+=("$1" "$2"); shift ;;
                    -*) _GHA_SM_OPTS+=("$1") ;;
                    *) sm_pathspecs+=("$1") ;;
                esac
                shift
            done
            if [[ -n "$_GHA_SM_DEPTH" && ! "$_GHA_SM_DEPTH" =~ ^[0-9]+$ ]]; then
                _gha_fail 2 "--depth must be a number: $_GHA_SM_DEPTH"
            fi
            ;;
        check)
            [[ $# -le 1 ]] || _gha_fail 2 "Usage: rk git-app check [repo-url | remote]"
            target="${1:-}"
            repo_url="$(_gha_detect_repo_url "$target")"
            if [[ "$target" != https://* && -n "$repo_url" && "$repo_url" != "$GH_HOST/"* ]]; then
                # Auto-detected remote is on another host: validate the App only.
                _gha_log warn "Remote is not on $GH_HOST; skipping repository check"
                repo_url=""
            fi
            if [[ -n "$repo_url" ]]; then _gha_parse_repo_url "$repo_url"; fi
            ;;
        session | token)
            local all_repos=0
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --write) perm="write"; shift ;;
                    --pull-requests) _GHA_EXTRA_PERMS="$_GHA_EXTRA_PERMS pull_requests"; shift ;;
                    --issues) _GHA_EXTRA_PERMS="$_GHA_EXTRA_PERMS issues"; shift ;;
                    --all-repos) all_repos=1; shift ;;
                    --repo)
                        [[ $# -ge 2 ]] || _gha_fail 2 "--repo requires a URL or remote name"
                        target="$2"; shift 2 ;;
                    --repo=*) target="${1#--repo=}"; shift ;;
                    --)
                        [[ "$action" == "session" ]] ||
                            _gha_fail 2 "'token' does not run a command." "Use: TOKEN=\$(rk git-app token [--all-repos | --repo <url>])"
                        shift
                        while [[ $# -gt 0 ]]; do session_cmd+=("$1"); shift; done
                        ;;
                    *)
                        _gha_fail 2 "Unknown $action argument: $1" \
                            "Usage: rk git-app $action [--write] [--pull-requests] [--issues] [--all-repos | --repo <url|remote>]$([[ "$action" == "session" ]] && printf ' [-- command [args...]]')" ;;
                esac
            done
            if [[ "$all_repos" == "1" && -n "$target" ]]; then
                _gha_fail 2 "Cannot combine --all-repos and --repo."
            fi
            if [[ "$all_repos" == "0" ]]; then
                repo_url="$(_gha_detect_repo_url "$target")"
                [[ -n "$repo_url" ]] || _gha_fail 2 "Cannot determine the repository for the $action." \
                    "Run inside a working tree with an HTTPS remote, pass --repo <url|remote>, or use --all-repos."
                _gha_parse_repo_url "$repo_url"
            fi
            if [[ -n "${GIT_APP_SESSION_TOKEN:-}" ]]; then
                _gha_fail 2 "Already inside a git-app session." \
                    "Run git-app actions directly; they reuse the session token. Exit the session first to start another."
            fi
            ;;
    esac

    local key_display="$GH_APP_PRIVATE_KEY"
    if grep -q "BEGIN .*PRIVATE KEY" <<< "$key_display"; then
        key_display="(in-memory PEM key)"
    fi
    _gha_log info "Configuration OK (host: $GH_HOST${_GHA_PROFILE:+, profile: $_GHA_PROFILE}, key: $key_display)"

    # ---- submodule update: tokens per level, see _gha_sm_update ----
    if [[ "$action" == "submodule" ]]; then
        if [[ "$_GHA_DRY_RUN" == "1" ]]; then
            _gha_check_private_key
            _gha_make_jwt
            _GHA_JWT=""
            _gha_log info "DRY RUN: no network requests are made and no token is minted"
        fi
        local -a sm_paths=()
        local p
        if [[ ${#sm_pathspecs[@]} -gt 0 ]]; then
            # Pathspecs are relative to the current directory, as in git.
            _gha_sm_gitlinks "$PWD" --full-name --error-unmatch -- "${sm_pathspecs[@]}" > "$_GHA_TMP_DIR/sm-paths"
            while IFS= read -r -d '' p; do sm_paths+=("$p"); done < "$_GHA_TMP_DIR/sm-paths"
            if [[ ${#sm_paths[@]} -eq 0 ]]; then
                _gha_log warn "No submodules match: ${sm_pathspecs[*]}"
                return 0
            fi
        fi
        _gha_sm_update "$repo_dir" 1 ${sm_paths[@]+"${sm_paths[@]}"}
        if [[ "$_GHA_DRY_RUN" != "1" ]]; then _gha_log info "Submodule update completed successfully"; fi
        return 0
    fi

    # ---- Dry run: local validation only, then describe what would happen ----
    if [[ "$_GHA_DRY_RUN" == "1" ]]; then
        _gha_check_private_key
        _gha_make_jwt
        _GHA_JWT=""
        _gha_log info "DRY RUN: no network requests are made and no token is minted"
        _gha_log info "Local checks passed: configuration, private key, JWT signing"
        if [[ "$action" == "check" ]]; then
            _gha_log info "Would verify: App (GET /app), installation $GH_APP_INSTALLATION_ID${_GHA_REPO_NAME:+, repository ${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}}"
        elif [[ -n "$_GHA_REPO_NAME" ]]; then
            _gha_log info "Would verify installation $GH_APP_INSTALLATION_ID and mint a token ($(_gha_perm_label "$perm")) for ${_GHA_REPO_OWNER}/${_GHA_REPO_NAME} on $GH_HOST"
        else
            _gha_log info "Would verify installation $GH_APP_INSTALLATION_ID and mint a token ($(_gha_perm_label "$perm")) for all installation repositories on $GH_HOST"
        fi
        if [[ ${#_GHA_CMD[@]} -gt 0 ]]; then
            _gha_log info "Would run: git -c credential.helper= $(_gha_quote_cmd "${_GHA_CMD[@]}")"
        fi
        if [[ "$clone_recurse" == "1" ]]; then
            _gha_log info "Would then run in ${destination:-$_GHA_REPO_NAME}: git-app submodule update --init --recursive${clone_sm_paths[*]:+ -- ${clone_sm_paths[*]}}"
            _gha_log info "Submodule repositories are known only after the clone; their token is minted then"
        fi
        if [[ "$action" == "token" ]]; then
            _gha_log info "Would print the token on stdout and leave it valid until it expires (not revoked)"
        fi
        if [[ "$action" == "session" ]]; then
            if [[ ${#session_cmd[@]} -gt 0 ]]; then
                _gha_log info "Would run in session: $(_gha_quote_cmd "${session_cmd[@]}")"
            else
                _gha_log info "Would start an interactive shell with the session token"
            fi
        fi
        return 0
    fi

    # ---- check: validate App, installation and (optionally) repository ----
    if [[ "$action" == "check" ]]; then
        _gha_check_private_key
        _gha_make_jwt
        _gha_validate_app
        _gha_resolve_installation
        _gha_validate_installation
        if [[ -n "$_GHA_REPO_NAME" ]]; then
            _gha_mint_token read
            _gha_validate_repo read
        else
            _gha_log info "No repository given or detected; skipped repository access check"
        fi
        _gha_log info "All checks passed"
        return 0
    fi

    # ---- token: print ONE token on stdout and leave it valid (no revocation) ----
    if [[ "$action" == "token" ]]; then
        # If validation fails after minting, the EXIT trap still revokes the token;
        # it is kept only once everything succeeded.
        _gha_mint_and_validate "$perm"
        _GHA_KEEP_TOKEN=1
        if [[ -t 1 ]]; then
            _gha_log warn "stdout is a terminal: the token is printed in clear text. Use TOKEN=\$(rk git-app token ...)"
        fi
        if [[ -n "$_GHA_REPO_NAME" ]]; then
            _gha_log info "Token issued for ${_GHA_REPO_OWNER}/${_GHA_REPO_NAME} ($(_gha_perm_label "$perm")), valid until ${_GHA_TOKEN_EXPIRES:-about 1 hour from now}. Not revoked; run 'rk git-app revoke' to revoke early."
        else
            _gha_log info "Token issued for all installation repositories ($(_gha_perm_label "$perm")), valid until ${_GHA_TOKEN_EXPIRES:-about 1 hour from now}. Not revoked; run 'rk git-app revoke' to revoke early."
        fi
        printf '%s\n' "$_GHA_TOKEN"
        return 0
    fi

    # ---- session: one token, one repository, revoked when the command ends ----
    if [[ "$action" == "session" ]]; then
        local src=0 expires
        _gha_mint_and_validate "$perm"
        expires=$(($(date +%s) + 3300))   # tokens last 1h; stay conservative
        if [[ ${#session_cmd[@]} -eq 0 ]]; then
            local shell_path="${SHELL:-/bin/sh}"
            [[ -x "$shell_path" ]] || shell_path="/bin/sh"
            session_cmd=("$shell_path" -i)
            _gha_log info "Session started for ${_GHA_REPO_OWNER}/${_GHA_REPO_NAME} ($(_gha_perm_label "$perm")). Exit the shell to revoke the token."
        fi
        # Ctrl-C belongs to the session command; a no-op trap (not "ignore") is
        # reset to default in the child, so the child still receives SIGINT.
        trap ':' INT
        (
            export GIT_APP_SESSION_TOKEN="$_GHA_TOKEN"
            export GIT_APP_SESSION_REPO="${_GHA_REPO_NAME:+"${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}"}"
            export GIT_APP_SESSION_REPO="${GIT_APP_SESSION_REPO:-*}"
            export GIT_APP_SESSION_HOST="$GH_HOST"
            export GIT_APP_SESSION_PERM="$perm"
            export GIT_APP_SESSION_EXPIRES="$expires"
            exec "${session_cmd[@]}"
        ) || src=$?
        exit "$src"
    fi

    # ---- clone/fetch/pull/push: token (session or fresh), then run git ----
    if ! _gha_session_reuse "$perm"; then
        _gha_mint_and_validate "$perm"
    fi
    if [[ -z "$_GHA_TOKEN_REPOS" ]]; then
        if [[ -n "$_GHA_REPO_NAME" ]]; then
            _GHA_TOKEN_REPOS="$(_gha_lower "${_GHA_REPO_OWNER}/${_GHA_REPO_NAME}")"
        else
            _GHA_TOKEN_REPOS="*"
        fi
    fi
    _gha_write_askpass

    case "$action" in
        clone)
            _gha_log info "Cloning $repo_url"
            _gha_git_url "${_GHA_CMD[@]}"
            _gha_configure_identity "${destination:-$_GHA_REPO_NAME}"
            if [[ "$clone_recurse" == "1" ]]; then
                local wt
                wt="$(cd "${destination:-$_GHA_REPO_NAME}" && pwd -P)" ||
                    _gha_fail 1 "Cloned working tree not found: ${destination:-$_GHA_REPO_NAME}"
                _GHA_SM_INIT=1
                _GHA_SM_RECURSIVE=1
                _GHA_SM_QUIET="$clone_sm_quiet"
                _GHA_SM_OPTS=(--init ${clone_sm_opts[@]+"${clone_sm_opts[@]}"})
                if [[ "$clone_sm_shallow" == "1" ]]; then _GHA_SM_DEPTH=1; _GHA_SM_OPTS+=(--depth 1); fi
                if [[ "$clone_sm_remote" == "1" ]]; then _GHA_SM_REMOTE=1; _GHA_SM_OPTS+=(--remote); fi
                local -a csm_paths=()
                local p
                if [[ ${#clone_sm_paths[@]} -gt 0 ]]; then
                    _gha_sm_gitlinks "$wt" --error-unmatch -- "${clone_sm_paths[@]}" > "$_GHA_TMP_DIR/sm-paths"
                    while IFS= read -r -d '' p; do csm_paths+=("$p"); done < "$_GHA_TMP_DIR/sm-paths"
                fi
                if [[ ${#clone_sm_paths[@]} -eq 0 || ${#csm_paths[@]} -gt 0 ]]; then
                    _gha_log info "Updating submodules of $wt"
                    _gha_sm_update "$wt" 1 ${csm_paths[@]+"${csm_paths[@]}"}
                fi
            fi
            ;;
        fetch)
            _gha_configure_identity "$repo_dir"
            if [[ -n "$_GHA_NORMALIZED_URL" ]]; then
                _gha_log info "Fetching from remote $remote"
                _gha_git_remote "$repo_dir" "$remote" "${_GHA_CMD[@]}"
            else
                # fetch --all: only the remotes on GH_HOST (worked out while parsing).
                _gha_log info "Fetching from remotes on $GH_HOST: ${fetch_all_remotes[*]}"
                # Pin each managed remote to its clean HTTPS URL (no embedded
                # token, no SSH rewrite); see _gha_remote_cfg.
                local saved_owner="$_GHA_REPO_OWNER" saved_name="$_GHA_REPO_NAME" saved_url="$_GHA_NORMALIZED_URL"
                _GHA_RCFG_K=(); _GHA_RCFG_V=()
                for name in "${fetch_all_remotes[@]}"; do
                    _gha_parse_repo_url "$(git -C "$repo_dir" remote get-url "$name")"
                    _gha_remote_cfg "$repo_dir" "$name" "$_GHA_NORMALIZED_URL"
                done
                _GHA_REPO_OWNER="$saved_owner"; _GHA_REPO_NAME="$saved_name"; _GHA_NORMALIZED_URL="$saved_url"
                _gha_rcfg_to_env
                _gha_git_env "$repo_dir" "${fetch_all_args[@]}"
            fi
            ;;
        pull)
            _gha_configure_identity "$repo_dir"
            _gha_log info "Pulling from remote $remote"
            _gha_git_remote "$repo_dir" "$remote" "${_GHA_CMD[@]}"
            ;;
        push)
            _gha_configure_identity "$repo_dir"
            _gha_log info "Pushing to remote $remote"
            _gha_git_remote "$repo_dir" "$remote" "${_GHA_CMD[@]}"
            ;;
        ls-remote)
            _gha_log info "Listing remote references for $repo_url"
            _gha_git_url "${_GHA_CMD[@]}"
            ;;
    esac

    _gha_log info "Git operation completed successfully"
}
