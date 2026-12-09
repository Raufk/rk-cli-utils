#!/usr/bin/env bash
set -euo pipefail

PASS=0
FAIL=0

test_assert() {
    local desc="$1"
    shift
    if "$@"; then
        echo "✅ PASS: $desc"
        PASS=$((PASS + 1))
    else
        echo "❌ FAIL: $desc"
        FAIL=$((FAIL + 1))
    fi
}

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_TEST_DIR"' EXIT

# Isolate from this machine's git and git-app configuration: git-app now also
# reads git config (git-app.*, user.name/user.email), and global hooks or
# identities would change the results.
export HOME="$TMP_TEST_DIR/isolated-home"
mkdir -p "$HOME"
export XDG_CONFIG_HOME="$HOME/.config"
export GIT_CONFIG_NOSYSTEM=1
unset GIT_USER_NAME GIT_USER_EMAIL GIT_APP_PROFILE GIT_APP_CONFIG GIT_APP_LOG_LEVEL GIT_APP_LOG_FILE \
    GH_APP_ID GH_APP_INSTALLATION_ID GH_APP_PRIVATE_KEY GH_HOST GH_API_URL GH_APP_TOKEN \
    GIT_APP_SESSION_TOKEN 2>/dev/null || true

# Generate mock RSA private key
KEY_FILE="$TMP_TEST_DIR/test_rsa.pem"
openssl genrsa -out "$KEY_FILE" 2048 2>/dev/null
chmod 600 "$KEY_FILE"
RAW_PEM="$(cat "$KEY_FILE")"

export SCRIPT_DIR="$ROOT_DIR/lib"
export PATH="$ROOT_DIR/bin:$ROOT_DIR/wrappers:$PATH"

# 1. Base CLI checks
test_assert "rk --version reports version" rk --version
test_assert "rk --help outputs usage" rk --help

# 2. SSH Setup checks
SSH_HOME="$TMP_TEST_DIR/home"
mkdir -p "$SSH_HOME"
test_assert "setup-ssh with file path" bash -c "HOME='$SSH_HOME' rk setup-ssh --user 'Test User' --email 'test@example.com' --key-file '$KEY_FILE' --host 'https://github.ibm.com:8443/'"
test_assert "setup-ssh created ~/.ssh/id_rsa" [ -f "$SSH_HOME/.ssh/id_rsa" ]
test_assert "setup-ssh rewrote Git config" bash -c "HOME='$SSH_HOME' git config --global --get-all url.'git@github.ibm.com:'.insteadOf | grep -q 'https://github.ibm.com/'"

# 3. Slack Payload check
test_assert "slack payload construction with delimiter" bash -c '
    source "'"$ROOT_DIR"'/lib/slack.sh"
    payload=$(construct_slack_payload "#channel" "good" "First line~Second line")
    echo "$payload" | jq -e ".attachments | length == 2" >/dev/null
'

# 4. git-app config actions
CFG_BASE="$TMP_TEST_DIR/cfg"
test_assert "git-app config init creates file" bash -c "XDG_CONFIG_HOME='$CFG_BASE' rk git-app config init"
test_assert "git-app config file exists" [ -f "$CFG_BASE/rk-cli-utils/git-app.conf" ]
test_assert "git-app config show runs" bash -c "XDG_CONFIG_HOME='$CFG_BASE' rk git-app config show | grep -q 'GH_APP_ID'"

# 5. git-app sps init
test_assert "git-app sps init outputs exports" bash -c "rk git-app sps init | grep -q 'export GH_APP_ID='"

# 6. Local Git repository commands via git-app
REPO_DIR="$TMP_TEST_DIR/repo"
git init "$REPO_DIR" >/dev/null
echo "hello" > "$REPO_DIR/file.txt"

test_assert "git-app add file" bash -c "cd '$REPO_DIR' && git-app add file.txt"
test_assert "git-app add status staged" bash -c "cd '$REPO_DIR' && git status --porcelain | grep -q 'A  file.txt'"

test_assert "git-app commit rejected without identity" bash -c "cd '$REPO_DIR' && env -u GIT_USER_NAME -u GIT_USER_EMAIL git-app commit 'No identity' 2>/dev/null; [ \$? -eq 2 ]"
test_assert "git-app commit" bash -c "cd '$REPO_DIR' && GIT_USER_NAME='Bot' GIT_USER_EMAIL='bot@ibm.com' git-app commit 'Initial commit'"
test_assert "git-app commit log exists" bash -c "cd '$REPO_DIR' && git log -1 --pretty=%B | grep -q 'Initial commit'"
test_assert "git-app commit rejected with invalid email" bash -c "cd '$REPO_DIR' && GIT_USER_NAME='Bot' GIT_USER_EMAIL='not-an-email' git-app commit 'Bad email' 2>/dev/null; [ \$? -eq 2 ]"

test_assert "git-app checkout -b" bash -c "cd '$REPO_DIR' && git-app checkout -b feature-test"
test_assert "git-app branch list" bash -c "cd '$REPO_DIR' && git-app branch | grep -q 'feature-test'"
test_assert "git-app status" bash -c "cd '$REPO_DIR' && git-app status | grep -q 'On branch feature-test'"

echo "change" >> "$REPO_DIR/file.txt"
test_assert "git-app diff" bash -c "cd '$REPO_DIR' && git-app diff | grep -q 'change'"
test_assert "git-app tag" bash -c "cd '$REPO_DIR' && git-app tag v1.0.0"

# 7. Remote Git operations dry-runs
export GH_APP_ID="1234"
export GH_APP_INSTALLATION_ID="5678"
export GH_HOST="https://github.ibm.com"
export GH_APP_PRIVATE_KEY="$KEY_FILE"

test_assert "git-app clone --dry-run (HTTPS)" rk git-app --dry-run clone --depth 1 https://github.ibm.com/org/repo.git
test_assert "git-app clone --dry-run (SSH git@)" rk git-app --dry-run clone git@github.ibm.com:org/repo.git
test_assert "git-app fetch --dry-run" bash -c "cd '$REPO_DIR' && git remote add origin https://github.ibm.com/org/repo.git 2>/dev/null || true; rk git-app --dry-run fetch --prune origin"
test_assert "git-app fetch --all --dry-run" bash -c "cd '$REPO_DIR' && rk git-app --dry-run fetch --all"
test_assert "git-app pull --dry-run" bash -c "cd '$REPO_DIR' && rk git-app --dry-run pull --rebase origin feature-test"
test_assert "git-app push rejected without identity (none in env, files or git config)" bash -c "cd '$REPO_DIR' && git config --local --unset-all user.name; git config --local --unset-all user.email; env -u GIT_USER_NAME -u GIT_USER_EMAIL rk git-app --dry-run push -u origin feature-test 2>/dev/null; [ \$? -eq 2 ]"
test_assert "git-app push --dry-run" bash -c "cd '$REPO_DIR' && GIT_USER_NAME='Bot' GIT_USER_EMAIL='bot@ibm.com' rk git-app --dry-run push -u origin feature-test"
test_assert "git-app push --tags --dry-run" bash -c "cd '$REPO_DIR' && GIT_USER_NAME='Bot' GIT_USER_EMAIL='bot@ibm.com' rk git-app --dry-run push --tags origin"
test_assert "git-app ls-remote --dry-run" rk git-app --dry-run ls-remote https://github.ibm.com/org/repo.git
test_assert "git-app check --dry-run" rk git-app --dry-run check https://github.ibm.com/org/repo.git
test_assert "git-app session --dry-run" rk git-app --dry-run session --repo https://github.ibm.com/org/repo.git -- echo "hello"
test_assert "git-app token --dry-run" rk git-app --dry-run token --all-repos
test_assert "git-app token --pull-requests --issues --dry-run" bash -c "rk git-app --dry-run token --all-repos --pull-requests --issues 2>&1 | grep -q 'contents: read, pull_requests: write, issues: write'"
test_assert "git-app session --pull-requests --dry-run" bash -c "rk git-app --dry-run session --repo https://github.ibm.com/org/repo.git --pull-requests -- true 2>&1 | grep -q 'pull_requests: write'"
test_assert "git-app token rejects unknown flag" bash -c "rk git-app --dry-run token --all-repos --bogus 2>/dev/null; [ \$? -eq 2 ]"
test_assert "git-app revoke --dry-run" bash -c "GH_HOST=https://github.ibm.com GH_APP_TOKEN=ghs_test123 rk git-app --dry-run revoke"

# 8. Raw PEM string support
test_assert "git-app with raw PEM string key" bash -c "GH_APP_ID=1234 GH_APP_INSTALLATION_ID=5678 GH_HOST=https://github.ibm.com GH_APP_PRIVATE_KEY='$RAW_PEM' rk git-app --dry-run check https://github.ibm.com/org/repo.git"

# 9. Dynamic get_env support
MOCK_BIN="$TMP_TEST_DIR/mock_bin"
mkdir -p "$MOCK_BIN"
cat << EOF > "$MOCK_BIN/get_env"
#!/bin/sh
case "\$1" in
    git-app-id) echo "1234" ;;
    git-app-installation-id) echo "5678" ;;
    git-host) echo "https://github.ibm.com" ;;
    git-app-private-key) cat "$KEY_FILE" ;;
esac
EOF
chmod +x "$MOCK_BIN/get_env"
# git-app does not call get_env itself: in SPS the pipeline runs
# eval "$(git-app sps init)" once, which exports the settings from get_secret/get_env.
test_assert "git-app with settings from get_env via eval \"\$(git-app sps init)\"" \
    env -i PATH="$MOCK_BIN:$ROOT_DIR/bin:$ROOT_DIR/wrappers:$PATH" HOME="$TMP_TEST_DIR" SCRIPT_DIR="$ROOT_DIR/lib" \
    bash -c 'set -e; eval "$(rk git-app sps init)"; [ "$GH_APP_ID" = 1234 ] && [ "$GH_HOST" = https://github.ibm.com ] &&
        rk git-app --dry-run check https://github.ibm.com/org/repo.git'
test_assert "without eval \"\$(git-app sps init)\" the get_env settings are not used (exit 2)" \
    env -i PATH="$MOCK_BIN:$ROOT_DIR/bin:$ROOT_DIR/wrappers:$PATH" HOME="$TMP_TEST_DIR" SCRIPT_DIR="$ROOT_DIR/lib" \
    bash -c 'rk git-app --dry-run check https://github.ibm.com/org/repo.git 2>/dev/null; [ $? -eq 2 ]'

# 10. Security denial check
test_assert "git-app rejects dangerous --upload-pack option" bash -c "! rk git-app --dry-run clone --upload-pack /bad/exec https://github.ibm.com/org/repo.git 2>/dev/null"

