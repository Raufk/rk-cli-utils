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
test_assert "git-app push rejected without identity" bash -c "cd '$REPO_DIR' && env -u GIT_USER_NAME -u GIT_USER_EMAIL rk git-app --dry-run push -u origin feature-test 2>/dev/null; [ \$? -eq 2 ]"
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
test_assert "git-app with dynamic get_env in PATH" env -i PATH="$MOCK_BIN:$ROOT_DIR/bin:$ROOT_DIR/wrappers:$PATH" HOME="$TMP_TEST_DIR" SCRIPT_DIR="$ROOT_DIR/lib" rk git-app --dry-run check https://github.ibm.com/org/repo.git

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

echo "=========================================="
echo "TOTAL: Passed: $PASS, Failed: $FAIL"
echo "=========================================="
[ "$FAIL" -eq 0 ]
