load helpers/setup

setup() {
    setup_cw_home
    FAKEBIN="$BATS_TEST_TMPDIR/fakebin"
    mkdir -p "$FAKEBIN"
    printf '#!/bin/sh\necho "npx $*"\n' > "$FAKEBIN/npx"
    chmod +x "$FAKEBIN/npx"
    # cw needs bash 4+, but nothing else from PATH that could be a real orky or forge
    ln -s "$(command -v bash)" "$FAKEBIN/bash"
}

@test "cw orky runs the orky-cw package through npx when nothing is installed" {
    run env PATH="$FAKEBIN:/usr/bin:/bin" "$CW_BIN" orky 4000
    [ "$status" -eq 0 ]
    [[ "$output" == *"npx orky-cw --port 4000"* ]]
}

@test "cw forge still launches it, under the new name" {
    run env PATH="$FAKEBIN:/usr/bin:/bin" "$CW_BIN" forge 4000
    [ "$status" -eq 0 ]
    [[ "$output" == *"npx orky-cw --port 4000"* ]]
}

@test "cw orky prefers a global orky install" {
    printf '#!/bin/sh\necho "orky $*"\n' > "$FAKEBIN/orky"
    chmod +x "$FAKEBIN/orky"
    run env PATH="$FAKEBIN:/usr/bin:/bin" "$CW_BIN" orky 4000
    [ "$status" -eq 0 ]
    [[ "$output" == *"orky --port 4000"* ]]
    [[ "$output" != *"npx"* ]]
}
