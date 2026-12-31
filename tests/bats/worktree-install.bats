#!/usr/bin/env bats
#
# Integration tests for stubs/bin/worktree-install's option handling, the
# config file it writes, git hook registration and agent block edge cases.
# Sail detection, the compose project base and the agent file selection
# have their own worktree-install-*.bats files.

setup() {
    STUBS_DIR="$(cd "$BATS_TEST_DIRNAME/../../stubs" && pwd)"

    PROJECT_DIR="$BATS_TEST_TMPDIR/Bob's App"
    mkdir -p "$PROJECT_DIR"
    git -C "$PROJECT_DIR" init -q
    # A Laravel project, unless a test removes it.
    touch "$PROJECT_DIR/artisan"

    # Same git --version shim as worktree-install-compose.bats, overridable
    # per test via FAKE_GIT_VERSION.
    REAL_GIT="$(command -v git)"
    FAKE_BIN="$BATS_TEST_TMPDIR/fakebin"
    mkdir -p "$FAKE_BIN"
    cat > "$FAKE_BIN/git" <<SCRIPT
#!/usr/bin/env bash
if [[ "\$1" == "--version" ]]; then
    echo "\${FAKE_GIT_VERSION:-git version 2.54.0}"
else
    exec "$REAL_GIT" "\$@"
fi
SCRIPT
    chmod +x "$FAKE_BIN/git"

    # Install must never need PHP on the host.
    PHP_LOG="$BATS_TEST_TMPDIR/php.log"
    cat > "$FAKE_BIN/php" <<SCRIPT
#!/usr/bin/env bash
echo "php \$*" >> "$PHP_LOG"
exit 1
SCRIPT
    chmod +x "$FAKE_BIN/php"
    export PATH="$FAKE_BIN:$PATH"
    unset LARAVEL_SAIL
}

run_install() {
    bash "$STUBS_DIR/bin/worktree-install" \
        --project-dir="$PROJECT_DIR" --stubs-dir="$STUBS_DIR" "$@"
}

config_file() {
    cat "$PROJECT_DIR/.worktree-isolation.env"
}

common_settings() {
    cat <<'ENV'

# Testing env file copied into each worktree, and its fallback
# WORKTREE_TESTING_ENV_FILE=.env.testing
# WORKTREE_TESTING_ENV_EXAMPLE=.env.testing.example

# Per-worktree development database (MySQL/MariaDB)
WORKTREE_DEV_DB_PER_WORKTREE=true
# WORKTREE_DEV_DB_MIGRATE_COMMAND=php artisan migrate --no-interaction
# WORKTREE_DEV_DB_SEED_COMMAND=php artisan db:seed --no-interaction

# Setup removes worktrees in the background whose branch is merged into
# origin's default branch (or WORKTREE_PRUNE_BRANCH), or that have had no git
# activity for WORKTREE_PRUNE_AFTER days (0: never). Branches are kept.
# WORKTREE_PRUNE_AFTER=7
# WORKTREE_PRUNE_BRANCH=
# WORKTREE_PRUNE_ON_SETUP=true

# Untracked files copied into each worktree, space-separated, e.g. "auth.json"
# WORKTREE_COPY_FILES=

# Command run at the end of setup, e.g. npm run build for tests that need assets
# WORKTREE_POST_SETUP_COMMAND=

# Setup runs the JavaScript install and the command above in the background;
# tests and JavaScript commands run through vendor/bin/worktree wait for them.
# WORKTREE_JS_IN_BACKGROUND=true

# Setup starts from copies of vendor/ and node_modules in the main checkout
# WORKTREE_COPY_DEPENDENCIES=true

# Let vendor/bin/worktree <command> run in the main checkout too (e.g. for git hooks)
# WORKTREE_MAIN_CHECKOUT_PASSTHROUGH=false
ENV
}

@test "installs through vendor/bin/worktree without calling php" {
    cd "$PROJECT_DIR"
    run bash "$STUBS_DIR/bin/worktree" install
    [ "$status" -eq 0 ]
    [ ! -e "$PHP_LOG" ]
    [ -f "$PROJECT_DIR/.worktree-isolation.env" ]
    run git -C "$PROJECT_DIR" config --local hook.worktree-setup.command
    [ "$output" = "bash '$STUBS_DIR/githooks/post-checkout-worktree-setup.sh'" ]
}

@test "prints usage for --help" {
    run run_install --help
    [ "$status" -eq 0 ]
    [[ "${lines[0]}" == "Usage: vendor/bin/worktree install [OPTIONS]" ]]
    [[ "$output" == *"--agents[=FILES]"* ]]
    [ ! -f "$PROJECT_DIR/.worktree-isolation.env" ]
}

