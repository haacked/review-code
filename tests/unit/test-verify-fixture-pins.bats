#!/usr/bin/env bats
# verify-fixture-pins.sh checks that a PR fixture's frozen diff.patch is the
# change from its base_sha to its source_sha. A local bare repo stands in for
# GitHub. A stub gh answers the merge-commit lookup that --find makes.

setup_file() {
    FILE_DIR="$(mktemp -d)"
    ORIGIN="$FILE_DIR/origin.git"
    SEED="$FILE_DIR/seed"

    git init --bare --quiet "$ORIGIN"
    git -C "$ORIGIN" config uploadpack.allowAnySHA1InWant true

    git init --quiet -b main "$SEED"
    git -C "$SEED" config commit.gpgsign false
    git -C "$SEED" config user.email "test@example.com"
    git -C "$SEED" config user.name "Test User"

    echo "one" > "$SEED/file.txt"
    # git C-quotes this name in a patch header.
    echo "moves later" > "$SEED/old \"é\".txt"
    head -c 4000 /dev/zero | tr '\0' 'x' > "$SEED/big.bin"
    printf '\x00\x01one' > "$SEED/app.bin"
    # A glob character in a path makes git apply --exclude match nothing.
    mkdir -p "$SEED/app/[id]"
    printf '\x00\x01logo' > "$SEED/app/[id]/logo.bin"
    git -C "$SEED" add -A && git -C "$SEED" commit --quiet -m "base"
    BASE=$(git -C "$SEED" rev-parse HEAD)

    echo "two" > "$SEED/file.txt"
    git -C "$SEED" commit --quiet -am "edit text"
    TEXT=$(git -C "$SEED" rev-parse HEAD)

    printf '\x00\x02two' > "$SEED/app.bin"
    printf '\x00\x02logo' > "$SEED/app/[id]/logo.bin"
    git -C "$SEED" commit --quiet -am "edit binary"
    BINARY=$(git -C "$SEED" rev-parse HEAD)

    echo "three" > "$SEED/file.txt"
    git -C "$SEED" commit --quiet -am "review fix"
    HEAD_SHA=$(git -C "$SEED" rev-parse HEAD)

    git -C "$SEED" mv "old \"é\".txt" b.txt
    git -C "$SEED" commit --quiet -m "rename"
    RENAME=$(git -C "$SEED" rev-parse HEAD)

    echo "moves later" > "$SEED/old \"é\".txt"
    git -C "$SEED" add -A && git -C "$SEED" commit --quiet -m "restore the old name"
    RESTORE=$(git -C "$SEED" rev-parse HEAD)

    git -C "$SEED" mv big.bin big2.bin
    printf '\x00' >> "$SEED/big2.bin"
    git -C "$SEED" add -A && git -C "$SEED" commit --quiet -m "rename and change a binary"
    BINARY_RENAME=$(git -C "$SEED" rev-parse HEAD)

    git -C "$SEED" push --quiet "$ORIGIN" "HEAD:refs/pull/7/head"

    # A squash merge of the PR on main, which --find reads the upstream from.
    git -C "$SEED" checkout --quiet -b squash "$BASE"
    git -C "$SEED" checkout --quiet "$BINARY_RENAME" -- .
    git -C "$SEED" commit --quiet -m "squash (#7)"
    MERGE=$(git -C "$SEED" rev-parse HEAD)
    git -C "$SEED" push --quiet "$ORIGIN" "HEAD:refs/heads/main"

    git -C "$SEED" checkout --quiet -b unrelated "$BASE"
    echo "elsewhere" > "$SEED/other.txt"
    git -C "$SEED" add -A && git -C "$SEED" commit --quiet -m "unrelated"
    UNRELATED=$(git -C "$SEED" rev-parse HEAD)
    git -C "$SEED" push --quiet "$ORIGIN" "HEAD:refs/heads/unrelated"

    mkdir -p "$FILE_DIR/bin"
    printf '#!/usr/bin/env bash\n[[ -z "${STUB_GH_FAIL:-}" ]] || exit 1\necho "%s"\n' "$MERGE" > "$FILE_DIR/bin/gh"
    chmod +x "$FILE_DIR/bin/gh"

    export FILE_DIR ORIGIN SEED BASE TEXT BINARY HEAD_SHA RENAME RESTORE BINARY_RENAME MERGE UNRELATED
}

teardown_file() {
    rm -rf "$FILE_DIR"
}

setup() {
    SCRIPT="$BATS_TEST_DIRNAME/../../evals/scripts/verify-fixture-pins.sh"
    TEST_DIR="$(mktemp -d)"
    export EVAL_PIN_CACHE="$TEST_DIR/cache"
    export EVAL_PIN_REMOTE="$ORIGIN"
    unset EVAL_OBJECT_STORE STUB_GH_FAIL
    export PATH="$FILE_DIR/bin:$PATH"
}

teardown() {
    rm -rf "$TEST_DIR"
}

# Args: $1 = fixture directory
strip_index_lines() {
    sed -i.bak '/^index /d' "$1/diff.patch" && rm "$1/diff.patch.bak"
}

