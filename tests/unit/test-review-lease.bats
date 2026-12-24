#!/usr/bin/env bats

setup() {
    PROJECT_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
    source "$PROJECT_ROOT/skills/review-code/scripts/helpers/review-lease.sh"
    LEASE="$BATS_TEST_TMPDIR/pr-1.lease.json"
}

@test "review_lease_active: a lease that expires later is active" {
    echo '{"expires_at": "2999-01-01T00:00:00Z"}' > "$LEASE"
    review_lease_active "$LEASE"
}

@test "review_lease_active: an expired lease is not active" {
    echo '{"expires_at": "2001-01-01T00:00:00Z"}' > "$LEASE"
    run review_lease_active "$LEASE"
    [ "$status" -ne 0 ]
}

@test "review_lease_active: a missing lease is not active" {
    run review_lease_active "$BATS_TEST_TMPDIR/none.json"
    [ "$status" -ne 0 ]
}