@test "rejects an invalid runtime" {
    run run_install --runtime=podman
    [ "$status" -eq 1 ]
    [[ "$output" == *"Invalid runtime 'podman'. Use: native, docker-compose, docker-image"* ]]
}

@test "rejects unknown options" {
    run run_install --runtme=native
    [ "$status" -eq 1 ]
    [[ "$output" == *"Unknown option '--runtme=native'"* ]]
    [ ! -f "$PROJECT_DIR/.worktree-isolation.env" ]
}

@test "rejects an option missing its value" {
    run run_install --runtime
    [ "$status" -eq 1 ]
    [[ "$output" == *"--runtime requires a value"* ]]
}

@test "requires git 2.31 or newer" {
    FAKE_GIT_VERSION="git version 2.9.5" run run_install
    [ "$status" -eq 1 ]
    [[ "$output" == *"Git 2.31+ is required. You have: git version 2.9.5."* ]]
    [ ! -f "$PROJECT_DIR/.worktree-isolation.env" ]

    FAKE_GIT_VERSION="git version 3.0.1" run run_install
    [ "$status" -eq 0 ]
    [[ "$output" == *"Git version: 3.0.1 (OK)"* ]]
}

hook_file() {
    echo "$PROJECT_DIR/.git/hooks/post-checkout"
}

@test "before git 2.54, installs a post-checkout hook file that keeps the project's own" {
    mkdir -p "$PROJECT_DIR/.git/hooks"
    printf '#!/usr/bin/env bash\necho "own hook $*" >> "%s/own.log"\n' "$BATS_TEST_TMPDIR" > "$(hook_file)"
    chmod +x "$(hook_file)"

    FAKE_GIT_VERSION="git version 2.39.2" run run_install
    [ "$status" -eq 0 ]
    [[ "$output" == *"Moved: your post-checkout hook to post-checkout.local"* ]]
    run git -C "$PROJECT_DIR" config --local hook.worktree-setup.command
    [ "$status" -ne 0 ]
    grep -qF "bash '$STUBS_DIR/githooks/post-checkout-worktree-setup.sh' \"\$@\"" "$(hook_file)"

    # Re-running doesn't move our own hook over the project's.
    FAKE_GIT_VERSION="git version 2.39.2" run run_install --force
    [ "$status" -eq 0 ]
    grep -q "own hook" "$(hook_file).local"

    # Both run; a file checkout (flag 0) makes ours a no-op.
    run "$(hook_file)" a b 0
    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/own.log")" = "own hook a b 0" ]
}

@test "after a git upgrade, replaces the hook file with the config-based hook" {
    mkdir -p "$PROJECT_DIR/.git/hooks"
    echo "own" > "$(hook_file)"
    FAKE_GIT_VERSION="git version 2.39.2" run run_install
    [ "$status" -eq 0 ]

    run run_install
    [ "$status" -eq 0 ]
    [[ "$output" == *"Removed: the post-checkout hook file"* ]]
    [ "$(cat "$(hook_file)")" = own ]
    [ ! -e "$(hook_file).local" ]
    run git -C "$PROJECT_DIR" config --local hook.worktree-setup.command
    [ "$status" -eq 0 ]
}

@test "before git 2.54, prints the hook line when core.hooksPath is set" {
    git -C "$PROJECT_DIR" config core.hooksPath .husky

    FAKE_GIT_VERSION="git version 2.39.2" run run_install
    [ "$status" -eq 0 ]
    [[ "$output" == *"core.hooksPath is set"*"bash '$STUBS_DIR/githooks/post-checkout-worktree-setup.sh' \"\$@\""* ]]
    [ ! -e "$(hook_file)" ]
    [ ! -e "$PROJECT_DIR/.husky/post-checkout" ]
}

@test "without artisan, defaults to the project's test runner and no migrate or seed command" {
    rm "$PROJECT_DIR/artisan"

    run run_install
    [ "$status" -eq 0 ]
    grep -qx "WORKTREE_TEST_COMMAND=php vendor/bin/phpunit" "$PROJECT_DIR/.worktree-isolation.env"
    grep -qx "WORKTREE_DEV_DB_MIGRATE_COMMAND=" "$PROJECT_DIR/.worktree-isolation.env"
    grep -qx "WORKTREE_DEV_DB_SEED_COMMAND=" "$PROJECT_DIR/.worktree-isolation.env"

    mkdir -p "$PROJECT_DIR/vendor/bin" && touch "$PROJECT_DIR/vendor/bin/pest"
    run run_install --force
    grep -qx "WORKTREE_TEST_COMMAND=php vendor/bin/pest" "$PROJECT_DIR/.worktree-isolation.env"
}

