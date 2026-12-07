#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
keeper=(forge script script/LpEpochKeeper.s.sol --tc LpEpochKeeper)

# Router reserves >2M gas per batch item, so Forge's default 1.3x estimate causes InsufficientGas on opens.
order_pass_gas_limit="${ORDER_PASS_GAS_LIMIT:-18000000}"

# A failed or stalled order pass must not make settlement depend on order progress.
if ! "${keeper[@]}" --sig 'processOrders()' --gas-limit "$order_pass_gas_limit" "$@"; then
    echo 'Order pass failed. Checking LP settlement independently.' >&2
fi

# Refresh LP settlement Pyth data after the order pass so a filled order's mark does not cause PriceOutOfOrder.
if [[ -n "${PYTH_UPDATE_DATA_CMD:-}" ]]; then
    PYTH_UPDATE_DATA="$(bash -c "$PYTH_UPDATE_DATA_CMD")"
    export PYTH_UPDATE_DATA
fi

exec "${keeper[@]}" "$@"