# Write a fixture directory whose diff.patch is from..to.
# Args: $1 = name, $2 = from, $3 = to, $4 = source_sha ("" omits it),
#       $5 = base_sha ("" omits it)
make_fixture() {
    local dir="$TEST_DIR/fixtures/$1"
    mkdir -p "$dir"
    git -C "$SEED" diff "$2" "$3" > "$dir/diff.patch"
    jq -n --arg id "$1" --arg sha "$4" --arg base "$5" '
        {id: $id, source_url: "https://github.com/acme/widgets/pull/7", frozen_diff: true}
        + (if $sha == "" then {} else {source_sha: $sha} end)
        + (if $base == "" then {} else {base_sha: $base} end)
    ' > "$dir/metadata.json"
    echo "$dir"
}

@test "verify-fixture-pins: a diff that matches its pinned commit passes" {
    local dir
    dir=$(make_fixture text "$BASE" "$TEXT" "$TEXT" "$BASE")
    run "$SCRIPT" "$dir"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ok"*"text"* ]]
}

@test "verify-fixture-pins: a pin at a later commit fails and names the file that differs" {
    local dir
    dir=$(make_fixture text "$BASE" "$TEXT" "$HEAD_SHA" "$BASE")
    run "$SCRIPT" "$dir"
    [ "$status" -ne 0 ]
    [[ "$output" == *"file.txt"* ]]
    [[ "$output" != *"app.bin"* ]]
}

@test "verify-fixture-pins: a run from a subdirectory of another repository checks the same files" {
    local dir
    dir=$(make_fixture text "$BASE" "$TEXT" "$HEAD_SHA" "$BASE")
    git -C "$BATS_TEST_DIRNAME" rev-parse --show-prefix | grep -q .
    cd "$BATS_TEST_DIRNAME"
    run "$SCRIPT" "$dir"
    [ "$status" -ne 0 ]
    [[ "$output" == *"file.txt"* ]]
}

@test "verify-fixture-pins: a diff that touches no files fails" {
    local dir
    dir=$(make_fixture empty "$BASE" "$TEXT" "$TEXT" "$BASE")
    : > "$dir/diff.patch"
    run "$SCRIPT" "$dir"
    [ "$status" -ne 0 ]
    [[ "$output" == *"touches no files"* ]]
}

@test "verify-fixture-pins: a diff that does not apply to base_sha fails" {
    local dir
    dir=$(make_fixture no-apply "$BASE" "$TEXT" "$TEXT" "$TEXT")
    run "$SCRIPT" "$dir"
    [ "$status" -ne 0 ]
    [[ "$output" == *"does not apply to base_sha"* ]]
}

@test "verify-fixture-pins: a renamed file must also be gone from its old path" {
    local dir
    dir=$(make_fixture rename "$HEAD_SHA" "$RENAME" "$RENAME" "$HEAD_SHA")
    grep -qF 'rename from "old \"' "$dir/diff.patch"
    run "$SCRIPT" "$dir"
    [ "$status" -eq 0 ]

    dir=$(make_fixture rename-restored "$HEAD_SHA" "$RENAME" "$RESTORE" "$HEAD_SHA")
    run "$SCRIPT" "$dir"
    [ "$status" -ne 0 ]
    [[ "$output" == *'old "é".txt'* ]]
}

@test "verify-fixture-pins: a binary rename that changes content is refused, since its old path can't be checked" {
    local dir
    dir=$(make_fixture binary-rename "$RESTORE" "$BINARY_RENAME" "$BINARY_RENAME" "$RESTORE")
    grep -q '^rename from big.bin' "$dir/diff.patch"
    grep -q '^Binary files' "$dir/diff.patch"
    run "$SCRIPT" "$dir"
    [ "$status" -ne 0 ]
    [[ "$output" == *"renames a binary file"* ]]
}

@test "verify-fixture-pins: --find reports a diff that touches no files" {
    local dir
    dir=$(make_fixture find-empty "$BASE" "$TEXT" "" "")
    : > "$dir/diff.patch"
    run "$SCRIPT" --find "$dir"
    [ "$status" -ne 0 ]
    [[ "$output" == *"touches no files"* ]]
}

@test "verify-fixture-pins: a binary file is checked by the hash in its index line" {
    local dir
    dir=$(make_fixture both "$BASE" "$BINARY" "$BINARY" "$BASE")
    grep -q '^Binary files' "$dir/diff.patch"
    run "$SCRIPT" "$dir"
    [ "$status" -eq 0 ]

    dir=$(make_fixture binary-wrong "$BASE" "$BINARY" "$TEXT" "$BASE")
    run "$SCRIPT" "$dir"
    [ "$status" -ne 0 ]
    [[ "$output" == *"app.bin"* ]]
    [[ "$output" == *"app/[id]/logo.bin"* ]]
    [[ "$output" != *"file.txt"* ]]
}