@test "with a compose file and no PHP on the host, defaults to the docker-compose runtime" {
    rm "$FAKE_BIN/php"
    nophp="$BATS_TEST_TMPDIR/nophp"
    mkdir -p "$nophp"
    for tool in bash git env sed grep cat dirname basename id tr cut mktemp awk readlink pwd head mkdir uname printf od mv; do
        [[ ! -e "$(command -v "$tool")" ]] || ln -sf "$(command -v "$tool")" "$nophp/$tool"
    done
    ln -sf "$FAKE_BIN/git" "$nophp/git"
    touch "$PROJECT_DIR/compose.yaml"

    PATH="$nophp" run run_install
    [ "$status" -eq 0 ]
    [[ "$output" == *"no PHP on the host: using the docker-compose runtime (service: app"* ]]
    grep -qx "WORKTREE_RUNTIME=docker-compose" "$PROJECT_DIR/.worktree-isolation.env"
}

@test "writes the config to the main checkout when run in a worktree" {
    git -C "$PROJECT_DIR" -c user.email=t@example.com -c user.name=T commit -q --allow-empty -m init
    git -C "$PROJECT_DIR" worktree add -q -b wt "$BATS_TEST_TMPDIR/wt"
    cd "$BATS_TEST_TMPDIR/wt"

    run bash "$STUBS_DIR/bin/worktree-install" --stubs-dir="$STUBS_DIR"
    [ "$status" -eq 0 ]
    [ -f "$PROJECT_DIR/.worktree-isolation.env" ]
    [ ! -e "$BATS_TEST_TMPDIR/wt/.worktree-isolation.env" ]
}

@test "only suggests brew for upgrading git on macOS" {
    printf '#!/usr/bin/env bash\necho "${FAKE_UNAME:-Linux}"\n' > "$FAKE_BIN/uname"
    chmod +x "$FAKE_BIN/uname"

    FAKE_GIT_VERSION="git version 2.9.5" run run_install
    [[ "$output" == *"git-scm.com"* && "$output" != *"brew"* ]]

    FAKE_UNAME=Darwin FAKE_GIT_VERSION="git version 2.9.5" run run_install
    [[ "$output" == *"brew upgrade git"* ]]
}

@test "writes the native config" {
    run run_install
    [ "$status" -eq 0 ]
    [ "$(config_file)" = "$(cat <<'ENV'
# Worktree Isolation Configuration
# These values are used by vendor/bin/worktree setup and vendor/bin/worktree test

# Runtime driver: native | docker-compose | docker-image
WORKTREE_RUNTIME=native

# Test command (default: php artisan test)
# WORKTREE_TEST_COMMAND=php artisan test
ENV
common_settings)" ]
    [ "$(tail -c 1 "$PROJECT_DIR/.worktree-isolation.env")" = "" ]
}

@test "writes the docker-compose config, taking option values as separate arguments" {
    run run_install --runtime docker-compose --compose-service web --test-command "php vendor/bin/phpunit --colors"
    [ "$status" -eq 0 ]
    [ "$(config_file)" = "$(cat <<'ENV'
# Worktree Isolation Configuration
# These values are used by vendor/bin/worktree setup and vendor/bin/worktree test

# Runtime driver: native | docker-compose | docker-image
WORKTREE_RUNTIME=docker-compose

# Test command (default: php artisan test)
WORKTREE_TEST_COMMAND=php vendor/bin/phpunit --colors

# docker-compose runtime settings
WORKTREE_COMPOSE_SERVICE=web
# Compose files (empty: COMPOSE_FILE in .env, else compose.yaml or docker-compose.yml)
# WORKTREE_COMPOSE_FILE=
WORKTREE_COMPOSE_PROJECT_BASE=bob-s-app
ENV
common_settings)" ]
}