# 11. Remote URL pinning: global https->ssh rewrite and embedded credentials
RU_REPO="$TMP_TEST_DIR/ru_repo"
RU_HOME="$TMP_TEST_DIR/ru_home"
RU_CLEAN="https://github.ibm.com/lakehouse/infra-baseline.git"
mkdir -p "$RU_HOME"
git init -q "$RU_REPO"
git config --file "$RU_HOME/.gitconfig" url."git@github.ibm.com:".insteadOf "https://github.ibm.com/"
# Prints "<first fetch URL>|<push URLs, space-separated>" as git-app would resolve them.
ru_resolve() {
    HOME="$RU_HOME" GH_HOST=https://github.ibm.com bash -c '
        set -euo pipefail
        source "$1/git.sh"
        _GHA_RCFG_K=(); _GHA_RCFG_V=()
        _gha_remote_cfg "$2" origin "$3"
        _gha_rcfg_to_env
        export "${_GHA_CFG_ENV[@]}"
        f="$(git -C "$2" remote get-url origin)"
        p="$(git -C "$2" remote get-url --push --all origin | tr "\n" " ")"
        printf "%s|%s" "$f" "${p% }"
    ' _ "$SCRIPT_DIR" "$RU_REPO" "$RU_CLEAN"
}
ru_expect() { [ "$(ru_resolve)" = "$RU_CLEAN|$RU_CLEAN" ]; }

git -C "$RU_REPO" remote add origin "https://x-access-token:OLD_TOKEN@github.ibm.com/lakehouse/infra-baseline.git"
test_assert "global insteadOf rewrites plain git push to SSH (precondition)" bash -c "HOME='$RU_HOME' git -C '$RU_REPO' -c remote.origin.pushurl='$RU_CLEAN' remote get-url --push origin | grep -q '^git@'"
test_assert "embedded-token remote + global SSH rewrite resolve to clean HTTPS" ru_expect
git -C "$RU_REPO" remote set-url origin "git@github.ibm.com:lakehouse/infra-baseline.git"
test_assert "SCP-style SSH remote resolves to clean HTTPS" ru_expect
git -C "$RU_REPO" remote set-url origin "ssh://git@github.ibm.com/lakehouse/infra-baseline"
test_assert "ssh:// remote without .git resolves to clean HTTPS" ru_expect
git -C "$RU_REPO" remote set-url origin "$RU_CLEAN"
git -C "$RU_REPO" remote set-url --push origin "$RU_CLEAN"
test_assert "stored HTTPS pushurl is kept off SSH and pushed once" ru_expect
git -C "$RU_REPO" remote set-url --push origin "https://x-access-token:OLD_TOKEN@github.ibm.com/lakehouse/infra-baseline.git"
test_assert "stored pushurl with embedded token resolves to clean HTTPS once" ru_expect
test_assert "url key ignores scheme, credentials, case and .git" bash -c '
    source "$1/git.sh"
    a="$(_gha_url_key "https://x-access-token:T@GitHub.ibm.com/Lakehouse/Repo.git")"
    b="$(_gha_url_key "git@github.ibm.com:lakehouse/repo")"
    c="$(_gha_url_key "ssh://git@github.ibm.com:22/lakehouse/repo.git/")"
    [ "$a" = "github.ibm.com/lakehouse/repo" ] && [ "$a" = "$b" ] && [ "$b" = "$c" ]
' _ "$SCRIPT_DIR"
test_assert "remote of another repository is not remapped" bash -c '
    source "$1/git.sh"
    [ "$(_gha_url_key "https://github.ibm.com/other/repo.git")" != "$(_gha_url_key "$2")" ]
' _ "$SCRIPT_DIR" "$RU_CLEAN"

# 12. Real transport under a global HTTPS->SSH rewrite (no network: SSH is
#     stubbed, HTTPS goes to a closed local proxy port and fails fast)
git config --file "$RU_HOME/.gitconfig" http.proxy "http://127.0.0.1:1"
git -C "$RU_REPO" -c user.name=t -c user.email=t@example.com commit -q --allow-empty --no-verify -m init
git -C "$RU_REPO" config --unset-all remote.origin.pushurl || true
git -C "$RU_REPO" remote set-url origin "https://x-access-token:OLD_TOKEN@github.ibm.com/lakehouse/infra-baseline.git"
# ru_uses_https <push|fetch|ls-remote>: true when git did not fall back to SSH
ru_uses_https() {
    ! HOME="$RU_HOME" GH_HOST=https://github.ibm.com GIT_SSH_COMMAND='echo TRANSPORT=SSH >&2; exit 1' bash -c '
        source "$1/git.sh"
        _GHA_TOKEN=fake; _GHA_TMP_DIR="$(mktemp -d)"; _gha_write_askpass
        _GHA_NORMALIZED_URL="$3"
        case "$4" in
            ls-remote) _gha_git_url ls-remote "$3" ;;
            *) _gha_git_remote "$2" origin -C "$2" "$4" origin HEAD ;;
        esac
        rm -rf "$_GHA_TMP_DIR"
    ' _ "$SCRIPT_DIR" "$RU_REPO" "$RU_CLEAN" "$1" 2>&1 | grep -q "TRANSPORT=SSH"
}
test_assert "push uses HTTPS despite global SSH rewrite" ru_uses_https push
test_assert "fetch uses HTTPS despite global SSH rewrite" ru_uses_https fetch
test_assert "ls-remote/clone URL uses HTTPS despite global SSH rewrite" ru_uses_https ls-remote

# 13. Submodules, end to end without network.
#   - fake curl answers the GitHub API (mint, validate, revoke) and logs requests
#   - a stub git-remote-https (in a copy of git's exec path) asks git-app's
#     askpass for credentials, logs what it got, and serves local bare repos
#   - the fake HOME rewrites https -> ssh globally and SSH is stubbed to fail,
#     so any fallback to SSH is caught
SM="$TMP_TEST_DIR/sm"
export SM_BARE="$SM/bare" SM_BARE_OTHER="$SM/bare-other"
export SM_API_LOG="$SM/api.log" SM_TRANSPORT_LOG="$SM/transport.log" SM_SSH_LOG="$SM/ssh.log"
export SM_FAKE_TOKEN="ghs_FAKEtoken0123456789abcdefghijklmnop" SM_FAKE_MISSING=""
mkdir -p "$SM_BARE/org" "$SM_BARE/other-org" "$SM_BARE_OTHER/org" "$SM/fakebin" "$SM/xp" "$SM/home" "$SM/work"
git config --file "$SM/home/.gitconfig" url."git@github.ibm.com:".insteadOf "https://github.ibm.com/"

cat > "$SM/fakebin/curl" <<'CURL_EOF'
#!/usr/bin/env bash
# Fake curl for the GitHub API. The bearer arrives on stdin (--config -).
cat >/dev/null
method=GET url="" data="" out="" wo="" hdr=""
while [ $# -gt 0 ]; do
    case "$1" in
        --request) method="$2"; shift 2 ;;
        --data) data="$2"; shift 2 ;;
        --output) out="$2"; shift 2 ;;
        --write-out) wo="$2"; shift 2 ;;
        --dump-header) hdr="$2"; shift 2 ;;
        --header | --connect-timeout | --max-time | --proto | --config) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
path="${url#*/api/v3}"
code=200 body='{}'
missing() { case " $SM_FAKE_MISSING " in *" $1 "*) return 0 ;; esac; return 1; }
case "$method $path" in
    "GET /app") body='{"slug":"fake-app"}' ;;
    "GET /app/installations/"*) body="{\"id\":5678,\"account\":{\"login\":\"${SM_FAKE_LOGIN:-org}\"}}" ;;
    "GET /repos/"*/installation)
        r="${path%/installation}"; r="${r##*/}"
        if missing "$r"; then code=404; body='{"message":"Not Found"}'; else body='{"id":5678}'; fi ;;
    "POST /app/installations/5678/access_tokens")
        echo "MINT $(printf "%s" "$data" | jq -c .)" >> "$SM_API_LOG"
        for r in $(printf '%s' "$data" | jq -r '.repositories[]?'); do if missing "$r"; then code=422; fi; done
        if [ "$code" = 422 ]; then
            body='{"message":"There is at least one repository that does not exist or is not accessible to the parent installation."}'
        else
            code=201
            body="$(jq -cn --arg t "$SM_FAKE_TOKEN" --argjson d "$data" '{token: $t, expires_at: "2099-01-01T00:00:00Z", permissions: $d.permissions}')"
        fi ;;
    "GET /repos/"*)
        r="${path##*/}"
        archived=false
        case " ${SM_FAKE_ARCHIVED:-} " in *" $r "*) archived=true ;; esac
        if missing "$r"; then code=404; body='{"message":"Not Found"}'; else body="{\"archived\":$archived,\"permissions\":{\"push\":true}}"; fi ;;
    "DELETE /installation/token") echo "REVOKE" >> "$SM_API_LOG"; code=204; body='' ;;
    *) code=404; body='{"message":"unexpected request"}' ;;
esac
# Injected failure: SM_FAKE_FAIL="<METHOD> <path-glob> <code>", for the first
# SM_FAKE_FAIL_TIMES matching calls (default: all); SM_FAKE_RETRY_AFTER adds the header.
retry_after=""
if [ -n "${SM_FAKE_FAIL:-}" ]; then
    set -f
    set -- $SM_FAKE_FAIL
    set +f
    # shellcheck disable=SC2254
    case "$method $path" in
        "$1 "$2)
            n=0
            if [ -f "$SM/fail.count" ]; then n=$(cat "$SM/fail.count"); fi
            if [ -z "${SM_FAKE_FAIL_TIMES:-}" ] || [ "$n" -lt "$SM_FAKE_FAIL_TIMES" ]; then
                echo $((n + 1)) > "$SM/fail.count"
                code="$3"; body='{"message":"injected failure"}'
                retry_after="${SM_FAKE_RETRY_AFTER:-}"
            fi ;;
    esac
fi
echo "$method $path $code" >> "$SM_API_LOG.all"
if [ -n "$hdr" ]; then
    : > "$hdr"
    if [ -n "$retry_after" ]; then printf 'Retry-After: %s\r\n' "$retry_after" > "$hdr"; fi
fi
wo="${wo//%\{http_code\}/$code}"
if [ -n "$out" ]; then printf '%s' "$wo"; else printf '%s%s' "$body" "$wo"; fi
CURL_EOF
chmod +x "$SM/fakebin/curl"

