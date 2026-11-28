#!/usr/bin/env bats
# Canonical local/CI stage; these modules also run directly with unittest.
REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

@test "turn-1 attachment receipts and papercut logging have offline proof" {
  cd "$REPO_ROOT"
  run env PYTHONDONTWRITEBYTECODE=1 python3 -m unittest \
    scripts.tests.test_measure_turn1_context scripts.tests.test_log_papercut
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
}

@test "paired ablation has offline isolation and failure controls" {
  cd "$REPO_ROOT"
  [ -f scripts/ablate-layer.py ] || skip 'instance-only paired runner is not published to the mirror'
  run env PYTHONDONTWRITEBYTECODE=1 python3 -m unittest scripts.tests.test_ablate_layer
  [ "$status" -eq 0 ] || { printf '%s\n' "$output"; false; }
}