@test "writes the docker-image config and tips for missing settings" {
    run run_install --runtime=docker-image
    [ "$status" -eq 0 ]
    [[ "$output" == *"Tip: Set WORKTREE_DOCKER_IMAGE"* ]]
    [[ "$output" == *"Tip: Set WORKTREE_DOCKER_NETWORK"* ]]

    run run_install --runtime=docker-image --docker-image=app-img --docker-network=app-net --force
    [ "$status" -eq 0 ]
    [[ "$output" != *"Tip:"* ]]
    [ "$(config_file)" = "$(cat <<'ENV'
# Worktree Isolation Configuration
# These values are used by vendor/bin/worktree setup and vendor/bin/worktree test

# Runtime driver: native | docker-compose | docker-image
WORKTREE_RUNTIME=docker-image

# Test command (default: php artisan test)
# WORKTREE_TEST_COMMAND=php artisan test

# docker-image runtime settings
WORKTREE_DOCKER_IMAGE=app-img
WORKTREE_DOCKER_NETWORK=app-net
# WORKTREE_DOCKER_WORKDIR=/var/www/html
# Compose service whose environment containers get (empty: the one using the image)
# WORKTREE_DOCKER_SERVICE=
# More KEY=value pairs passed to every container, e.g. "PHPSTAN_MAX_PROCESSES=4"
# WORKTREE_DOCKER_ENV=
ENV
common_settings)" ]
}

@test "keeps an existing config unless --force is passed" {
    echo "WORKTREE_RUNTIME=custom" > "$PROJECT_DIR/.worktree-isolation.env"

    run run_install
    [ "$status" -eq 0 ]
    [[ "$output" == *"Skipping: .worktree-isolation.env (already exists)"* ]]
    [ "$(config_file)" = "WORKTREE_RUNTIME=custom" ]

    run run_install --force
    [ "$status" -eq 0 ]
    [[ "$output" == *"Created: .worktree-isolation.env"* ]]
    grep -q '^WORKTREE_RUNTIME=native$' "$PROJECT_DIR/.worktree-isolation.env"
}

@test "quotes the hook path like escapeshellarg" {
    STUBS_COPY="$BATS_TEST_TMPDIR/it's stubs"
    cp -R "$STUBS_DIR" "$STUBS_COPY"

    run bash "$STUBS_DIR/bin/worktree-install" --project-dir="$PROJECT_DIR" --stubs-dir="$STUBS_COPY"
    [ "$status" -eq 0 ]
    run git -C "$PROJECT_DIR" config --local hook.worktree-setup.command
    [ "$output" = "bash '$BATS_TEST_TMPDIR/it'\\''s stubs/githooks/post-checkout-worktree-setup.sh'" ]
    run git -C "$PROJECT_DIR" config --local --get-all hook.worktree-setup.event
    [ "$output" = "post-checkout" ]
}

@test "replaces only the first agent block" {
    printf 'a <!-- worktree-isolation:start -->one<!-- worktree-isolation:end --> b\n<!-- worktree-isolation:start -->two<!-- worktree-isolation:end -->' \
        > "$PROJECT_DIR/AGENTS.md"

    run run_install --agents
    [ "$status" -eq 0 ]
    [[ "$output" == *"Updated: AGENTS.md"* ]]
    [ "$(head -c 37 "$PROJECT_DIR/AGENTS.md")" = "a <!-- worktree-isolation:start -->"$'\n#' ]
    ! grep -q 'one' "$PROJECT_DIR/AGENTS.md"
    [ "$(tail -1 "$PROJECT_DIR/AGENTS.md")" = "<!-- worktree-isolation:start -->two<!-- worktree-isolation:end -->" ]
}

@test "appends a new agent block when the existing one has no end marker" {
    printf 'x\n<!-- worktree-isolation:start -->\nno end\n' > "$PROJECT_DIR/AGENTS.md"

    run run_install --agents
    [ "$status" -eq 0 ]
    [[ "$output" == *"Added: AI agent instructions to AGENTS.md"* ]]
    [ "$(grep -c '<!-- worktree-isolation:start -->' "$PROJECT_DIR/AGENTS.md")" -eq 2 ]
    [ "$(sed -n 4p "$PROJECT_DIR/AGENTS.md")" = "" ]
    [ "$(tail -1 "$PROJECT_DIR/AGENTS.md")" = "<!-- worktree-isolation:end -->" ]
}

@test "keeps a file's missing trailing newline separated from the agent block" {
    printf '# Mine' > "$PROJECT_DIR/AGENTS.md"

    run run_install --agents
    [ "$status" -eq 0 ]
    [ "$(sed -n 1,3p "$PROJECT_DIR/AGENTS.md")" = "$(printf '# Mine\n\n<!-- worktree-isolation:start -->')" ]
}

@test "warns about project git hooks that call sail" {
    printf '#!/bin/sh\nvendor/bin/sail php vendor/bin/pint --dirty\n' > "$PROJECT_DIR/.git/hooks/pre-commit"

    run run_install
    [ "$status" -eq 0 ]
    [[ "$output" == *"Warning: these git hooks call sail or docker compose"* ]]
    [[ "$output" == *"  .git/hooks/pre-commit"* ]]
    [[ "$output" != *"  git config hook."* ]]
}
