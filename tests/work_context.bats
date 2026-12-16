load helpers/setup

setup() {
    setup_cw_home
    make_project app >/dev/null
    mkdir -p "$CW_HOME/accounts/acct/templates"
}

@test "a global work_init.md reaches the init prompt of every account" {
    printf 'GLOBAL RULES for ${project}/${task}\n' > "$CW_HOME/templates/work_init.md"
    run "$CW_BIN" work app fix-auth --harness codex
    [ "$status" -eq 0 ]
    [[ "$(call 1)" == *"GLOBAL RULES for app/fix-auth"* ]]
}

@test "the global work_init.md comes before the account's" {
    echo 'GLOBAL RULES' > "$CW_HOME/templates/work_init.md"
    echo 'ACCOUNT RULES' > "$CW_HOME/accounts/acct/templates/work_init.md"
    run "$CW_BIN" work app fix-auth --harness codex
    [ "$status" -eq 0 ]
    [[ "$(call 1)" == *"GLOBAL RULES"*"ACCOUNT RULES"* ]]
}

@test "an account's work_init.md still works with no global one" {
    echo 'ACCOUNT RULES' > "$CW_HOME/accounts/acct/templates/work_init.md"
    run "$CW_BIN" work app fix-auth --harness codex
    [ "$status" -eq 0 ]
    [[ "$(call 1)" == *"ACCOUNT RULES"* ]]
    [[ "$(call 1)" != *"GLOBAL"* ]]
}

# ── Start instructions (Orky edits them; project replaces account) ────

@test "an account's start.md reaches a new task's prompt with placeholders filled" {
    printf 'START RULES for ${project}/${task}\n' > "$CW_HOME/accounts/acct/templates/start.md"
    run "$CW_BIN" work app fix-auth --harness codex
    [ "$status" -eq 0 ]
    [[ "$(call 1)" == *"START RULES for app/fix-auth"* ]]
}

@test "a project's START.md replaces its account's start.md" {
    echo 'ACCOUNT START' > "$CW_HOME/accounts/acct/templates/start.md"
    mkdir -p "$CW_HOME/sessions/app"
    echo 'PROJECT START' > "$CW_HOME/sessions/app/START.md"
    run "$CW_BIN" work app fix-auth --harness codex
    [ "$status" -eq 0 ]
    [[ "$(call 1)" == *"PROJECT START"* ]]
    [[ "$(call 1)" != *"ACCOUNT START"* ]]
}

@test "start instructions come after the account's work_init.md" {
    echo 'ACCOUNT RULES' > "$CW_HOME/accounts/acct/templates/work_init.md"
    echo 'START RULES' > "$CW_HOME/accounts/acct/templates/start.md"
    run "$CW_BIN" work app fix-auth --harness codex
    [ "$status" -eq 0 ]
    [[ "$(call 1)" == *"ACCOUNT RULES"*"START RULES"* ]]
}

@test "a resumed task does not get unchanged start instructions again" {
    echo 'START RULES' > "$CW_HOME/accounts/acct/templates/start.md"
    "$CW_BIN" work app fix-auth
    rm -f "$CW_FAKE_LOG" "$CW_FAKE_LOG.n"
    run "$CW_BIN" work app fix-auth
    [ "$status" -eq 0 ]
    [[ "$(call 1)" != *"START RULES"* ]]
}

@test "a resumed task gets start instructions that changed since it began" {
    echo 'OLD RULES' > "$CW_HOME/accounts/acct/templates/start.md"
    "$CW_BIN" work app fix-auth
    echo 'NEW RULES' > "$CW_HOME/accounts/acct/templates/start.md"
    rm -f "$CW_FAKE_LOG" "$CW_FAKE_LOG.n"
    run "$CW_BIN" work app fix-auth
    [ "$status" -eq 0 ]
    [[ "$(call 1)" == *"changed since this session began"*"NEW RULES"* ]]
    rm -f "$CW_FAKE_LOG" "$CW_FAKE_LOG.n"
    run "$CW_BIN" work app fix-auth
    [[ "$(call 1)" != *"NEW RULES"* ]]
}

@test "a resumed task is told when its start instructions were removed" {
    echo 'OLD RULES' > "$CW_HOME/accounts/acct/templates/start.md"
    "$CW_BIN" work app fix-auth
    rm "$CW_HOME/accounts/acct/templates/start.md"
    rm -f "$CW_FAKE_LOG" "$CW_FAKE_LOG.n"
    run "$CW_BIN" work app fix-auth
    [ "$status" -eq 0 ]
    [[ "$(call 1)" == *"began with were removed"* ]]
}

@test "a resume that starts fresh gets the start instructions in full" {
    echo 'START RULES' > "$CW_HOME/accounts/acct/templates/start.md"
    "$CW_BIN" work app fix-auth --harness codex
    rm -f "$CW_FAKE_LOG" "$CW_FAKE_LOG.n"
    run "$CW_BIN" work app fix-auth
    [ "$status" -eq 0 ]
    [[ "$(call 1)" == *"could not be resumed"* ]]
    [[ "$(call 1)" == *"START RULES"* ]]
}
