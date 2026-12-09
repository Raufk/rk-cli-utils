# 🔑 git-app — Git over GitHub App Token

`git-app` enables seamless Git operations (clone, fetch, pull, push, add, commit, submodule update) authenticated with a short-lived GitHub App installation token.

Tokens are minted on demand, scoped strictly to the targeted repository, held only in memory, and revoked immediately when the command finishes.

---

## 📑 Table of Contents

- [Quick Start](#-quick-start)
- [How It Works](#-how-it-works)
- [Configuration](#-configuration)
  - [Config File (`git-app.conf`)](#config-file-git-appconf)
  - [Environment Variables](#environment-variables)
  - [Configuration Precedence](#configuration-precedence)
  - [Settings in git config](#settings-in-git-config)
  - [IBM Secure Pipelines Service (`sps init`)](#ibm-secure-pipelines-service-sps-init)
  - [Commit identity](#commit-identity)
  - [Profiles (Multi-App / Multi-Org / Multi-Host)](#profiles-multi-app--multi-org--multi-host)
- [Command Reference](#-command-reference)
  - [Core Git Actions](#core-git-actions)
  - [Submodules (`submodule`, `clone --recurse-submodules`)](#submodules-submodule-clone---recurse-submodules)
  - [Plain Git Commands & `git config` Pass-Through](#plain-git-commands--git-config-pass-through)
  - [Validation & Diagnosis (`check`)](#validation--diagnosis-check)
  - [Interactive / Batched Workflows (`session`)](#interactive--batched-workflows-session)
  - [Token Extraction (`token` & `revoke`)](#token-extraction-token--revoke)
  - [Token Permissions](#token-permissions)
  - [Configuration Inspection (`config`)](#configuration-inspection-config)
- [Features in Depth](#-features-in-depth)
  - [Git Options Pass-Through & Restrictions](#git-options-pass-through--restrictions)
  - [Dry Run Mode (`--dry-run`)](#dry-run-mode---dry-run)
  - [Automatic Retry & Rate Limits](#automatic-retry--rate-limits)
  - [Docker BuildKit Integration](#docker-buildkit-integration)
  - [Shell Completion](#shell-completion)
- [Error Handling & Exit Codes](#-error-handling--exit-codes)
- [Security Model](#-security-model)

---

## 🚀 Quick Start

### 1. Set credentials

You can configure credentials using environment variables:

```bash
export GH_APP_ID="6566"
export GH_APP_INSTALLATION_ID="47638"
export GH_APP_PRIVATE_KEY="/secure/path/github-app-private-key.pem"
export GH_HOST="https://github.example.com"
```

Or initialize a persistent config file (created with mode `0600`):

```bash
git-app config init            # opens ~/.config/rk-cli-utils/git-app.conf
git-app config                 # verifies effective settings and origins
```

### 2. Verify access

```bash
git-app check                  # validates credentials, installation and repo access
```

### 3. Run Git operations

```bash
# Clone a repository
git-app clone --depth 1 --branch main https://github.example.com/org/repo.git
cd repo

# Stage, commit, and push
git-app add .
git-app commit "Update configuration"
git-app push origin main

# Pass standard git options
git-app fetch --prune
git-app pull --rebase
git-app push --force-with-lease origin main
```

---

## ⚙️ How It Works

```
┌────────────────────────────────────────────────────────┐
│ 1. Read config & load private key (PEM mode 0600)      │
│ 2. Generate RS256 JWT in memory                        │
│ 3. Authenticate with GitHub API & validate App/install │
│ 4. Request short-lived token scoped to the target repo │
│ 5. Execute git command via GIT_ASKPASS (memory-only)   │
│ 6. Automatically revoke token on command exit          │
└────────────────────────────────────────────────────────┘
```

1. **Local Pre-Flight Checks:** Validates required keys, checks permissions on the private key file, and ensures the remote URL matches `GH_HOST`.
2. **App JWT Generation:** Signs a JSON Web Token with RS256 in memory using OpenSSL.
3. **Repository Installation Validation:** Confirms the installation exists, is active, belongs to the repository owner, and has required permissions.
4. **Token Minting:** Exchanges the JWT for a short-lived GitHub App Installation Token scoped strictly to the target repository (`read` for fetch/clone/pull, `write` for push).
5. **Secure Git Execution:** Passes credentials to Git through a dedicated temporary `GIT_ASKPASS` script in memory. The token is never exposed in process arguments (`ps`), URLs, `.git/config`, or credential helpers.
6. **Automatic Cleanup & Revocation:** Upon process exit (even on failure or signal), the token is immediately revoked via the GitHub API and temporary files are wiped.

---

## 🛠️ Configuration

### Config File (`git-app.conf`)

You can store configuration in `/etc/rk-cli-utils/git-app.conf` or `~/.config/rk-cli-utils/git-app.conf`:

```ini
# Base / default settings
GH_APP_ID=1234
GH_APP_INSTALLATION_ID=5678
GH_APP_PRIVATE_KEY=~/.ssh/my-app.pem
GH_HOST=https://github.example.com
GIT_USER_NAME="Release Bot"
GIT_USER_EMAIL="bot@example.com"
```

Config files:
- Formatted as simple `KEY=VALUE` pairs (parsed, never executed via shell).
- Must have strict permissions (cannot be group- or world-writable).
- Tokens must not be stored in config files.

### Environment Variables

| Variable | Description | Default |
| :--- | :--- | :--- |
| `GH_APP_ID` | GitHub App ID (numeric) | *(Required)* |
| `GH_APP_INSTALLATION_ID` | Installation ID (numeric). Optional for repo-scoped commands: when unset, it is resolved from the repository (`GET /repos/{owner}/{repo}/installation`). **Required** for `--all-repos` | *(Optional)* |
| `GH_APP_PRIVATE_KEY` | Path to unencrypted PEM private key file | *(Required)* |
| `GH_HOST` | Host URL (e.g. `https://github.example.com` or `https://github.com`). Also selects the proxy: `HTTPS_PROXY` if set, otherwise git's `http.<GH_HOST>.proxy` | *(Required)* |
| `GH_API_URL` | API base endpoint *(Optional)* | Auto-detected (`https://api.github.com` for `github.com`, or `$GH_HOST/api/v3` for GHES) |
| `GIT_USER_NAME` | Git author/committer name. **Required** for `commit` and `push`; falls back to git's `user.name` | *(Required for commit/push)* |
| `GIT_USER_EMAIL` | Git author/committer email. **Required** for `commit` and `push`; falls back to git's `user.email` | *(Required for commit/push)* |
| `GIT_APP_PROFILE` | Active profile name | None (uses default section) |
| `GIT_APP_CONFIG` | Path to custom config file | `~/.config/rk-cli-utils/git-app.conf` |
| `GIT_APP_RETRIES` | Max retry attempts for HTTP 429/5xx | `3` |
| `GIT_APP_RETRY_DELAY` | Base retry backoff delay in seconds | `2` |
| `GIT_APP_LOG_LEVEL` | Log verbosity: `error`, `warn`, `info`, `debug`. `warn` hides git-app's INFO lines for every command, including pass-through ones (same as `--quiet`); git's own output is not affected | `info` |
| `GIT_APP_LOG_FILE` | Append redacted logs to this file (mode `0600`) | None |
| `GIT_APP_INSECURE_KEY_PERMS` | Allow non-0600 key permissions (e.g., K8s Secret mounts) | `0` |

### Configuration Precedence

Settings are resolved in the following order (highest precedence wins):

1. **CLI Flags** (`--profile`, `--config`, `--verbose`, `--quiet`, `--dry-run`)
2. **Environment Variables** (`GH_APP_ID`, `GH_APP_PRIVATE_KEY`, etc.)
3. **Active Profile in Config File** (`[profile-name]`)
4. **Default Section in User Config** (`~/.config/rk-cli-utils/git-app.conf`)
5. **Default Section in System Config** (`/etc/rk-cli-utils/git-app.conf`)
6. **git config**, for every key the places above leave unset: `git-app.<profile>.<key>`, then `git-app.<key>`, then (identity only) `user.name` / `user.email`

A required setting that is in none of these places is an error (exit 2), and the message names the places that were checked.

### Settings in git config

Every key can also be set with `git config`, in a `git-app` section. The name is the key in lower case with `_` replaced by `-`. git's normal scopes apply (system, `--global`, `--local` in the repository):

```bash
git config --global git-app.gh-app-id 6566
git config --global git-app.gh-app-installation-id 47638
git config --global git-app.gh-app-private-key ~/.ssh/github-app-private-key.pem
git config --global git-app.gh-host https://github.example.com
git config --global git-app.git-user-name "Build Bot"        # or user.name
git config --global git-app.git-user-email build-bot@example.com

# Profile "work" (select with --profile work or git-app.git-app-profile)
git config --global git-app.work.gh-host https://github.work.example.com
```

| Key | git config name |
| :--- | :--- |
| `GH_APP_ID` | `git-app.gh-app-id` |
| `GH_APP_INSTALLATION_ID` | `git-app.gh-app-installation-id` |
| `GH_APP_PRIVATE_KEY` | `git-app.gh-app-private-key` (a path; PEM content is refused) |
| `GH_HOST` / `GH_API_URL` | `git-app.gh-host` / `git-app.gh-api-url` |
| `GIT_USER_NAME` / `GIT_USER_EMAIL` | `git-app.git-user-name` / `git-app.git-user-email`, then `user.name` / `user.email` |
| `GIT_APP_PROFILE` | `git-app.git-app-profile` |
| `GIT_APP_RETRIES`, `GIT_APP_RETRY_DELAY`, `GIT_APP_LOG_LEVEL`, `GIT_APP_LOG_FILE` | `git-app.git-app-retries`, ... |

Inside git config, git decides between its scopes as usual: the repository's `.git/config` (`--local`) beats `~/.gitconfig` (`--global`), which beats the system config. A profile key (`git-app.<profile>.<key>`) is tried before the plain `git-app.<key>` in every scope.

`git-app config` shows the source of each value (for example `git config git-app.gh-app-id (/home/me/.gitconfig)`). An identity taken from git's own `user.name` / `user.email` is not copied into the repository's `.git/config`, because git uses it anyway; one from `GIT_USER_*` or `git-app.git-user-*` is written there before commits, as before.

### IBM Secure Pipelines Service (`sps init`)

In SPS pipelines the settings are stored as pipeline secrets/properties. `git-app sps init` prints `export` lines that read them with `get_secret` (or `get_env` as a fallback); evaluate them once, before the first git-app command:

```bash
eval "$(git-app sps init)"
git-app clone https://github.example.com/org/repo.git
```

| Variable | Secret / property name |
| :--- | :--- |
| `GH_APP_ID` | `git-app-id` |
| `GH_APP_INSTALLATION_ID` | `git-app-installation-id` |
| `GH_HOST` | `git-host` |
| `GIT_USER_NAME` / `GIT_USER_EMAIL` | `git-user-name` / `git-user-email` |
| `GH_APP_PRIVATE_KEY` | `git-app-private-key` (or `git-cert`), PEM content |

git-app does not call `get_secret` / `get_env` itself; without the `eval` the settings are not used.

### Commit identity

`GIT_USER_NAME` and `GIT_USER_EMAIL` are each resolved on their own, first match wins:

1. Environment variable (`GIT_USER_NAME` / `GIT_USER_EMAIL`)
2. git-app config files: the active `[profile]`, then the default section
3. git config `git-app.<profile>.git-user-name` / `git-app.<profile>.git-user-email` (when a profile is active)
4. git config `git-app.git-user-name` / `git-app.git-user-email`
5. git config `user.name` / `user.email`

Because the two are resolved separately, they can come from different places (for example the name from the environment and the email from `~/.gitconfig`). `git-app config` shows where each one came from.

An identity from steps 1 to 4 is written to the repository's `.git/config` before commits and pushes, so git uses it. One from step 5 is not written, because git already uses `user.name` / `user.email` itself.

Since any `user.name` / `user.email` that git can see now counts, a commit or push on a shared machine can be attributed to that machine's global git identity. To pin the identity for git-app, set `GIT_USER_NAME` / `GIT_USER_EMAIL` or `git-app.git-user-*`.

### Profiles (Multi-App / Multi-Org / Multi-Host)

You can manage multiple environments or organizations in a single configuration file:

```ini
# Global defaults
GH_APP_PRIVATE_KEY=~/.ssh/default-app.pem
GIT_APP_PROFILE=work

[work]
GH_HOST=https://github.work.example.com
GH_APP_ID=1234
GH_APP_INSTALLATION_ID=5678

[oss]
GH_HOST=https://github.com
# GH_API_URL is auto-detected as https://api.github.com
GH_APP_ID=4321
GH_APP_INSTALLATION_ID=8765
GH_APP_PRIVATE_KEY=~/.ssh/oss-app.pem
```

Switch profiles via `--profile` or `GIT_APP_PROFILE`:

```bash
git-app --profile oss clone https://github.com/my-org/my-project.git
git-app --profile work fetch --prune
```

Inspect profiles:

```bash
git-app config profiles        # list all available profiles
git-app --profile oss config   # inspect effective config for 'oss'
```

---

## 📖 Command Reference

### Core Git Actions

- **`git-app clone [options] <url> [dir]`**
  Clones a repository using a read-scoped token. Supports HTTPS (`https://.../org/repo[.git]`) and SSH (`git@...:org/repo[.git]` or `ssh://...`).
  With `--recurse-submodules[=<pathspec>]` or `--recursive`, `git-app` clones first and then runs the authenticated `submodule update --init --recursive` in the new working tree (see [Submodules](#submodules-submodule-clone---recurse-submodules)). `--shallow-submodules` becomes `--depth 1`, `--remote-submodules` becomes `--remote`, and `-j/--jobs` is passed on.
  ```bash
  git-app clone --depth 1 --branch v2.0 https://github.example.com/org/repo.git
  git-app clone git@github.example.com:org/repo.git
  git-app clone --recurse-submodules https://github.example.com/org/repo.git
  ```

- **`git-app fetch [options] [remote] [refspec]`**
  Fetches updates using a read-scoped token.
  `--all` fetches only remotes whose host matches `GH_HOST`; other remotes are skipped with a warning.
  ```bash
  git-app fetch --prune --tags origin
  git-app fetch --all
  ```

- **`git-app pull [options] [remote] [branch]`**
  Pulls and integrates changes from remote.
  ```bash
  git-app pull --rebase origin main
  ```

- **`git-app push [options] [remote] [branch]`**
  Pushes local changes using a write-scoped token. Verifies the repository is not archived.
  ```bash
  git-app push origin main
  git-app push --force-with-lease origin feature-1
  ```

- **`git-app add <pathspec...>`**
  Stages changes with local git.
  ```bash
  git-app add src/ docs/
  ```

- **`git-app commit [options] <message>`**
  Commits staged changes. A commit identity is required so every commit is attributed to a known identity: `GIT_USER_NAME` and `GIT_USER_EMAIL` from the environment or the git-app config files, otherwise `git-app.git-user-name`/`git-app.git-user-email` or `user.name`/`user.email` from git config (see [Commit identity](#commit-identity)). The command fails with exit code 2 if no place has a name or an email. `push` has the same requirement.
  ```bash
  git-app commit "Release version 1.2.0"
  ```

### Submodules (`submodule`, `clone --recurse-submodules`)

```bash
git-app submodule update --init                  # all submodules
git-app submodule update --init --recursive      # nested submodules too
git-app submodule update --remote libs/core      # one submodule, remote-tracking branch
git-app --dry-run submodule update --init        # show repositories and commands only
```

`git-app submodule update [options] [--] [<path>...]` clones and fetches submodules with the App token. Plain `git submodule update` cannot do this: it fails with `could not read Username for 'https://...'` on hosts that have HTTPS only and no stored credentials.

- **Which submodules:** the paths you pass, relative to the current directory as in git. Without paths, all initialised submodules (with `--init`, all submodules). The URL in `.git/config` (`submodule.<name>.url`) wins over `.gitmodules`. HTTPS, `git@host:` and `ssh://` URLs are supported. Relative URLs (`../repo.git`) resolve against the superproject's remote, as git does.
- **One token:** every submodule repository on `GH_HOST` goes into ONE token (`contents: read`, `repositories: [...]`). Before minting, each repository is checked against the installation, so a missing one is reported by name: `Repository org/lib (submodule libs/lib) is not accessible to the GitHub App`. The repositories of one level must have the same owner (one installation). A `git-app session --all-repos` token is reused.
- **Other hosts:** submodules on another host run in a separate plain `git submodule update` with your own git credentials. `git-app` logs a warning. The App token is not in that environment at all.
- **`--recursive`:** nested submodules are known only after the level above is checked out. `git-app` updates one level, discovers the next, and mints a token for it (revoking the previous one). It stops after 10 levels.
- **Nothing stored:** a submodule that still has to be cloned gets `-c submodule.<name>.url=<https URL>` on the parent `git submodule update`. git hands this URL to the child `git clone` on its command line, and the askpass helper answers for it. (git does not pass `url.*.insteadOf` or other `-c` settings to submodule child processes on every version, but it keeps `GIT_ASKPASS`.) A submodule that is already cloned is fetched by `git-app` itself, pinned like `git-app fetch`, before `git submodule update` runs. So stored SSH URLs or URLs with embedded tokens in the submodule are never used. `--init` records the `.gitmodules` URL in `.git/config` exactly as plain git does; `git-app` writes no rewritten URL to `.git/config` or `.gitmodules`.
- **Other subcommands** (`init`, `status`, `summary`, `foreach`, `deinit`, `absorbgitdirs`, `set-url`, `set-branch`, `sync`, `add`) are plain `git submodule`, run in the current directory with no token. `sync` only copies URLs locally and does not contact any server. `add` clones with your own credentials.

### Plain Git Commands & `git config` Pass-Through

Commands that `git-app` does not handle itself (`status`, `checkout`, `switch`, `log`, `diff`, `merge`, `rebase`, ...) run as `git <command> <args>` in the **current directory**, so relative pathspecs (`git-app checkout ./file` from `src/`) resolve as in git. They run without a token. The commit identity (`GIT_USER_NAME`/`GIT_USER_EMAIL`) is set in the repository only for commands that create commits or annotated tags: `merge`, `rebase`, `cherry-pick`, `am`, `revert`, `stash` (push/save) and `tag -a/-s/-u/-m/-F`.

`git-app config` keeps its own meaning for `config`, `config show`, `config init` and `config profiles`. Any other arguments run `git config` in the current directory with no token, so `--file` and relative paths behave as in git:

```bash
git-app config --global advice.detachedHead false
git-app config --local user.name "Build Bot"
git-app config --get remote.origin.url
git-app config list
```

Values that embed credentials are refused (exit 2): URLs with `user:secret@`, anything containing `x-access-token`, and GitHub tokens (`ghp_`, `ghs_`, ...). Tokens are never stored in configuration; `git-app` supplies them per operation. Reading and removing (`--get`, `--unset`, `list`, ...) are not checked.

### Remotes with Embedded Tokens

If a remote URL contains credentials (for example `https://x-access-token:<token>@github.example.com/org/repo.git`), `git-app` ignores the embedded credentials. It uses the cleaned URL and the App token for `fetch`, `pull`, `push`, `ls-remote`, and `clone`. The stored remote configuration is not modified.

`git-app` always talks to the repository over HTTPS, even when the remote is stored in SSH form (`git@host:org/repo.git`, `ssh://git@host/org/repo`) or a global rule rewrites HTTPS to SSH, such as:

```ini
[url "git@github.example.com:"]
    insteadOf = https://github.example.com/
```

For its own git process only, `git-app` maps the remote's stored URLs of the same repository (`url`, `pushurl`) to the clean HTTPS URL. It also adds a full-URL rule that takes precedence over host-wide `insteadOf` rewrites. These settings are passed through the environment, so stored tokens never appear in the process list. Your git configuration is left unchanged, and plain `git` commands still use it.

### Validation & Diagnosis (`check`)

Validates the full authentication chain against GitHub:
- Reads private key and validates format.
- Generates and signs App JWT.
- Verifies App identity (`/app`).
- Verifies installation status and permissions (`/app/installations/:id`).
- Checks repository accessibility if inside a git directory or given a URL.

```bash
git-app check
git-app check --repo https://github.example.com/org/repo.git
```

### Interactive / Batched Workflows (`session`)

When running multiple Git commands or scripts in sequence, `git-app session` mints **one** token, exports it to the subshell/command, and revokes it once the session exits.

```bash
# Run a batch script or build release
git-app session --write -- make release

# Open an interactive shell with active token
git-app session --write

# Session that can also comment on pull requests
git-app session --write --pull-requests -- ./release-and-comment.sh
```

`session` takes the same permission flags as `token` (see [Token Permissions](#token-permissions)).

- Nested `git-app` commands automatically detect and reuse the session token without making additional token-minting API requests.
- Validates token expiry, repository and Contents level (read/write) before reuse; automatically requests a fresh token if they do not match.
- Revokes token upon session completion.

### Token Extraction (`token` & `revoke`)

For external tooling (e.g., Docker BuildKit secrets, Go build / private dependency downloading, CI jobs) where a token string is directly required:

```bash
# Mint a token with access to ALL repositories in the GitHub App installation
TOKEN=$(git-app token --all-repos)

# Mint a token strictly scoped to a single repository (Least Privilege)
TOKEN=$(git-app token --repo https://github.example.com/org/repo.git)

# Mint a token with write permissions
TOKEN=$(git-app token --write --all-repos)

# Add permissions beyond Contents (each is granted as write; the App must have them)
TOKEN=$(git-app token --repo https://github.example.com/org/repo.git --pull-requests)   # PR comments and reviews
TOKEN=$(git-app token --repo https://github.example.com/org/repo.git --issues)           # issue comments

# Flags combine: push access plus PR comments
TOKEN=$(git-app token --write --all-repos --pull-requests)

# Revoke early when finished
printf '%s' "$TOKEN" | git-app revoke
```

### Token Permissions

`token` and `session` request only the permissions you ask for. Each flag adds one permission, and they can be combined in any order:

| Flag | Permission on the token | Typical use |
|---|---|---|
| *(none)* | Contents: read | Clone, fetch, private Go/npm module downloads |
| `--write` | Contents: write | Push, create branches and tags |
| `--pull-requests` | Pull requests: write (includes read) | PR comments, reviews, listing PR files |
| `--issues` | Issues: write (includes read) | Issue comments and edits |

`--write` only raises Contents; it does not grant Pull requests or Issues. `--pull-requests` and `--issues` do not raise Contents above read.

The GitHub App must already hold every permission you request (App settings → *Permissions & events*), and an org owner must accept permission changes on the installation. Otherwise GitHub rejects the token request with HTTP 422, and `git-app` exits with code `3`. After minting, `git-app` also verifies that each requested permission was granted and fails if one is missing.

Calling the GitHub API with a token that lacks a permission returns HTTP 403 `Resource not accessible by integration`.

The extra permission flags apply to `token` and `session` only. `clone`, `fetch`, `pull`, `push` and `ls-remote` mint Contents-only tokens, unless they run inside a `session` and reuse its token.

### Configuration Inspection (`config`)

```bash
git-app config                 # show effective configuration with sources
git-app config init            # create/edit ~/.config/rk-cli-utils/git-app.conf
git-app config profiles        # list all profiles in the config file
```

Any other `git-app config ...` arguments are `git config`; see [Plain Git Commands & `git config` Pass-Through](#plain-git-commands--git-config-pass-through).

---

## 🔍 Features in Depth

### Git Options Pass-Through & Restrictions

All standard git flags (such as `--depth`, `--branch`, `--tags`, `--prune`, `--rebase`, `--force-with-lease`, `-u`, `-o`) are passed through directly to the underlying `git` binary.

**Security Restrictions:** Options that could leak tokens or invoke arbitrary external binaries are explicitly rejected:
- Flag `--repo` inside standard git commands
- Flags `--upload-pack`, `--receive-pack`, `--exec`
- `clone -c` configurations targeting credential helpers, URL rewrites, or hook scripts

`submodule update` options (`--init`, `--remote`, `--no-fetch`, `--depth`, `--jobs`, `--filter`, `--reference`, `--checkout`/`--merge`/`--rebase`, `--force`, ...) are passed to `git submodule update`. `--recursive` is handled by `git-app` level by level. `clone --recurse-submodules`/`--recursive` are not passed to `git clone`; the authenticated submodule update runs after the clone instead.

`git-app config <git config args>` and other plain git commands are passed through unchanged and get no token. `git config` values containing credentials are refused.

### Dry Run Mode (`--dry-run`)

`--dry-run` validates all local configuration and signs the JWT, but performs **no** network calls and mints **no** tokens. It prints the exact Git command that would be executed.

```bash
git-app --dry-run push origin main
```

For `add` and `commit`, it invokes `git add --dry-run` and `git commit --dry-run`.

For `submodule update`, it lists the submodule repositories it would mint ONE token for, with their HTTPS URLs, and prints the exact `git submodule` commands (`init`, the authenticated update with its `-c submodule.<name>.url=...` overrides, and the plain update for other hosts). Nested levels are listed only when they are already checked out. `git-app --dry-run config ...` prints the `git config` command without running it.

### Automatic Retry & Rate Limits

API calls to GitHub handle transient errors with exponential back-off and jitter:
- **Retried:** HTTP 429 (Rate Limit) and HTTP 5xx (Server Errors).
- **Rate-limit Header:** Honored automatically when `Retry-After` is present (including secondary rate limits).
- **Non-retried:** 401 Unauthorized, 403 Forbidden, 404 Not Found, 422 Unprocessable Entity.

Tune retry behavior via `GIT_APP_RETRIES` (default `3`) and `GIT_APP_RETRY_DELAY` (default `2s`, capped at `60s`).

### Docker BuildKit & Go Build Integration

Pass tokens into Docker builds securely without leaking credentials in image layers. Use `--all-repos` to enable downloading multiple private dependencies across your organization:

```bash
# Mint token for all repos in the GitHub App installation
TOKEN=$(git-app token --all-repos) || exit 1

# Build using BuildKit secret
DOCKER_BUILDKIT=1 docker build \
  --secret id=gh_token,env=TOKEN \
  -t my-app:latest .

# Revoke token immediately after build
printf '%s' "$TOKEN" | git-app revoke
```

In your `Dockerfile` (e.g., Go multi-stage build):

```dockerfile
# syntax=docker/dockerfile:1.4
FROM golang:1.22-alpine AS builder
RUN apk add --no-cache git ca-certificates
WORKDIR /app

ENV GOPRIVATE=github.com/my-org/*

COPY go.mod go.sum ./
RUN --mount=type=secret,id=gh_token \
    GH_TOKEN=$(cat /run/secrets/gh_token) && \
    git config --global url."https://x-access-token:${GH_TOKEN}@github.com/".insteadOf "https://github.com/" && \
    go mod download

COPY . .
RUN CGO_ENABLED=0 go build -o /app/server ./cmd/server

FROM alpine:latest
COPY --from=builder /app/server /usr/local/bin/server
CMD ["/usr/local/bin/server"]
```

### Shell Completion

Shell completion for Bash and Zsh is included. It provides autocompletion for commands, options, profiles, remotes, and branch names.

- **Bash:** `source completions/git-app.bash` (or installed system-wide in `/etc/bash_completion.d/`)
- **Zsh:** Add `completions/` to your `fpath` in `~/.zshrc`:
  ```zsh
  fpath=(/path/to/rk-cli-utils/completions $fpath)
  autoload -Uz compinit && compinit
  ```

---

## 🚦 Error Handling & Exit Codes

`git-app` outputs clear error diagnostics pointing directly to the root cause and remediation:

| Exit Code | Classification | Common Causes & Remediation |
| :---: | :--- | :--- |
| `0` | **Success** | Operation completed successfully. |
| `1` | **General Error** | Git command execution failed (e.g. merge conflict, rejected non-fast-forward push). |
| `2` | **Usage / Config Error** | Missing required parameters (`GH_APP_ID`, `GH_APP_PRIVATE_KEY`), invalid private key permissions, insecure flags. |
| `3` | **Network / API Error** | 401 (Invalid App ID or expired JWT / clock skew)<br>403 (Installation suspended / blocked)<br>404 (Repo not installed or wrong installation ID)<br>422 (Insufficient App permissions for action)<br>Network/DNS/TLS timeout. |

---

## 🔒 Security Model

1. **Least Privilege Tokens:** Tokens are minted per-repository with minimal scope (`contents: read` or `contents: write`).
2. **Ephemeral Lifetime:** Tokens are revoked immediately after the command completes or on shell exit.
3. **In-Memory Credential Flow:** Tokens and JWTs never touch disk, environment variable dumps, or shell command lines. Git receives credentials through a secure in-memory `GIT_ASKPASS` descriptor.
4. **Key File Protection:** Private key files are enforced to have `0600` permissions.
5. **Log Redaction:** All tokens are automatically stripped/redacted from `stderr` and log files, even in `--verbose` or `--debug` modes.
6. **Remote URL Validation:** Enforces HTTPS remotes matching `GH_HOST` to prevent accidental credential dispatch to unintended hosts.
7. **Submodules:** submodule repositories on `GH_HOST` share ONE read token per level, scoped to exactly those repositories and revoked afterwards. Submodules on other hosts run in a separate git process with no token in its environment, and the askpass helper refuses every host except `GH_HOST`. Clean HTTPS URLs reach submodule clones via `-c submodule.<name>.url` on the parent command (URLs only, no credentials); nothing is written to `.git/config` or `.gitmodules` beyond what `--init` records in plain git.
8. **No Credentials in Git Config:** `git-app config` refuses to store values with embedded credentials (`user:secret@`, `x-access-token`, `gh*_` tokens), and `git-app` never writes tokens to any configuration.
9. **Strict API Origin & Redirect Protection:** `GH_API_URL` is strictly validated against `GH_HOST` (must match enterprise host or `api.github.com`), embedded credentials in URLs are blocked, and HTTP redirects are rejected to prevent credential exfiltration.
