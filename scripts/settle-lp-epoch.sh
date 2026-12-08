#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
keeper=(forge script script/LpEpochKeeper.s.sol --tc LpEpochKeeper)

# LpEpochKeeper.processOrders() sets an explicit per-order broadcast gas limit (4.5M/order or ORDER_PASS_GAS_LIMIT).
# Do not pass --gas-limit here: Forge treats it as --block-gas-limit, which clips gasleft() and drops the override.
# A failed or stalled order pass must not make settlement depend on order progress.
if ! "${keeper[@]}" --sig 'processOrders()' "$@"; then
    echo 'Order pass failed. Checking LP settlement independently.' >&2
fi

# Refresh LP settlement Pyth data after the order pass so a filled order's mark does not cause PriceOutOfOrder.
# Keep settlement resilient if refresh fails (e.g., CachedMark still settles without a new Hermes payload).
if [[ -n "${PYTH_UPDATE_DATA_CMD:-}" ]]; then
    if refreshed="$(bash -c "$PYTH_UPDATE_DATA_CMD")" && [[ -n "$refreshed" ]]; then
        PYTH_UPDATE_DATA="$refreshed"
        export PYTH_UPDATE_DATA
    else
        echo 'Pyth refresh command failed; continuing with existing PYTH_UPDATE_DATA.' >&2
    fi
fi

exec "${keeper[@]}" "$@"