REAL_EXEC_PATH="$(git --exec-path)"
for f in "$REAL_EXEC_PATH"/*; do ln -s "$f" "$SM/xp/"; done
rm -f "$SM/xp/git-remote-https"
cat > "$SM/xp/git-remote-https" <<'HTTPS_EOF'
#!/bin/sh
# Stub HTTPS transport: get credentials the way git does, log them, serve a local repo.
url="$2"
rest="${url#https://}"; rest="${rest#*@}"; host="${rest%%/*}"; path="${rest#*/}"; path="${path%.git}.git"
user="" pass=""
if [ -n "${GIT_ASKPASS:-}" ]; then
    user="$("$GIT_ASKPASS" "Username for 'https://$host': " 2>/dev/null)"
    pass="$("$GIT_ASKPASS" "Password for 'https://x-access-token@$host': " 2>/dev/null)"
fi
echo "host=$host repo=$path url=$url user=$user pass=$pass env=${GH_APP_TOKEN:+GH_APP_TOKEN}${GIT_APP_SESSION_TOKEN:+SESSION}" >> "$SM_TRANSPORT_LOG"
case "$host" in
    github.ibm.com)
        [ "$pass" = "$SM_FAKE_TOKEN" ] || { echo "fatal: Authentication failed for '$url'" >&2; exit 128; }
        root="$SM_BARE" ;;
    *) root="$SM_BARE_OTHER" ;;
esac
[ -d "$root/$path" ] || { echo "fatal: repository '$url' not found" >&2; exit 128; }
exec git remote-ext "$1" "git %s $root/$path"
HTTPS_EOF
chmod +x "$SM/xp/git-remote-https"

# Content repositories (bare) and a superproject with four submodules:
#   libs/ssh   git@github.ibm.com:org/suba.git   (suba has nested libs/deep, git@ URL)
#   libs/https https://github.ibm.com/org/subb.git
#   libs/rel   ../subc.git                        (relative to the superproject's origin)
#   libs/other https://other.example.com/org/x.git (another host: never gets the token)
sm_make_repo() { # <bare-path> <file>
    local w
    w="$SM/work/$(basename "$1" .git)"
    git init -q -b main "$w"
    echo "$2" > "$w/$2"
    git -C "$w" add "$2"
    git -C "$w" -c user.name=t -c user.email=t@example.com commit -q --no-verify -m "$2"
    git init -q --bare -b main "$1"
    # GitHub serves any reachable commit by SHA (shallow submodules need it).
    git --git-dir="$1" config uploadpack.allowReachableSHA1InWant true
    git -C "$w" push -q "$1" main 2>/dev/null
}
sm_gitlink() { # <work-dir> <path> <bare-repo>
    git -C "$1" update-index --add --cacheinfo "160000,$(git --git-dir="$3" rev-parse main),$2"
}
sm_make_repo "$SM_BARE/org/deep.git" deep.txt
sm_make_repo "$SM_BARE/org/subb.git" subb.txt
sm_make_repo "$SM_BARE/org/subc.git" subc.txt
sm_make_repo "$SM_BARE_OTHER/org/x.git" x.txt
sm_make_repo "$SM_BARE/org/suba.git" suba.txt
printf '[submodule "deep"]\n\tpath = libs/deep\n\turl = git@github.ibm.com:org/deep.git\n' > "$SM/work/suba/.gitmodules"
git -C "$SM/work/suba" add .gitmodules
sm_gitlink "$SM/work/suba" libs/deep "$SM_BARE/org/deep.git"
git -C "$SM/work/suba" -c user.name=t -c user.email=t@example.com commit -q --no-verify -m nested
git -C "$SM/work/suba" push -q "$SM_BARE/org/suba.git" main 2>/dev/null
sm_make_repo "$SM_BARE/org/super.git" super.txt
cat > "$SM/work/super/.gitmodules" <<'GM_EOF'
[submodule "ssh"]
	path = libs/ssh
	url = git@github.ibm.com:org/suba.git
[submodule "https"]
	path = libs/https
	url = https://github.ibm.com/org/subb.git
[submodule "rel"]
	path = libs/rel
	url = ../subc.git
[submodule "other"]
	path = libs/other
	url = https://other.example.com/org/x.git
GM_EOF
git -C "$SM/work/super" add .gitmodules
sm_gitlink "$SM/work/super" libs/ssh "$SM_BARE/org/suba.git"
sm_gitlink "$SM/work/super" libs/https "$SM_BARE/org/subb.git"
sm_gitlink "$SM/work/super" libs/rel "$SM_BARE/org/subc.git"
sm_gitlink "$SM/work/super" libs/other "$SM_BARE_OTHER/org/x.git"
git -C "$SM/work/super" -c user.name=t -c user.email=t@example.com commit -q --no-verify -m submodules
git -C "$SM/work/super" push -q "$SM_BARE/org/super.git" main 2>/dev/null

# git-app with the fake API, stub transport, https->ssh global rewrite, SSH trap.
sm_app() {
    HOME="$SM/home" PATH="$SM/fakebin:$PATH" GIT_EXEC_PATH="$SM/xp" \
        GIT_SSH_COMMAND="echo SSH \"\$@\" >> '$SM_SSH_LOG'; exit 1" \
        rk git-app "$@"
}
export SM
export -f sm_app
sm_reset_logs() { : > "$SM_API_LOG"; : > "$SM_TRANSPORT_LOG"; : > "$SM_SSH_LOG"; rm -f "$SM/fail.count"; }
# A plain clone of the superproject whose origin is the SSH form (relative URLs resolve against it).
sm_superproject() { # <dir>
    git clone -q "$SM_BARE/org/super.git" "$1" 2>/dev/null
    git -C "$1" remote set-url origin "git@github.ibm.com:org/super.git"
}
sm_mints() { grep -c '^MINT' "$SM_API_LOG" || true; }

# 13a. clone --recurse-submodules: clone first, then authenticated update, level by level
sm_reset_logs
test_assert "clone --recurse-submodules succeeds" sm_app --quiet clone --recurse-submodules https://github.ibm.com/org/super.git "$SM/c1"
test_assert "clone --recurse-submodules checks out git@, https, relative and other-host submodules" bash -c "
    [ -f '$SM/c1/libs/ssh/suba.txt' ] && [ -f '$SM/c1/libs/https/subb.txt' ] &&
    [ -f '$SM/c1/libs/rel/subc.txt' ] && [ -f '$SM/c1/libs/other/x.txt' ]"