@test "verify-fixture-pins: a diff without index lines still verifies" {
    local dir
    dir=$(make_fixture no-index "$BASE" "$TEXT" "$TEXT" "$BASE")
    strip_index_lines "$dir"
    run "$SCRIPT" "$dir"
    [ "$status" -eq 0 ]

    dir=$(make_fixture no-index-wrong "$BASE" "$TEXT" "$HEAD_SHA" "$BASE")
    strip_index_lines "$dir"
    run "$SCRIPT" "$dir"
    [ "$status" -ne 0 ]
    [[ "$output" == *"file.txt"* ]]
}

@test "verify-fixture-pins: a source_sha outside the PR's commits fails" {
    local dir
    dir=$(make_fixture outside "$BASE" "$TEXT" "$UNRELATED" "$BASE")
    run "$SCRIPT" "$dir"
    [ "$status" -ne 0 ]
    [[ "$output" == *"not reachable from refs/pull/7/head"* ]]
}

@test "verify-fixture-pins: a base_sha that is not an ancestor of source_sha fails" {
    local dir
    dir=$(make_fixture bad-base "$BASE" "$TEXT" "$TEXT" "$UNRELATED")
    run "$SCRIPT" "$dir"
    [ "$status" -ne 0 ]
    [[ "$output" == *"base_sha"*"not an ancestor"* ]]
}

@test "verify-fixture-pins: a frozen fixture without source_sha or base_sha fails" {
    local dir
    dir=$(make_fixture unpinned "$BASE" "$TEXT" "" "")
    run "$SCRIPT" "$dir"
    [ "$status" -ne 0 ]
    [[ "$output" == *"source_sha"* ]]
}

@test "verify-fixture-pins: one failing fixture fails the run, and the others still report" {
    local good bad
    good=$(make_fixture good "$BASE" "$TEXT" "$TEXT" "$BASE")
    bad=$(make_fixture bad "$BASE" "$TEXT" "$HEAD_SHA" "$BASE")
    run "$SCRIPT" "$bad" "$good"
    [ "$status" -ne 0 ]
    [[ "$output" == *"ok"*"good"* ]]
}

@test "verify-fixture-pins: --find lists the one PR commit whose blobs match, with its base" {
    local dir
    dir=$(make_fixture find "$BASE" "$BINARY" "" "")
    run "$SCRIPT" --find "$dir"
    [ "$status" -eq 0 ]
    [[ "$output" == *"$BINARY"*"$BASE"* ]]
    [[ "$output" != *"$TEXT"* ]]
    [[ "$output" != *"$HEAD_SHA"* ]]
}

@test "verify-fixture-pins: --find reports a failed merge-commit lookup" {
    local dir
    dir=$(make_fixture find "$BASE" "$BINARY" "" "")
    export STUB_GH_FAIL=1
    run "$SCRIPT" --find "$dir"
    [ "$status" -ne 0 ]
    [[ "$output" == *"gh did not report a merge commit"* ]]
}

@test "verify-fixture-pins: the cache borrows objects from EVAL_OBJECT_STORE" {
    local store="$TEST_DIR/store"
    git clone --quiet --bare "$ORIGIN" "$store"
    export EVAL_OBJECT_STORE="$store"
    local dir
    dir=$(make_fixture text "$BASE" "$TEXT" "$TEXT" "$BASE")
    run "$SCRIPT" "$dir"
    [ "$status" -eq 0 ]
    grep -qxF "$store/objects" "$EVAL_PIN_CACHE/acme/widgets.git/objects/info/alternates"
}

@test "verify-fixture-pins: --all checks held-out fixtures and never names one" {
    local id split root="$TEST_DIR/root"
    export EVAL_BENCHMARKS_DIR="$root"
    mkdir -p "$root/cases"
    for id in shown hidden-ok hidden-bad hidden-unfetched hidden-unreadable; do
        split=holdout
        [[ "$id" != shown ]] || split=tune
        mv "$(make_fixture "$id" "$BASE" "$TEXT" "$TEXT" "$BASE")" "$root/cases/$id"
        jq --arg split "$split" '.split = $split' "$root/cases/$id/metadata.json" > "$TEST_DIR/new"
        mv "$TEST_DIR/new" "$root/cases/$id/metadata.json"
    done
    jq -n '{benchmarks: [$ARGS.positional[] | {id: ., category: "cases"}]}' \
        --args shown hidden-ok > "$root/registry.json"
    run "$SCRIPT" --all
    [ "$status" -eq 0 ]
    [ "$output" = $'ok shown\nok a held-out fixture' ]

    sed -i.bak "s/$TEXT/$HEAD_SHA/" "$root/cases/hidden-bad/metadata.json"
    sed -i.bak "s|pull/7|pull/98765|" "$root/cases/hidden-unfetched/metadata.json"
    rm "$root/cases/hidden-unreadable/metadata.json"
    jq -n '{benchmarks: [$ARGS.positional[] | {id: ., category: "cases"}]}' \
        --args hidden-bad hidden-unfetched hidden-unreadable > "$root/registry.json"
    run "$SCRIPT" --all
    [ "$status" -ne 0 ]
    [[ "$output" == *"3 fixture(s) failed"* ]]
    [[ "$output" != *hidden* && "$output" != *98765* ]]
}
