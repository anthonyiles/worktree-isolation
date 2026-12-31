#!/usr/bin/env bats
#
# Setup starting from the main checkout's vendor/ and node_modules, and
# running the JavaScript install and post-setup command in the background.
# Uses the native runtime with fake composer and npm, which log where they
# ran and what they found.

load helpers

setup() {
    setup_docker_compose_worktree
    fake_php
    cat > "$MAIN_REPO/.worktree-isolation.env" <<ENV
WORKTREE_RUNTIME=native
WORKTREE_PRUNE_ON_SETUP=false
ENV
    RUN_LOG="$BATS_TEST_TMPDIR/run.log"
    : > "$RUN_LOG"

    cat > "$FAKE_BIN/composer" <<SCRIPT
#!/usr/bin/env bash
echo "composer \$* vendor=\$(cat vendor/from 2> /dev/null)" >> "$RUN_LOG"
SCRIPT
    # npm install takes NPM_SECONDS and fails with NPM_FAILS; other npm
    # commands log whether the install had finished.
    cat > "$FAKE_BIN/npm" <<SCRIPT
#!/usr/bin/env bash
if [[ "\$1" == install ]]; then
    sleep "\${NPM_SECONDS:-0}"
    [[ -z "\${NPM_FAILS:-}" ]] || exit 1
    mkdir -p node_modules && touch node_modules/.installed
    echo "npm \$* node_modules=\$(cat node_modules/from 2> /dev/null)" >> "$RUN_LOG"
else
    echo "npm \$* installed=\$([[ -e node_modules/.installed ]] && echo yes || echo no)" >> "$RUN_LOG"
fi
SCRIPT
    chmod +x "$FAKE_BIN/composer" "$FAKE_BIN/npm"

    mkdir -p "$MAIN_REPO/vendor/bin" "$MAIN_REPO/node_modules/.bin"
    echo main > "$MAIN_REPO/vendor/from"
    echo main > "$MAIN_REPO/node_modules/from"
    for dir in "$MAIN_REPO" "$WORKTREE_DIR"; do
        echo '{"name": "app"}' > "$dir/package.json"
        echo '{"lockfileVersion": 3}' > "$dir/package-lock.json"
    done
}

# Runs setup with the JavaScript steps in the foreground.
setup_in_foreground() {
    echo "WORKTREE_JS_IN_BACKGROUND=false" >> "$MAIN_REPO/.worktree-isolation.env"
    run bash "$STUBS_DIR/worktree-setup"
    [ "$status" -eq 0 ]
}

@test "starts from the main checkout's vendor/, and still runs composer install" {
    setup_in_foreground
    [[ "$output" == *"Copied vendor from the main checkout."* ]]
    grep -qx "composer install --no-interaction --no-progress vendor=main" "$RUN_LOG"
    [ -d "$WORKTREE_DIR/vendor/bin" ]
}

@test "keeps a vendor/ the worktree already has" {
    mkdir "$WORKTREE_DIR/vendor"
    echo worktree > "$WORKTREE_DIR/vendor/from"

    setup_in_foreground
    [[ "$output" != *"Copied vendor"* ]]
    grep -qx "composer install --no-interaction --no-progress vendor=worktree" "$RUN_LOG"
}

@test "copies nothing with WORKTREE_COPY_DEPENDENCIES=false" {
    echo "WORKTREE_COPY_DEPENDENCIES=false" >> "$MAIN_REPO/.worktree-isolation.env"

    setup_in_foreground
    [ ! -e "$WORKTREE_DIR/vendor/from" ]
    [ ! -e "$WORKTREE_DIR/node_modules/from" ]
    grep -qx "composer install --no-interaction --no-progress vendor=" "$RUN_LOG"
    grep -q "^npm install" "$RUN_LOG"
}

@test "skips the JavaScript install when package.json and the lockfile match the main checkout's" {
    setup_in_foreground
    [[ "$output" == *"Copied node_modules from the main checkout."* ]]
    [[ "$output" == *"so npm install isn't needed"* ]]
    [ "$(cat "$WORKTREE_DIR/node_modules/from")" = main ]
    run grep "^npm" "$RUN_LOG"
    [ "$status" -ne 0 ]
}

@test "installs over the copy when the branch changed the lockfile" {
    echo '{"lockfileVersion": 3, "packages": {}}' > "$WORKTREE_DIR/package-lock.json"

    setup_in_foreground
    grep -qx "npm install --no-progress node_modules=main" "$RUN_LOG"
}

@test "installs when only the branch has a lockfile" {
    rm "$MAIN_REPO/package-lock.json"

    setup_in_foreground
    grep -q "^npm install" "$RUN_LOG"
}