test_assert "clone --recurse-submodules checks out the nested git@ submodule" [ -f "$SM/c1/libs/ssh/libs/deep/deep.txt" ]
test_assert "submodules use HTTPS, never SSH (despite global https->ssh rewrite)" bash -c "[ ! -s '$SM_SSH_LOG' ]"
test_assert "askpass answers with the token for every GH_HOST submodule" bash -c "
    n=\$(grep -c 'host=github.ibm.com' '$SM_TRANSPORT_LOG'); [ \"\$n\" -ge 5 ] &&
    ! grep 'host=github.ibm.com' '$SM_TRANSPORT_LOG' | grep -v 'pass=$SM_FAKE_TOKEN'"
test_assert "other-host submodule never receives the token (askpass or env)" bash -c "
    grep 'host=other.example.com' '$SM_TRANSPORT_LOG' | grep -q 'pass= env=\$' &&
    ! grep 'host=other.example.com' '$SM_TRANSPORT_LOG' | grep -q '$SM_FAKE_TOKEN'"
test_assert "ONE token for all first-level submodule repos, one more for the nested level" bash -c "
    grep '^MINT' '$SM_API_LOG' | sed -n 2p | sed 's/^MINT //' | jq -e '(.repositories | sort) == [\"suba\",\"subb\",\"subc\"]' >/dev/null &&
    grep '^MINT' '$SM_API_LOG' | sed -n 3p | sed 's/^MINT //' | jq -e '.repositories == [\"deep\"]' >/dev/null &&
    [ \"\$(grep -c '^MINT' '$SM_API_LOG')\" -eq 3 ]"
test_assert "every minted token is revoked" bash -c "[ \"\$(grep -c '^REVOKE' '$SM_API_LOG')\" -eq 3 ]"
test_assert "no rewritten URL or token is stored in any git config" bash -c "
    [ \"\$(git -C '$SM/c1' config --get submodule.ssh.url)\" = 'git@github.ibm.com:org/suba.git' ] &&
    ! grep -rqE 'x-access-token|$SM_FAKE_TOKEN|insteadOf' '$SM/c1/.git/config' '$SM/c1/.git/modules' '$SM/c1/.gitmodules'"

# 13b. submodule update --init in an existing superproject (git@ origin, relative URL)
sm_superproject "$SM/s1"
sm_reset_logs
test_assert "submodule update --init (git@, https, relative, other host)" bash -c "cd '$SM/s1' && sm_app --quiet submodule update --init"
test_assert "submodule update --init checked out all four, not the nested one" bash -c "
    [ -f '$SM/s1/libs/ssh/suba.txt' ] && [ -f '$SM/s1/libs/https/subb.txt' ] &&
    [ -f '$SM/s1/libs/rel/subc.txt' ] && [ -f '$SM/s1/libs/other/x.txt' ] && [ ! -e '$SM/s1/libs/ssh/libs/deep/deep.txt' ]"
test_assert "relative URL resolved against the git@ origin to org/subc over HTTPS" bash -c "
    grep -q 'host=github.ibm.com repo=org/subc.git url=https://github.ibm.com/org/subc.git' '$SM_TRANSPORT_LOG' && [ ! -s '$SM_SSH_LOG' ]"
test_assert "submodule update mints exactly one token" bash -c "[ \"\$(grep -c '^MINT' '$SM_API_LOG')\" -eq 1 ]"
test_assert "submodule update --init records the .gitmodules URL only (as git does)" bash -c "
    [ \"\$(git -C '$SM/s1' config --get submodule.ssh.url)\" = 'git@github.ibm.com:org/suba.git' ] &&
    [ \"\$(git -C '$SM/s1/libs/ssh' remote get-url origin)\" = 'https://github.ibm.com/org/suba.git' ] &&
    ! grep -qE 'x-access-token|$SM_FAKE_TOKEN' '$SM/s1/.git/config'"

# 13c. already cloned submodule whose origin embeds an old token: git-app fetches it itself
git -C "$SM/s1/libs/https" remote set-url origin "https://x-access-token:OLD_TOKEN@github.ibm.com/org/subb.git"
echo more > "$SM/work/subb/more.txt"
git -C "$SM/work/subb" add more.txt
git -C "$SM/work/subb" -c user.name=t -c user.email=t@example.com commit -q --no-verify -m more
git -C "$SM/work/subb" push -q "$SM_BARE/org/subb.git" main 2>/dev/null
sm_reset_logs
test_assert "submodule update --remote <path> fetches with the App token, not the stored one" bash -c "
    cd '$SM/s1' && sm_app --quiet submodule update --remote libs/https &&
    [ -f '$SM/s1/libs/https/more.txt' ] &&
    grep -q 'url=https://github.ibm.com/org/subb.git user=x-access-token pass=$SM_FAKE_TOKEN' '$SM_TRANSPORT_LOG' &&
    ! grep -q OLD_TOKEN '$SM_TRANSPORT_LOG' &&
    [ \"\$(grep '^MINT' '$SM_API_LOG' | sed 's/^MINT //' | jq -c .repositories)\" = '[\"subb\"]' ]"

# 13c2. inside an --all-repos session the session token is reused (no new mint)
sm_superproject "$SM/s6"
sm_reset_logs
test_assert "submodule update inside a session reuses the session token" bash -c "
    cd '$SM/s6' && sm_app --quiet session --all-repos -- rk git-app --quiet submodule update --init &&
    [ -f '$SM/s6/libs/rel/subc.txt' ] && [ \"\$(grep -c '^MINT' '$SM_API_LOG')\" -eq 1 ] &&
    [ \"\$(grep '^MINT' '$SM_API_LOG' | sed 's/^MINT //' | jq -c '.repositories // \"all\"')\" = '\"all\"' ] &&
    [ \"\$(grep -c '^REVOKE' '$SM_API_LOG')\" -eq 1 ]"

# 13d. pathspecs relative to the current directory
sm_superproject "$SM/s2"
test_assert "submodule update --init ./https from a subdirectory updates only that one" bash -c "
    mkdir -p '$SM/s2/libs' && cd '$SM/s2/libs' && sm_app --quiet submodule update --init ./https &&
    [ -f '$SM/s2/libs/https/subb.txt' ] && [ ! -e '$SM/s2/libs/ssh/suba.txt' ]"
test_assert "submodule update with an unknown path fails with exit 2" bash -c "
    cd '$SM/s2' && sm_app submodule update --init no/such/path 2>/dev/null; [ \$? -eq 2 ]"

# 13e. a submodule repository missing from the installation is reported by name
sm_superproject "$SM/s3"
test_assert "missing submodule repository is named in the error (exit 3)" bash -c "
    cd '$SM/s3' && SM_FAKE_MISSING=subc sm_app submodule update --init 2>'$SM/missing.err'; rc=\$?
    [ \$rc -eq 3 ] && grep -q 'org/subc (submodule libs/rel) is not accessible' '$SM/missing.err' && [ ! -e '$SM/s3/libs/https/subb.txt' ]"

# 13f. --dry-run: repositories and exact command, no network, nothing written
sm_superproject "$SM/s4"
sm_reset_logs
test_assert "submodule --dry-run lists the repos and the exact git command" bash -c "
    cd '$SM/s4' && sm_app --dry-run submodule update --init --recursive 2>'$SM/dry.err' &&
    grep -q 'Would mint ONE token (contents: read) for 3 repositories of org on https://github.ibm.com: subb, subc, suba' '$SM/dry.err' &&
    grep -q 'submodule.ssh.url=https://github.ibm.com/org/suba.git' '$SM/dry.err' &&
    grep -q 'submodule.rel.url=https://github.ibm.com/org/subc.git' '$SM/dry.err' &&
    grep -q 'Would run without the App token: git -C .* submodule update --init -- libs/other' '$SM/dry.err'"
test_assert "submodule --dry-run makes no API or transport calls and writes no config" bash -c "
    [ ! -s '$SM_API_LOG' ] && [ ! -s '$SM_TRANSPORT_LOG' ] && ! git -C '$SM/s4' config --get-regexp '^submodule\\.' >/dev/null"
test_assert "clone --recurse-submodules --dry-run describes the submodule step" bash -c "
    rk git-app --dry-run clone --recurse-submodules https://github.ibm.com/org/super.git 2>&1 | grep -q 'git-app submodule update --init --recursive' &&
    ! rk git-app --dry-run clone --recurse-submodules https://github.ibm.com/org/super.git 2>&1 | grep -q 'clone .*--recurse-submodules'"

# 13g. submodules of different owners cannot share one token
sm_superproject "$SM/s5"
git -C "$SM/s5" config --file .gitmodules submodule.https.url https://github.ibm.com/other-org/subb.git
test_assert "submodules of different owners fail with a clear message" bash -c "
    cd '$SM/s5' && rk git-app --dry-run submodule update --init 2>&1 | grep -q 'belong to different owners'"

# 13h. local submodule subcommands are plain git (no configuration, no token)
test_assert "submodule status passes through without git-app configuration" bash -c "
    cd '$SM/s1' && env -u GH_APP_ID -u GH_HOST -u GH_APP_PRIVATE_KEY rk git-app submodule status | grep -q 'libs/https'"
test_assert "submodule sync passes through" bash -c "cd '$SM/s1' && env -u GH_APP_ID rk git-app submodule --quiet sync"

# 14. git config pass-through via git-app config
CFG_HOME="$TMP_TEST_DIR/cfg_home"
mkdir -p "$CFG_HOME"
test_assert "config --global sets a git option" bash -c "
    HOME='$CFG_HOME' rk git-app config --global advice.detachedHead false &&
    [ \"\$(HOME='$CFG_HOME' git config --global --get advice.detachedHead)\" = false ]"
test_assert "config --local user.name sets a repository option" bash -c "
    cd '$REPO_DIR' && rk git-app config --local user.name 'Local Name' && [ \"\$(git config --local user.name)\" = 'Local Name' ]"
test_assert "config --get reads a git option" bash -c "
    cd '$REPO_DIR' && [ \"\$(rk git-app config --get remote.origin.url)\" = 'https://github.ibm.com/org/repo.git' ]"
test_assert "config list (subcommand form) passes through" bash -c "
    cd '$REPO_DIR' && rk git-app config list --local | grep -q '^user.name=Local Name'"
test_assert "config --file with a relative path is relative to the current directory" bash -c "
    mkdir -p '$REPO_DIR/sub' && cd '$REPO_DIR/sub' && rk git-app config --file rel.cfg a.b c && [ -f '$REPO_DIR/sub/rel.cfg' ]"
test_assert "config --get of a missing key keeps git's exit code (1)" bash -c "
    cd '$REPO_DIR' && rk git-app config --get no.such.key; [ \$? -eq 1 ]"
test_assert "config refuses a URL with x-access-token" bash -c "
    cd '$REPO_DIR' && rk git-app config remote.origin.url 'https://x-access-token:abc@github.ibm.com/org/repo.git' 2>'$TMP_TEST_DIR/cfg.err'; [ \$? -eq 2 ] &&
    grep -q \"Refusing to store a credential in git config ('remote.origin.url')\" '$TMP_TEST_DIR/cfg.err' && ! grep -q abc '$TMP_TEST_DIR/cfg.err' &&
    [ \"\$(git config --get remote.origin.url)\" = 'https://github.ibm.com/org/repo.git' ]"
test_assert "config refuses user:secret@ in a value (set subcommand)" bash -c "
    cd '$REPO_DIR' && rk git-app config set remote.x.url 'https://bob:s3cret@example.com/r.git' 2>/dev/null; [ \$? -eq 2 ]"
test_assert "config allows normal values and unset with a credential pattern (not refused)" bash -c "
    cd '$REPO_DIR' && rk git-app config remote.y.url 'https://bob@example.com/r.git' &&
    { rk git-app config --unset remote.y.url 'x-access-token' 2>/dev/null; [ \$? -ne 2 ]; }"
test_assert "config --dry-run does not write" bash -c "
    HOME='$CFG_HOME' rk git-app --dry-run config --global dry.run yes 2>/dev/null && ! HOME='$CFG_HOME' git config --global --get dry.run"
printf '[work]\nGH_HOST=https://github.work.example.com\n' >> "$CFG_BASE/rk-cli-utils/git-app.conf"
test_assert "config (no args) still shows git-app configuration" bash -c "XDG_CONFIG_HOME='$CFG_BASE' rk git-app config | grep -q '^Profile: '"
test_assert "config profiles still lists git-app profiles" bash -c "XDG_CONFIG_HOME='$CFG_BASE' rk git-app config profiles | grep -qx work"
test_assert "config init still refuses to overwrite (exit 2)" bash -c "XDG_CONFIG_HOME='$CFG_BASE' rk git-app config init 2>/dev/null; [ \$? -eq 2 ]"

# 15. Pass-through runs in the current directory; identity only when needed
mkdir -p "$REPO_DIR/src"
echo original > "$REPO_DIR/src/f.txt"
git -C "$REPO_DIR" add src/f.txt
git -C "$REPO_DIR" -c user.name=t -c user.email=t@example.com commit -q --no-verify -m src
echo changed > "$REPO_DIR/src/f.txt"
test_assert "pass-through resolves ./paths from the current subdirectory" bash -c "
    cd '$REPO_DIR/src' && rk git-app checkout -- ./f.txt && [ \"\$(cat f.txt)\" = original ]"
git -C "$REPO_DIR" config --local --unset-all user.name || true
git -C "$REPO_DIR" config --local --unset-all user.email || true
test_assert "pass-through status does not write the commit identity" bash -c "
    cd '$REPO_DIR' && GIT_USER_NAME=Bot GIT_USER_EMAIL=bot@ibm.com rk git-app status >/dev/null && ! git config --local --get user.name"
test_assert "pass-through tag -a sets the commit identity" bash -c "
    cd '$REPO_DIR' && GIT_USER_NAME=Bot GIT_USER_EMAIL=bot@ibm.com rk git-app tag -a v9 -m annotated && [ \"\$(git config --local --get user.name)\" = Bot ]"

# 16. Every setting also falls back to git config (git-app.<key>, profiles as
#     [git-app "<name>"], identity also from user.name/user.email)
GC_HOME="$TMP_TEST_DIR/gc_home"
mkdir -p "$GC_HOME"
gc() { HOME="$GC_HOME" XDG_CONFIG_HOME="$GC_HOME/.config" env -u GH_APP_ID -u GH_APP_INSTALLATION_ID -u GH_HOST -u GH_APP_PRIVATE_KEY "$@"; }
export GC_HOME
export -f gc
mkdir -p "$TMP_TEST_DIR/pem_home" "$TMP_TEST_DIR/empty_home"
HOME="$GC_HOME" git config --global git-app.gh-app-id 4321
HOME="$GC_HOME" git config --global git-app.gh-app-installation-id 5678
HOME="$GC_HOME" git config --global git-app.gh-host https://github.ibm.com
HOME="$GC_HOME" git config --global git-app.gh-app-private-key "$KEY_FILE"
HOME="$GC_HOME" git config --global git-app.work.gh-host https://github.work.example.com
test_assert "all required settings can come from git config" bash -c "
    gc rk git-app --dry-run check https://github.ibm.com/org/repo.git"
test_assert "config show names the git config source" bash -c "
    gc rk git-app config show | grep '^GH_APP_ID' | grep -q '4321 .*git config git-app.gh-app-id'"
test_assert "git config profile [git-app \"work\"] is found and applied" bash -c "
    gc rk git-app --profile work config show | grep '^GH_HOST' | grep -q 'github.work.example.com.*git config git-app.work.gh-host'"
test_assert "git-app config profiles lists git config profiles" bash -c "gc rk git-app config profiles | grep -qx work"
test_assert "environment wins over git config" bash -c "
    gc GH_APP_ID=9999 rk git-app config show | grep '^GH_APP_ID' | grep -q '9999 .*environment'"
mkdir -p "$GC_HOME/.config/rk-cli-utils"
printf 'GH_APP_ID=7777\n' > "$GC_HOME/.config/rk-cli-utils/git-app.conf"
chmod 600 "$GC_HOME/.config/rk-cli-utils/git-app.conf"
test_assert "git-app config file wins over git config" bash -c "
    gc rk git-app config show | grep '^GH_APP_ID' | grep -q '7777 '"
rm -f "$GC_HOME/.config/rk-cli-utils/git-app.conf"
test_assert "missing in every place fails with exit 2 and names both places" bash -c "
    HOME='$TMP_TEST_DIR/empty_home' env -u GH_APP_ID -u GH_HOST -u GH_APP_PRIVATE_KEY rk git-app --dry-run check https://github.ibm.com/org/repo.git 2>'$TMP_TEST_DIR/miss.err'; [ \$? -eq 2 ] &&
    grep -q 'Missing required configuration: GH_APP_ID GH_APP_PRIVATE_KEY GH_HOST' '$TMP_TEST_DIR/miss.err' && grep -q 'git config (git-app.<key>' '$TMP_TEST_DIR/miss.err'"
test_assert "a PEM key in git config is refused" bash -c "
    HOME='$TMP_TEST_DIR/pem_home' git config --global git-app.gh-app-private-key \"\$(cat '$KEY_FILE')\" &&
    HOME='$TMP_TEST_DIR/pem_home' env -u GH_APP_PRIVATE_KEY rk git-app --dry-run check https://github.ibm.com/org/repo.git 2>&1 | grep -q 'contains a private key'"
ID_REPO="$TMP_TEST_DIR/id_repo"
git init -q "$ID_REPO"
echo x > "$ID_REPO/x.txt"
git -C "$ID_REPO" add x.txt
test_assert "commit uses git config user.name/user.email when GIT_USER_* are unset" bash -c "
    cd '$ID_REPO' && HOME='$GC_HOME' git config --global user.name 'Global Bot' && HOME='$GC_HOME' git config --global user.email global-bot@example.com &&
    HOME='$GC_HOME' rk git-app commit 'from git identity' && [ \"\$(git log -1 --format=%an)\" = 'Global Bot' ] && ! git config --local --get user.name"
test_assert "git-app.git-user-name wins over user.name and is written to the repository" bash -c "
    cd '$ID_REPO' && HOME='$GC_HOME' git config --global git-app.git-user-name 'App Bot' && HOME='$GC_HOME' git config --global git-app.git-user-email app-bot@example.com &&
    git commit -q --allow-empty --no-verify -m tmp -c user.name=x -c user.email=x@example.com 2>/dev/null; HOME='$GC_HOME' rk git-app commit --allow-empty -m 'from git-app identity' && [ \"\$(git log -1 --format=%an)\" = 'App Bot' ] && [ \"\$(git config --local --get user.name)\" = 'App Bot' ]"
test_assert "commit still fails when no place has an identity" bash -c "
    cd '$ID_REPO' && git config --local --unset user.name; git config --local --unset user.email; HOME='$TMP_TEST_DIR/empty_home' rk git-app commit --allow-empty -m none 2>/dev/null; [ \$? -eq 2 ]"

# 17. GIT_APP_LOG_LEVEL also quiets commands that run before configuration loads
test_assert "GIT_APP_LOG_LEVEL=warn hides INFO on pass-through commands" bash -c "
    cd '$REPO_DIR' && out=\$(GIT_USER_NAME=Bot GIT_USER_EMAIL=bot@ibm.com GIT_APP_LOG_LEVEL=warn rk git-app tag -a v10 -m quiet 2>&1) && [ -z \"\$out\" ]"
test_assert "GIT_APP_LOG_LEVEL=warn hides INFO on network actions" bash -c "
    out=\$(GIT_APP_LOG_LEVEL=warn rk git-app --dry-run check https://github.ibm.com/org/repo.git 2>&1) && ! printf '%s' \"\$out\" | grep -q INFO"

# ======================================================================
# 18. Security guarantees
# ======================================================================
export KEY_FILE ROOT_DIR
SEC="$TMP_TEST_DIR/sec"
mkdir -p "$SEC" "$SEC/norepo"
export SEC

# 18a. The token never shows up in logs, a log file or a shell trace
sm_reset_logs
test_assert "real clone --verbose: the token never appears on stderr" bash -c '
    sm_app --verbose clone https://github.ibm.com/org/subb.git "$SEC/c-verbose" 2>"$SEC/verbose.err" &&
    grep -q "Installation token revoked" "$SEC/verbose.err" && ! grep -q "$SM_FAKE_TOKEN" "$SEC/verbose.err"'
test_assert "GIT_APP_LOG_FILE is written with mode 600 and without the token" bash -c '
    GIT_APP_LOG_FILE="$SEC/app.log" sm_app --verbose clone https://github.ibm.com/org/subb.git "$SEC/c-logfile" 2>/dev/null &&
    [ -s "$SEC/app.log" ] && [ "$(stat -f %Lp "$SEC/app.log" 2>/dev/null || stat -c %a "$SEC/app.log")" = 600 ] &&
    ! grep -q "$SM_FAKE_TOKEN" "$SEC/app.log"'
t_redaction() (
    # shellcheck source=/dev/null
    source "$SCRIPT_DIR/git.sh"
    _GHA_TOKEN="$SM_FAKE_TOKEN"
    out="$(_gha_log warn "a $SM_FAKE_TOKEN b ghp_abcdefghijklmnopqrstuvwxyz c eyJhbGciOiJSUzI1NiJ9.eyJpc3MiOiIxIn0.c2ln" 2>&1)"
    [ "$(grep -o 'REDACTED' <<< "$out" | wc -l | tr -d ' ')" -eq 3 ] && ! grep -qE 'ghs_|ghp_|eyJ' <<< "$out"
)
test_assert "log redaction masks the token, gh*_ tokens and JWTs" t_redaction
test_assert "bash -x does not leak the token (git-app switches xtrace off)" bash -c '
    HOME="$SM/home" PATH="$SM/fakebin:$PATH" GIT_EXEC_PATH="$SM/xp" \
        bash -x "$ROOT_DIR/bin/rk" git-app clone https://github.ibm.com/org/subb.git "$SEC/c-xtrace" >"$SEC/xtrace.err" 2>&1
    [ -d "$SEC/c-xtrace/.git" ] && grep -q "set +x" "$SEC/xtrace.err" && ! grep -q "$SM_FAKE_TOKEN" "$SEC/xtrace.err"'

# 18b. The askpass helper answers only for GH_HOST
t_askpass() (
    # shellcheck source=/dev/null
    source "$SCRIPT_DIR/git.sh"
    _GHA_TMP_DIR="$(mktemp -d)"
    _gha_write_askpass
    export GH_APP_HOST=github.ibm.com GH_APP_TOKEN=tok123
    rc=0
    [ "$("$_GHA_ASKPASS" "Username for 'https://github.ibm.com': ")" = x-access-token ] || rc=1
    [ "$("$_GHA_ASKPASS" "Password for 'https://x-access-token@GitHub.IBM.com': ")" = tok123 ] || rc=1
    if "$_GHA_ASKPASS" "Password for 'https://x-access-token@github.ibm.com.evil.com': " >/dev/null; then rc=1; fi
    if "$_GHA_ASKPASS" "Password for 'https://evil.example.com': " >/dev/null; then rc=1; fi
    if "$_GHA_ASKPASS" "Passphrase for 'https://github.ibm.com': " >/dev/null; then rc=1; fi
    [ "$(stat -f %Lp "$_GHA_ASKPASS" 2>/dev/null || stat -c %a "$_GHA_ASKPASS")" = 700 ] || rc=1
    rm -rf "$_GHA_TMP_DIR"
    exit "$rc"
)
test_assert "askpass answers only for GH_HOST (any case), never for look-alike or other hosts" t_askpass

# 18c. Options that could redirect the token or run programs are refused
t_denied() {
    local rc=0
    rk git-app --dry-run "$@" >/dev/null 2>"$SEC/deny.err" || rc=$?
    [ "$rc" -eq 2 ]
}
t_denied_msg() { t_denied "$@" && grep -q "not allowed" "$SEC/deny.err"; }
t_push_denied() ( cd "$REPO_DIR" && GIT_USER_NAME=Bot GIT_USER_EMAIL=bot@ibm.com t_denied_msg push "$@" origin feature-test )
U=https://github.ibm.com/org/repo.git
test_assert "push --receive-pack=<prog> is refused" t_push_denied --receive-pack=/bin/evil
test_assert "push --exec <prog> is refused" t_push_denied --exec /bin/evil
test_assert "clone -u<prog> (attached short option) is refused" t_denied_msg clone -u/bin/evil "$U"
test_assert "clone --upload <prog> (abbreviation of --upload-pack) is refused" t_denied_msg clone --upload /bin/evil "$U"
test_assert "fetch --upload-pack=<prog> is refused" bash -c 'cd "$1" && rk git-app --dry-run fetch --upload-pack=/bin/evil origin 2>/dev/null; [ $? -eq 2 ]' _ "$REPO_DIR"
test_assert "pull --repo=<url> is refused" bash -c 'cd "$1" && rk git-app --dry-run pull --repo=https://evil.example.com/x.git origin 2>/dev/null; [ $? -eq 2 ]' _ "$REPO_DIR"
test_assert "clone -c credential.helper=... is refused" t_denied_msg clone -c credential.helper=evil "$U"
test_assert "clone -ccore.sshCommand=... (attached) is refused" t_denied_msg clone -ccore.sshCommand=evil "$U"
test_assert "clone --config=url.<x>.insteadOf=... is refused" t_denied_msg clone --config=url.https://evil.example.com/.insteadOf=https://github.ibm.com/ "$U"
test_assert "clone --conf <url rule> (abbreviation) is refused" t_denied clone --conf url.x.insteadOf=y "$U"
test_assert "clone -c user.name=... (harmless key) is allowed" rk git-app --dry-run clone -c user.name=x "$U"

# 18d. git-app config files are validated before use
t_cfgfile() { # <mode> <content> -> runs "config show" with that file as the user config
    local d="$SEC/xdg-$RANDOM"
    mkdir -p "$d/rk-cli-utils"
    printf '%b' "$2" > "$d/rk-cli-utils/git-app.conf"
    chmod "$1" "$d/rk-cli-utils/git-app.conf"
    XDG_CONFIG_HOME="$d" rk git-app config show >"$SEC/cfg.out" 2>"$SEC/cfg.err"
}
t_cfg_rc() { local want="$1" rc=0; shift; t_cfgfile "$@" || rc=$?; [ "$rc" -eq "$want" ]; }
export -f t_cfgfile t_cfg_rc
test_assert "a group-writable config file is refused (exit 2)" bash -c '
    t_cfg_rc 2 664 "GH_APP_ID=1\n" && grep -q "writable by group/others" "$SEC/cfg.err"'
test_assert "a token key in a config file is refused (exit 2)" bash -c '
    t_cfg_rc 2 600 "GH_APP_TOKEN=abc\n" && grep -q "secret key" "$SEC/cfg.err"'
test_assert "an invalid config line is refused (exit 2)" bash -c '
    t_cfg_rc 2 600 "this is not valid\n" && grep -q "invalid line" "$SEC/cfg.err"'
test_assert "an unknown config key is ignored with a warning" bash -c '
    t_cfg_rc 0 600 "FOO_BAR=1\n" && grep -q "ignoring unknown key" "$SEC/cfg.err"'
test_assert "export prefix and quotes in config files are parsed" bash -c '
    env -u GH_APP_ID bash -c "t_cfg_rc 0 600 \"export GH_APP_ID=\\\"4242\\\"\n\"" && grep -q "^GH_APP_ID *4242 " "$SEC/cfg.out"'
test_assert "an unknown --profile is an error (exit 2)" bash -c 'rk git-app --profile nope config show >/dev/null 2>&1; [ $? -eq 2 ]'
test_assert "GIT_APP_RETRIES out of range is an error (exit 2)" bash -c 'GIT_APP_RETRIES=99 rk git-app config show >/dev/null 2>&1; [ $? -eq 2 ]'
test_assert "an invalid GIT_APP_LOG_LEVEL is an error (exit 2)" bash -c 'GIT_APP_LOG_LEVEL=loud rk git-app config show >/dev/null 2>&1; [ $? -eq 2 ]'

# 18e. Private key protection
cp "$KEY_FILE" "$SEC/open.pem"
chmod 644 "$SEC/open.pem"
openssl genrsa -aes256 -passout pass:secret -out "$SEC/enc.pem" 2048 2>/dev/null
chmod 600 "$SEC/enc.pem"
t_key_rc() { local want="$1" rc=0; shift; env "$@" rk git-app --dry-run check "$U" >/dev/null 2>"$SEC/key.err" || rc=$?; [ "$rc" -eq "$want" ]; }
export U
export -f t_key_rc
test_assert "a private key readable by others is refused (exit 2)" bash -c 't_key_rc 2 GH_APP_PRIVATE_KEY="$SEC/open.pem" && grep -q "too open" "$SEC/key.err"'
test_assert "GIT_APP_INSECURE_KEY_PERMS=1 allows it with a warning" bash -c 't_key_rc 0 GH_APP_PRIVATE_KEY="$SEC/open.pem" GIT_APP_INSECURE_KEY_PERMS=1 && grep -q "too open" "$SEC/key.err"'
test_assert "a passphrase-protected key is refused (exit 2)" bash -c 't_key_rc 2 GH_APP_PRIVATE_KEY="$SEC/enc.pem" && grep -q "not a valid unencrypted PEM key" "$SEC/key.err"'
test_assert "a missing key file is refused (exit 2)" bash -c 't_key_rc 2 GH_APP_PRIVATE_KEY="$SEC/none.pem" && grep -q "not found" "$SEC/key.err"'

# 18f. Host, API and repository URL validation
test_assert "GH_HOST must be https (exit 2)" bash -c 't_key_rc 2 GH_HOST=http://github.ibm.com'
test_assert "GH_HOST must not have a path (exit 2)" bash -c 't_key_rc 2 GH_HOST=https://github.ibm.com/path'
test_assert "GH_API_URL on another host is refused (exit 2)" bash -c 't_key_rc 2 GH_API_URL=https://evil.example.com/api/v3 && grep -q "does not match GH_HOST" "$SEC/key.err"'
test_assert "GH_API_URL with credentials is refused (exit 2)" bash -c 't_key_rc 2 GH_API_URL=https://u:p@github.ibm.com/api/v3'
test_assert "GH_API_URL without an /api path is refused (exit 2)" bash -c 't_key_rc 2 GH_API_URL=https://github.ibm.com/notapi'
test_assert "github.com only accepts api.github.com (exit 2)" bash -c 't_key_rc 2 GH_HOST=https://github.com GH_API_URL=https://evil.example.com'
test_assert "a repository on another host is refused (exit 2)" t_denied clone https://other.example.com/org/r.git
test_assert "an SSH repository on another host is refused (exit 2)" t_denied clone git@other.example.com:org/r.git
test_assert "an http:// repository URL is refused (exit 2)" t_denied clone http://github.ibm.com/org/r.git
test_assert "a URL without owner/repo is refused (exit 2)" t_denied clone https://github.ibm.com/justone
export -f t_denied t_denied_msg

# ======================================================================
# 19. Core actions for real (fake API + stub HTTPS transport)
# ======================================================================
CORE="$TMP_TEST_DIR/core"
mkdir -p "$CORE"
export CORE
sm_mint_field() { grep '^MINT' "$SM_API_LOG" | sed -n "${1}p" | sed 's/^MINT //' | jq -c "$2"; }
sm_count() { grep -c "^$1" "$SM_API_LOG" || true; }
export -f sm_mint_field sm_count
sm_commit() { echo "$2" > "$1/$2"; git -C "$1" add "$2"; git -C "$1" -c user.name=t -c user.email=t@example.com commit -q --no-verify -m "$2"; }
export -f sm_commit

sm_reset_logs
test_assert "clone: read token scoped to the repo, used via askpass, then revoked" bash -c '
    sm_app --quiet clone https://github.ibm.com/org/subb.git "$CORE/c" && [ -f "$CORE/c/subb.txt" ] &&
    [ "$(sm_mint_field 1 .repositories)" = "[\"subb\"]" ] && [ "$(sm_mint_field 1 .permissions.contents)" = "\"read\"" ] &&
    grep -q "pass=$SM_FAKE_TOKEN" "$SM_TRANSPORT_LOG" && [ "$(sm_count REVOKE)" -eq 1 ]'
sm_app --quiet clone https://github.ibm.com/org/subb.git "$CORE/c2" 2>/dev/null
sm_commit "$CORE/c" pushed1.txt
sm_reset_logs
test_assert "push: write token, commit reaches the remote, token revoked" bash -c '
    cd "$CORE/c" && GIT_USER_NAME=Bot GIT_USER_EMAIL=bot@ibm.com sm_app --quiet push origin main &&
    [ "$(git --git-dir="$SM_BARE/org/subb.git" rev-parse main)" = "$(git rev-parse HEAD)" ] &&
    [ "$(sm_mint_field 1 .permissions.contents)" = "\"write\"" ] && [ "$(sm_count REVOKE)" -eq 1 ]'
test_assert "push writes GIT_USER_NAME into the repository config" bash -c '[ "$(git -C "$CORE/c" config --local user.name)" = Bot ]'
test_assert "fetch: remote-tracking branch updated" bash -c '
    cd "$CORE/c2" && sm_app --quiet fetch origin && [ "$(git rev-parse origin/main)" = "$(git -C "$CORE/c" rev-parse HEAD)" ]'
test_assert "pull: working tree fast-forwarded" bash -c '
    cd "$CORE/c2" && git reset -q --hard HEAD~1 && sm_app --quiet pull origin main && [ -f pushed1.txt ]'
sm_commit "$CORE/c" pushed2.txt
test_assert "push with no refspec pushes the current branch" bash -c '
    cd "$CORE/c" && GIT_USER_NAME=Bot GIT_USER_EMAIL=bot@ibm.com sm_app --quiet push &&
    [ "$(git --git-dir="$SM_BARE/org/subb.git" rev-parse main)" = "$(git rev-parse HEAD)" ]'
test_assert "push --delete without a branch is refused (exit 2)" bash -c '
    cd "$CORE/c" && GIT_USER_NAME=Bot GIT_USER_EMAIL=bot@ibm.com rk git-app --dry-run push --delete origin 2>/dev/null; [ $? -eq 2 ]'
sm_commit "$CORE/c" pushed3.txt
test_assert "push to an archived repository is refused (exit 3), nothing pushed" bash -c '
    cd "$CORE/c" && before="$(git --git-dir="$SM_BARE/org/subb.git" rev-parse main)"
    GIT_USER_NAME=Bot GIT_USER_EMAIL=bot@ibm.com SM_FAKE_ARCHIVED=subb sm_app push origin main 2>"$CORE/arch.err"; rc=$?
    [ $rc -eq 3 ] && grep -q "archived" "$CORE/arch.err" && [ "$(git --git-dir="$SM_BARE/org/subb.git" rev-parse main)" = "$before" ]'
git -C "$CORE/c2" remote add other https://other.example.com/org/x.git
git -C "$CORE/c2" remote add gh2 git@github.ibm.com:org/subc.git
sm_reset_logs
test_assert "fetch --all: remotes on GH_HOST fetched over HTTPS, other hosts never contacted" bash -c '
    cd "$CORE/c2" && sm_app fetch --all 2>"$CORE/all.err" &&
    grep -q "Skipping remote .other." "$CORE/all.err" && ! grep -q "other.example.com" "$SM_TRANSPORT_LOG" &&
    grep -q "repo=org/subc.git" "$SM_TRANSPORT_LOG" && [ ! -s "$SM_SSH_LOG" ] && git rev-parse -q --verify gh2/main >/dev/null &&
    [ "$(sm_mint_field 1 .repositories)" = "null" ]'
test_assert "fetch --all --dry-run prints the real command (--multiple <GH_HOST remotes>)" bash -c '
    cd "$CORE/c2" && out="$(rk git-app --dry-run fetch --all --prune 2>&1)" &&
    printf "%s" "$out" | grep -q "Would run: git -c credential.helper= -C .* fetch --prune --multiple gh2 origin\$" &&
    printf "%s" "$out" | grep -q "Skipping remote .other." && ! printf "%s" "$out" | grep -q "fetch --all"'
test_assert "fetch --all with no remote on GH_HOST fails (exit 2), also in a dry run" bash -c '
    d="$CORE/only-other"; git init -q "$d" && git -C "$d" remote add other https://other.example.com/org/x.git &&
    cd "$d" && rk git-app --dry-run fetch --all 2>"$CORE/noremote.err"; rc=$?
    [ $rc -eq 2 ] && grep -q "No remotes on https://github.ibm.com to fetch from" "$CORE/noremote.err"'
test_assert "ls-remote lists the remote refs" bash -c 'sm_app --quiet ls-remote https://github.ibm.com/org/subb.git | grep -q "refs/heads/main"'
sm_reset_logs
test_assert "token prints only the token and does not revoke it" bash -c '
    out="$(sm_app --quiet token --repo https://github.ibm.com/org/subb.git)" && [ "$out" = "$SM_FAKE_TOKEN" ] &&
    [ "$(sm_count REVOKE)" -eq 0 ] && [ "$(sm_mint_field 1 .repositories)" = "[\"subb\"]" ]'
sm_reset_logs
test_assert "token --all-repos --write --pull-requests requests exactly those permissions" bash -c '
    sm_app --quiet token --all-repos --write --pull-requests >/dev/null &&
    [ "$(sm_mint_field 1 .repositories)" = "null" ] &&
    [ "$(sm_mint_field 1 ".permissions | to_entries | sort_by(.key) | from_entries")" = "{\"contents\":\"write\",\"pull_requests\":\"write\"}" ]'
sm_reset_logs
test_assert "revoke revokes the token from GH_APP_TOKEN" bash -c 'GH_APP_TOKEN="$SM_FAKE_TOKEN" sm_app --quiet revoke && [ "$(sm_count REVOKE)" -eq 1 ]'
test_assert "revoke reads the token from stdin" bash -c 'printf "%s\n" "$SM_FAKE_TOKEN" | sm_app --quiet revoke && [ "$(sm_count REVOKE)" -eq 2 ]'
test_assert "revoke rejects a malformed token (exit 2)" bash -c 'GH_APP_TOKEN="bad token;rm" sm_app revoke 2>/dev/null; [ $? -eq 2 ]'
sm_reset_logs
test_assert "check validates App, installation and repository, then revokes" bash -c '
    sm_app check https://github.ibm.com/org/subb.git 2>"$CORE/check.err" && grep -q "All checks passed" "$CORE/check.err" &&
    grep -q "Repository access verified: org/subb" "$CORE/check.err" && [ "$(sm_count REVOKE)" -eq 1 ]'
sm_reset_logs
test_assert "session exports the session variables to the command and revokes after" bash -c '
    out="$(sm_app --quiet session --repo https://github.ibm.com/org/subb.git -- sh -c '\''printf "%s|%s|%s|%s" "$GIT_APP_SESSION_REPO" "$GIT_APP_SESSION_PERM" "$GIT_APP_SESSION_HOST" "${GIT_APP_SESSION_TOKEN:+set}"'\'')" &&
    [ "$out" = "org/subb|read|https://github.ibm.com|set" ] && [ "$(sm_count REVOKE)" -eq 1 ]'
test_assert "session returns the exit code of its command" bash -c '
    sm_app --quiet session --repo https://github.ibm.com/org/subb.git -- sh -c "exit 7"; [ $? -eq 7 ]'
test_assert "a session inside a session is refused (exit 2)" bash -c '
    sm_app --quiet session --repo https://github.ibm.com/org/subb.git -- rk git-app session --repo https://github.ibm.com/org/subb.git -- true 2>/dev/null; [ $? -eq 2 ]'
sm_reset_logs
test_assert "clone inside a session reuses the session token (one mint)" bash -c '
    sm_app --quiet session --repo https://github.ibm.com/org/subb.git -- rk git-app --quiet clone https://github.ibm.com/org/subb.git "$CORE/c-sess" &&
    [ -f "$CORE/c-sess/subb.txt" ] && [ "$(sm_count MINT)" -eq 1 ]'
sm_reset_logs
test_assert "a session for another repository is not reused (separate token)" bash -c '
    sm_app --quiet session --repo https://github.ibm.com/org/subc.git -- rk git-app --quiet clone https://github.ibm.com/org/subb.git "$CORE/c-sess2" &&
    [ "$(sm_count MINT)" -eq 2 ] && [ "$(sm_count REVOKE)" -eq 2 ]'

# 19b. GitHub API errors map to exit 3 with a hint; retries and redirects
t_api() { # <want-rc> <grep> <env...>  -> real "check" with an injected API failure
    local want="$1" pat="$2" rc=0
    shift 2
    rm -f "$SM/fail.count"
    env GIT_APP_RETRY_DELAY=0 "$@" bash -c 'sm_app check https://github.ibm.com/org/subb.git' 2>"$CORE/api.err" >/dev/null || rc=$?
    [ "$rc" -eq "$want" ] && grep -q "$pat" "$CORE/api.err"
}
export -f t_api
test_assert "HTTP 401 -> exit 3, authentication hint" t_api 3 "authentication failed (HTTP 401)" SM_FAKE_FAIL="GET /app 401"
test_assert "HTTP 403 -> exit 3, access denied" t_api 3 "access denied (HTTP 403)" SM_FAKE_FAIL="GET /app 403"
test_assert "HTTP 404 on the installation -> exit 3, not found" t_api 3 "not found (HTTP 404)" SM_FAKE_FAIL="GET /app/installations/* 404"
test_assert "HTTP 422 on the token request -> exit 3, permission hint" t_api 3 "request rejected (HTTP 422)" SM_FAKE_FAIL="POST /app/installations/*/access_tokens 422"
test_assert "HTTP 429 with retries off -> exit 3, rate limited" t_api 3 "rate limited (HTTP 429)" SM_FAKE_FAIL="GET /app 429" GIT_APP_RETRIES=0
test_assert "HTTP 503 twice is retried, then succeeds" t_api 0 "retry 2/3" SM_FAKE_FAIL="GET /app 503" SM_FAKE_FAIL_TIMES=2 GIT_APP_RETRIES=3
test_assert "HTTP 503 beyond the retries -> exit 3, server error" t_api 3 "server error (HTTP 503)" SM_FAKE_FAIL="GET /app 503" GIT_APP_RETRIES=1
test_assert "HTTP 403 with Retry-After is retried" t_api 0 "retry 1/" SM_FAKE_FAIL="GET /app 403" SM_FAKE_FAIL_TIMES=1 SM_FAKE_RETRY_AFTER=0
test_assert "HTTP 403 without Retry-After is not retried" bash -c 't_api 3 "access denied" SM_FAKE_FAIL="GET /app 403" SM_FAKE_FAIL_TIMES=1 && ! grep -q "retry" "$CORE/api.err"'
test_assert "an API redirect is rejected (exit 3)" t_api 3 "unexpected HTTP redirect" SM_FAKE_FAIL="GET /app 302"
test_assert "installation ID is resolved from the repository when unset" bash -c '
    env -u GH_APP_INSTALLATION_ID bash -c "sm_app check https://github.ibm.com/org/subb.git" 2>&1 | grep -q "Resolved installation 5678 for org/subb"'
test_assert "no installation ID and no repository is an error (exit 2)" bash -c '
    cd "$SEC/norepo" && env -u GH_APP_INSTALLATION_ID bash -c "sm_app check" 2>/dev/null; [ $? -eq 2 ]'
test_assert "an installation of another account is refused (exit 2)" bash -c '
    SM_FAKE_LOGIN=someone-else sm_app check https://github.ibm.com/org/subb.git 2>&1 | grep -q "belongs to .someone-else."'

# ======================================================================
# 20. Edge cases of submodules, config pass-through, plain pass-through
#     and the git config fallback
# ======================================================================
EDGE="$TMP_TEST_DIR/edge"
mkdir -p "$EDGE"
export EDGE

# 20a. submodule update --recursive, run directly
sm_superproject "$EDGE/r1"
sm_reset_logs
test_assert "submodule update --init --recursive checks out nested levels with one token per level" bash -c '
    cd "$EDGE/r1" && sm_app --quiet submodule update --init --recursive &&
    [ -f libs/ssh/libs/deep/deep.txt ] && [ "$(sm_count MINT)" -eq 2 ] && [ "$(sm_count REVOKE)" -eq 2 ] && [ ! -s "$SM_SSH_LOG" ]'

# 20b. clone --recurse-submodules=<pathspec> and --shallow-submodules
test_assert "clone --recurse-submodules=<path> updates only that submodule" bash -c '
    sm_app --quiet clone --recurse-submodules=libs/https https://github.ibm.com/org/super.git "$EDGE/c-ps" &&
    [ -f "$EDGE/c-ps/libs/https/subb.txt" ] && [ ! -e "$EDGE/c-ps/libs/ssh/suba.txt" ]'
test_assert "clone --shallow-submodules makes the submodule clones shallow" bash -c '
    sm_app --quiet clone --recurse-submodules --shallow-submodules https://github.ibm.com/org/super.git "$EDGE/c-shallow" &&
    [ -f "$EDGE/c-shallow/libs/https/subb.txt" ] && [ "$(git -C "$EDGE/c-shallow/libs/https" rev-parse --is-shallow-repository)" = true ]'

# 20c. --no-fetch is respected: git-app does not fetch either
sm_superproject "$EDGE/r2"
(cd "$EDGE/r2" && sm_app --quiet submodule update --init libs/https 2>/dev/null)
sm_reset_logs
test_assert "submodule update --remote --no-fetch makes no network call" bash -c '
    cd "$EDGE/r2" && sm_app --quiet submodule update --remote --no-fetch libs/https && [ ! -s "$SM_TRANSPORT_LOG" ]'

# 20d. recorded commit missing (no --remote): git-app fetches it with the token
sm_superproject "$EDGE/r3"
(cd "$EDGE/r3" && sm_app --quiet submodule update --init libs/https 2>/dev/null)
git -C "$EDGE/r3/libs/https" remote set-url origin git@github.ibm.com:org/subb.git
# A commit the submodule clone does not have yet.
sm_commit "$CORE/c" after-r3.txt
git -C "$CORE/c" push -q "$SM_BARE/org/subb.git" HEAD:main 2>/dev/null
NEW_SUBB="$(git --git-dir="$SM_BARE/org/subb.git" rev-parse main)"
git -C "$EDGE/r3" update-index --cacheinfo "160000,$NEW_SUBB,libs/https"
sm_reset_logs
test_assert "a missing recorded commit is fetched by git-app over HTTPS (submodule origin is git@)" bash -c '
    cd "$EDGE/r3" && sm_app --quiet submodule update libs/https &&
    [ "$(git -C libs/https rev-parse HEAD)" = "$1" ] && [ ! -s "$SM_SSH_LOG" ] && grep -q "pass=$SM_FAKE_TOKEN" "$SM_TRANSPORT_LOG"' _ "$NEW_SUBB"

# 20e. uninitialised submodules are skipped without --init
sm_superproject "$EDGE/r4"
sm_reset_logs
test_assert "without --init, uninitialised submodules are skipped and no token is minted" bash -c '
    cd "$EDGE/r4" && sm_app submodule update 2>"$EDGE/r4.err" && grep -q "No initialised submodules" "$EDGE/r4.err" &&
    [ ! -e libs/https/subb.txt ] && [ "$(sm_count MINT)" -eq 0 ]'

# 20f. URL selection and unusual entries (dry-run)
sm_superproject "$EDGE/r5"
git -C "$EDGE/r5" submodule init -q
git -C "$EDGE/r5" config submodule.https.url https://github.ibm.com/org/subc.git
test_assert "the URL in .git/config wins over .gitmodules" bash -c '
    cd "$EDGE/r5" && rk git-app --dry-run submodule update 2>&1 | grep -q "libs/https -> https://github.ibm.com/org/subc.git"'
sm_superproject "$EDGE/r6"
git -C "$EDGE/r6" config --file .gitmodules submodule.https.url http://github.ibm.com/org/subb.git
test_assert "an http:// submodule URL never gets the token" bash -c '
    cd "$EDGE/r6" && out="$(rk git-app --dry-run submodule update --init 2>&1)" &&
    printf "%s" "$out" | grep -q "insecure http:// URL" && printf "%s" "$out" | grep -q "Would run without the App token: .*libs/https"'
sm_superproject "$EDGE/r7"
printf '[submodule "a=b"]\n\tpath = libs/https\n\turl = https://github.ibm.com/org/subb.git\n' > "$EDGE/r7/.gitmodules"
test_assert "a submodule name with = is refused (exit 2)" bash -c '
    cd "$EDGE/r7" && rk git-app --dry-run submodule update --init libs/https 2>&1 | grep -q "contains .=. or a newline"'
sm_superproject "$EDGE/r8"
git -C "$EDGE/r8" config --file .gitmodules --remove-section submodule.https
test_assert "a gitlink without a .gitmodules entry is left to git with a warning" bash -c '
    cd "$EDGE/r8" && rk git-app --dry-run submodule update --init 2>&1 | grep -q "No .gitmodules entry for submodule path .libs/https."'
sm_superproject "$EDGE/r9"
git -C "$EDGE/r9" remote remove origin
test_assert "a relative URL with no superproject remote gets no token" bash -c '
    cd "$EDGE/r9" && rk git-app --dry-run submodule update --init 2>&1 | grep -q "Would run without the App token: .*libs/rel"'

# 20g. sessions and failures
sm_superproject "$EDGE/r10"
sm_reset_logs
test_assert "a single-repo session that does not cover the submodules mints a separate token" bash -c '
    cd "$EDGE/r10" && sm_app --quiet session --repo https://github.ibm.com/org/super.git -- rk git-app submodule update --init 2>"$EDGE/r10.err" &&
    grep -q "requesting a separate token" "$EDGE/r10.err" && [ "$(sm_count MINT)" -eq 2 ] && [ "$(sm_count REVOKE)" -eq 2 ]'
sm_superproject "$EDGE/r11"
test_assert "a failing submodule clone returns exit 1 and still revokes" bash -c '
    mv "$SM_BARE/org/subc.git" "$SM_BARE/org/subc.moved"; sm_reset_logs_inline() { : > "$SM_API_LOG"; }; sm_reset_logs_inline
    cd "$EDGE/r11" && sm_app submodule update --init libs/rel >/dev/null 2>&1; rc=$?
    mv "$SM_BARE/org/subc.moved" "$SM_BARE/org/subc.git"
    [ $rc -eq 1 ] && [ "$(sm_count REVOKE)" -eq 1 ]'
test_assert "submodule --dry-run of a local subcommand does not run it" bash -c '
    cd "$EDGE/r11" && rk git-app --dry-run submodule deinit --all 2>&1 | grep -q "would run: git submodule deinit --all"'

# 20h. git config pass-through: more credential checks
t_cfg_refused() ( cd "$REPO_DIR" && rc=0; rk git-app config "$@" 2>/dev/null || rc=$?; [ "$rc" -eq 2 ] )
test_assert "config --comment with a token is refused" t_cfg_refused --comment "x-access-token here" a.b c
test_assert "config value with a ghp_ token is refused" t_cfg_refused a.b ghp_abcdefghijklmnopqrstuvwxyz
test_assert "config --add with credentials is refused" t_cfg_refused --add remote.z.url https://u:p@example.com/r.git
test_assert "config --replace-all with credentials is refused" t_cfg_refused --replace-all remote.z.url https://x-access-token:t@example.com/r.git
test_assert "config --file <f> <key> <value> with credentials is refused" t_cfg_refused --file "$SEC/f.cfg" remote.z.url https://u:p@example.com/r.git
test_assert "a refused value is not written" bash -c '! git -C "$1" config --get remote.z.url && [ ! -e "$2" ]' _ "$REPO_DIR" "$SEC/f.cfg"

# 20i. plain pass-through: identity only where commits are created
t_needs_identity() (
    # shellcheck source=/dev/null
    source "$SCRIPT_DIR/git.sh"
    for c in "merge x" "rebase main" "cherry-pick abc" "am" "revert HEAD" "stash" "stash push" "stash -m x" "tag -a v" "tag -m x v" "tag -s v" "tag -fa v" "tag --annotate v"; do
        # shellcheck disable=SC2086
        _gha_needs_identity $c || { echo "should need identity: $c"; exit 1; }
    done
    for c in "status" "log" "checkout x" "stash list" "stash pop" "tag v" "tag -l" "tag -d v" "branch x"; do
        # shellcheck disable=SC2086
        if _gha_needs_identity $c; then echo "should not need identity: $c"; exit 1; fi
    done
)
test_assert "identity is needed exactly for commands that create commits or annotated tags" t_needs_identity
PT="$EDGE/pt"
git init -q -b main "$PT"
sm_commit "$PT" base.txt
git -C "$PT" checkout -q -b topic
sm_commit "$PT" topic.txt
git -C "$PT" checkout -q main
test_assert "pass-through merge sets the identity and the merge commit uses it" bash -c '
    cd "$1" && GIT_USER_NAME="Merge Bot" GIT_USER_EMAIL=merge@example.com rk git-app merge -q --no-ff topic -m merged 2>/dev/null &&
    [ "$(git log -1 --format=%an)" = "Merge Bot" ] && [ "$(git config --local user.name)" = "Merge Bot" ]' _ "$PT"
test_assert "pass-through reads the identity from the git-app config file" bash -c '
    d="$SEC/xdg-id"; mkdir -p "$d/rk-cli-utils"; printf "GIT_USER_NAME=File Bot\nGIT_USER_EMAIL=file@example.com\n" > "$d/rk-cli-utils/git-app.conf"; chmod 600 "$d/rk-cli-utils/git-app.conf"
    cd "$1" && XDG_CONFIG_HOME="$d" rk git-app tag -a v-file -m t 2>/dev/null && [ "$(git config --local user.name)" = "File Bot" ]' _ "$PT"
test_assert "pass-through outside a repository behaves like git (git's exit code)" bash -c '
    cd "$SEC/norepo" && rk git-app status >/dev/null 2>&1; [ $? -eq 128 ]'
test_assert "pass-through git init outside a repository works" bash -c 'cd "$SEC/norepo" && rk git-app init -q newrepo && [ -d newrepo/.git ]'

# 20j. git config fallback details
GC_REPO="$EDGE/gc_repo"
git init -q "$GC_REPO"
git -C "$GC_REPO" config --local git-app.gh-app-id 1111
test_assert "a --local git-app setting beats --global" bash -c '
    cd "$1" && gc rk git-app config show | grep "^GH_APP_ID" | grep -q "1111 .*git config git-app.gh-app-id (.git/config)"' _ "$GC_REPO"
HOME="$GC_HOME" git config --global git-app.git-app-profile work
test_assert "git-app.git-app-profile selects the profile" bash -c '
    out="$(gc rk git-app config show)" && printf "%s" "$out" | grep -q "^Profile: work" && printf "%s" "$out" | grep "^GH_HOST" | grep -q github.work.example.com'
HOME="$GC_HOME" git config --global --unset git-app.git-app-profile
test_assert "name and email are resolved separately (mixed sources)" bash -c '
    out="$(GIT_USER_NAME="Env Name" gc rk git-app config show)" &&
    printf "%s" "$out" | grep "^GIT_USER_NAME " | grep -q "environment" &&
    printf "%s" "$out" | grep "^GIT_USER_EMAIL " | grep -q "git config git-app.git-user-email"'
cp "$KEY_FILE" "$GC_HOME/k.pem"
# shellcheck disable=SC2088  # a literal "~/" is what is being tested
HOME="$GC_HOME" git config --global git-app.gh-app-private-key '~/k.pem'
# shellcheck disable=SC2088
test_assert "~/ in a git config key path expands to HOME" bash -c '
    gc rk git-app config show | grep "^GH_APP_PRIVATE_KEY" | grep -q "$GC_HOME/k.pem"'
HOME="$GC_HOME" git config --global git-app.gh-app-private-key "$KEY_FILE"
HOME="$GC_HOME" git config --global git-app.git-app-retries 7
test_assert "retries can come from git config" bash -c 'gc rk git-app config show | grep "^GIT_APP_RETRIES" | grep -q "7 .*git config"'
HOME="$GC_HOME" git config --global git-app.git-app-retries 99
test_assert "an invalid retries value from git config is an error (exit 2)" bash -c 'gc rk git-app config show >/dev/null 2>&1; [ $? -eq 2 ]'
HOME="$GC_HOME" git config --global --unset git-app.git-app-retries
HOME="$GC_HOME" git config --global git-app.git-app-log-level warn
test_assert "the log level can come from git config" bash -c '
    out="$(gc rk git-app --dry-run check https://github.ibm.com/org/repo.git 2>&1)" && ! printf "%s" "$out" | grep -q INFO'
HOME="$GC_HOME" git config --global --unset git-app.git-app-log-level

echo "=========================================="
echo "TOTAL: Passed: $PASS, Failed: $FAIL"
echo "=========================================="
[ "$FAIL" -eq 0 ]
