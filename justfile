set shell := ["bash", "-euo", "pipefail", "-c"]
set positional-arguments

# List the recipes.
default:
    @just --list

# Install the pinned tools and validation dependencies.
install:
    mise install
    python3 -m pip install --disable-pip-version-check -r requirements-dev.txt

# Lefthook re-stages the fixes (`stage_fixed`).
# Format the given files, or the whole repository when none are given.
fmt *files:
    #!/usr/bin/env bash
    set -euo pipefail
    if (( $# )); then
        bun scripts/format.ts -- "$@"
    else
        bun scripts/format.ts
    fi

# Fail when a file needs formatting.
fmt-check:
    bun scripts/format.ts --check

# There is no JavaScript or TypeScript linter here; `core-shell` covers a
# staged script.
# Lint the given files, or the whole repository when none are given.
lint *files:
    #!/usr/bin/env bash
    set -euo pipefail
    if (( $# )); then
        exit 0
    fi
    git ls-files -z '*.sh' | xargs -0 -n1 bash -n
    shellcheck --severity=warning --external-sources $(git ls-files '*.sh')
    python3 automation/validate-yaml.py
    actionlint
    zizmor .github/workflows

# Run the portable mock suites; no Docker, network, or live server.
test:
    bash automation/run-tests.sh

# Redacted secret scan: the pull request diff in CI, full history otherwise.
secrets:
    bun scripts/secrets.ts

# Staged secret scan; gitleaks never prints a finding value.
[private]
secrets-staged:
    gitleaks git --staged --redact --no-banner

# Reject env files, private keys, kubeconfigs and files over 5 MB.
forbidden-files *files:
    #!/usr/bin/env bash
    set -euo pipefail
    bun scripts/forbidden-files.ts "$@"

# actionlint and zizmor over the given workflows, or every workflow.
workflows *files:
    #!/usr/bin/env bash
    set -euo pipefail
    if (( $# )); then
        actionlint -- "$@"
        zizmor --quiet "$@"
    else
        actionlint
        zizmor --quiet .github/workflows
    fi

# shellcheck over the given scripts; nothing to do when none are given.
shellcheck *files:
    #!/usr/bin/env bash
    set -euo pipefail
    if (( $# )); then
        shellcheck --severity=warning --external-sources -- "$@"
    fi

# Advisory Conventional Commit check (C2.4); never fails the commit.
commit-msg file:
    bun scripts/commit-msg.ts {{ quote(file) }}

# Refuse a push to a protected branch and scan the exact pushed range (C7.10).
[private]
hook-pre-push:
    bun scripts/hook.ts pre-push

# Fast subset for pre-push (C7.10), under 30 seconds.
pre-push-check: fmt-check lint

# Refresh locked dependencies when a manifest changed (post-checkout, post-merge).
deps-refresh:
    bun scripts/deps-refresh.ts mise.toml

# Owner job `owner-public-data`: this is a public repository, so the scan runs.
public-data-staged:
    bun scripts/public-data.ts --staged

# Everything CI requires.
check: fmt-check lint test

# Refuses a global or foreign core.hooksPath; migrates only `.githooks`.
# Enable the shared Lefthook hooks without changing global Git settings.
hooks:
    #!/usr/bin/env bash
    set -euo pipefail

    command -v lefthook >/dev/null || {
        printf 'lefthook is not installed; run `mise install` first.\n' >&2
        exit 1
    }

    global=$(git config --global --get core.hooksPath || true)
    if [[ -n "$global" ]]; then
        printf 'A global core.hooksPath is set (%s); lefthook install refuses it.\n' "$global" >&2
        printf 'Remove it yourself, or use `lefthook install --force` only if you really mean it.\n' >&2
        exit 1
    fi

    existing=$(git config --get core.hooksPath || true)
    case "$existing" in
        ""|.githooks) ;;
        *)
            printf 'core.hooksPath is %s; integrate it manually.\n' "$existing" >&2
            exit 1
            ;;
    esac

    if [[ "$existing" == ".githooks" ]]; then
        git config --unset-all --local core.hooksPath
    fi

    lefthook install
    # A failed remote sync only warns in 2.2.2 and still exits 0, so assert the
    # shared jobs loaded before declaring success.
    dump=$(lefthook dump)
    if ! grep -q 'name: core-' <<<"$dump" || ! grep -q 'name: owner-' <<<"$dump"; then
        printf 'The shared hook config did not load; check access to the awepeeps/.github repository.\n' >&2
        exit 1
    fi
    hookdir=$(git rev-parse --path-format=absolute --git-path hooks)
    if [[ ! -x "$hookdir/pre-commit" || ! -x "$hookdir/pre-push" ]]; then
        printf 'Lefthook did not write the pre-commit and pre-push shims.\n' >&2
        exit 1
    fi
    printf 'Shared Lefthook hooks installed; no global settings changed.\n'

# Fail when .agents/skills and .claude/skills disagree.
agent-files:
    bun scripts/agent-files.ts

# The machine's global Git hook dispatcher calls this. `lefthook install` cannot run
# there, so fetch the pinned shared hooks when missing and never run without them.
[private]
hooks-run hook *args:
    #!/usr/bin/env bash
    set -euo pipefail
    loaded() {
        local jobs
        jobs=$(mise exec -- lefthook dump </dev/null 2>/dev/null) || return 1
        [[ $jobs == *'name: core-'* && $jobs == *'name: owner-'* ]]
    }
    if ! loaded; then
        # With core.hooksPath set, this downloads the remote and refuses to write hooks.
        env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_PREFIX \
            mise exec -- lefthook install </dev/null >/dev/null 2>&1 || true
        if ! loaded; then
            printf 'hooks-run: the shared hooks did not load; check access to GitHub, or remove\n' >&2
            printf '.git/info/lefthook-remotes and retry.\n' >&2
            exit 1
        fi
    fi
    if [[ $1 != pre-push ]]; then
        exec mise exec -- lefthook run --no-auto-install "$@"
    fi
    # Lefthook skips every pre-push job when a push adds no new files (moving main back,
    # deleting it), so the push policy runs here, on the pushed refs, before Lefthook.
    refs=$(cat)
    if [[ ${ALLOW_MAIN_PUSH:-} != 1 ]]; then
        default=$(git symbolic-ref --quiet "refs/remotes/${2:-origin}/HEAD" 2>/dev/null || true)
        default=refs/heads/${default#"refs/remotes/${2:-origin}/"}
        while read -r _ oid ref _; do
            if [[ $oid =~ ^0+$ ]] && [[ $ref == refs/heads/main || $ref == refs/heads/master || $ref == "$default" ]]; then
                printf 'BLOCKED: refusing to delete %s. Set ALLOW_MAIN_PUSH=1 only for an owner-approved recovery.\n' "$ref" >&2
                exit 1
            fi
        done <<<"$refs"
    fi
    mise exec -- just hook-pre-push <<<"$refs"
    LEFTHOOK_EXCLUDE=core-policy exec mise exec -- lefthook run --no-auto-install "$@" <<<"$refs"