@test "always installs workspaces, whose node_modules aren't all copied" {
    for dir in "$MAIN_REPO" "$WORKTREE_DIR"; do
        echo '{"name": "app", "workspaces": ["packages/*"]}' > "$dir/package.json"
    done

    setup_in_foreground
    grep -q "^npm install" "$RUN_LOG"
}

@test "copies symlinks as links, so pnpm's node_modules keeps working" {
    mkdir -p "$MAIN_REPO/node_modules/.pnpm/vite@6/node_modules/vite"
    ln -s .pnpm/vite@6/node_modules/vite "$MAIN_REPO/node_modules/vite"

    setup_in_foreground
    [ -L "$WORKTREE_DIR/node_modules/vite" ]
    [ "$(readlink "$WORKTREE_DIR/node_modules/vite")" = .pnpm/vite@6/node_modules/vite ]
}

@test "runs the JavaScript install and post-setup command in the background, and JavaScript commands wait for them" {
    echo '{"lockfileVersion": 3, "packages": {}}' > "$WORKTREE_DIR/package-lock.json"
    echo "WORKTREE_POST_SETUP_COMMAND=npm run build" >> "$MAIN_REPO/.worktree-isolation.env"
    export NPM_SECONDS=2

    run bash "$STUBS_DIR/worktree-setup"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Running npm install --no-progress and npm run build in the background"* ]]
    [[ "$output" == *"Worktree setup complete"* ]]
    run grep "^npm" "$RUN_LOG"
    [ "$status" -ne 0 ]

    run bash "$STUBS_DIR/worktree" npm run lint
    [ "$status" -eq 0 ]
    [[ "$output" == *"Waiting for setup to finish in the background"* ]]
    [ "$(grep "^npm" "$RUN_LOG")" = "npm install --no-progress node_modules=main
npm run build installed=yes
npm run lint installed=yes" ]
    [ ! -e "$MAIN_REPO/.git/worktrees/feature-auth/worktree-isolation.background-setup" ]
}

@test "other commands don't wait for the background steps" {
    echo '{"lockfileVersion": 3, "packages": {}}' > "$WORKTREE_DIR/package-lock.json"
    export NPM_SECONDS=5

    bash "$STUBS_DIR/worktree-setup"
    run bash "$STUBS_DIR/worktree" php artisan migrate
    [ "$status" -eq 0 ]
    [[ "$output" != *"Waiting"* ]]
    [ "$(cat "$MAIN_REPO/.git/worktrees/feature-auth/worktree-isolation.background-setup")" = running ]
}

@test "tests wait for the background steps" {
    echo "WORKTREE_POST_SETUP_COMMAND=npm run build" >> "$MAIN_REPO/.worktree-isolation.env"
    echo "WORKTREE_TEST_COMMAND=npm test" >> "$MAIN_REPO/.worktree-isolation.env"
    export NPM_SECONDS=2
    echo '{"lockfileVersion": 3, "packages": {}}' > "$WORKTREE_DIR/package-lock.json"

    bash "$STUBS_DIR/worktree-setup"
    run bash "$STUBS_DIR/worktree" test
    [ "$status" -eq 0 ]
    [[ "$output" == *"Waiting for setup to finish in the background"* ]]
    grep -qx "npm test installed=yes" "$RUN_LOG"
}

@test "a failed background step warns once, and the command still runs" {
    echo '{"lockfileVersion": 3, "packages": {}}' > "$WORKTREE_DIR/package-lock.json"
    export NPM_FAILS=1

    bash "$STUBS_DIR/worktree-setup"
    run bash "$STUBS_DIR/worktree" npm run lint
    [ "$status" -eq 0 ]
    [[ "$output" == *"Warning: setup's background steps failed (exit 1). See "*"worktree-isolation.background-setup.log"* ]]
    grep -q "^npm run lint" "$RUN_LOG"
    grep -q "Warning: npm install --no-progress failed" "$MAIN_REPO/.git/worktrees/feature-auth/worktree-isolation.background-setup.log"

    run bash "$STUBS_DIR/worktree" npm run lint
    [[ "$output" != *"Warning"* ]]
}

@test "doesn't wait for background steps that were stopped" {
    state="$MAIN_REPO/.git/worktrees/feature-auth/worktree-isolation.background-setup"
    echo running > "$state"
    sh -c 'echo $$' > "$state.pid"

    run bash "$STUBS_DIR/worktree" npm run lint
    [ "$status" -eq 0 ]
    [[ "$output" == *"failed (stopped)"* ]]
    [ ! -e "$state" ]
}

@test "runs nothing in the background when there's nothing to install or build" {
    run bash "$STUBS_DIR/worktree-setup"
    [ "$status" -eq 0 ]
    [[ "$output" != *"in the background"* ]]
    [ ! -e "$MAIN_REPO/.git/worktrees/feature-auth/worktree-isolation.background-setup" ]
}
