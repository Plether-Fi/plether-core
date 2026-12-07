#!/usr/bin/env bash
set -euo pipefail

release_env_file="${PERPS_RELEASE_ENV_FILE:-.env.arbitrum-one-perps}"
if [[ -f "$release_env_file" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$release_env_file"
  set +a
fi

: "${ARB_ONE_RPC_URL:?ARB_ONE_RPC_URL must be set}"
: "${DEPLOYER_PRIVATE_KEY:?DEPLOYER_PRIVATE_KEY must be set}"
: "${PERPS_TREASURY:?PERPS_TREASURY must be set}"
: "${PYTH_API_KEY:?PYTH_API_KEY must be set}"
: "${RELEASE_COMMIT:?RELEASE_COMMIT must be set to the reviewed release commit}"

release_usdg="0x004B506865409877C9fA29bfb1ebA929984B9bbC"
release_pyth="0xff1a0f4744e8582DF1aE09D5611b887B6a12925C"
required_seed_usdg="2000000"
hermes_url="${HERMES_BASE_URL:-https://pyth.dourolabs.app/hermes/v2/updates/price/latest}"
feed_ids=(
  "0xa995d00bb36a63cef7fd2c287dc105fc8f3d93779f062f09551b0af3e81ec30b"
  "0xef2c98c804ba503c6a707e38be4dfbb16683775f195b091252bf24693042fd52"
  "0x84c2dde9633d93d1bcad84e7dc41c9d56578b7ec52fabedc1f335d673df0a7c1"
  "0x3112b03a41c910ed446852aacf67118cb1bec67b2cd0b9a214c58cc0eaa2ecca"
  "0x8ccb376aa871517e807358d4e3cf0bc7fe4950474dbe6c9ffc21ef64e43fc676"
  "0x0b1e3297e69f162877b577b0d6a47a0d63b2392bc8499e6540da4187a63e28f8"
)

for command_name in git forge cast curl jq; do
  command -v "$command_name" >/dev/null || {
    echo "Missing required command: $command_name" >&2
    exit 1
  }
done

forge_version="$(forge --version | head -n 1)"
[[ "$forge_version" == "forge Version: 1.5.1-stable" ]] || {
  echo "Expected Forge 1.5.1-stable, found: $forge_version" >&2
  exit 1
}

git fetch --quiet origin master
[[ -z "$(git status --porcelain)" ]] || {
  echo "Release worktree must be clean" >&2
  exit 1
}
[[ "$(git rev-parse HEAD)" == "$RELEASE_COMMIT" ]] || {
  echo "HEAD does not match RELEASE_COMMIT" >&2
  exit 1
}
[[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/master)" ]] || {
  echo "HEAD is not the fetched origin/master" >&2
  exit 1
}
if git submodule status --recursive | grep -Eq '^[+-]'; then
  echo "Submodules are missing or do not match their pinned commits" >&2
  exit 1
fi

forge fmt --check
bash scripts/check-package-boundaries.sh

chain_id="$(cast chain-id --rpc-url "$ARB_ONE_RPC_URL")"
[[ "$chain_id" == "42161" ]] || {
  echo "Expected Arbitrum One chain id 42161, found $chain_id" >&2
  exit 1
}

pyth_code="$(cast code "$release_pyth" --rpc-url "$ARB_ONE_RPC_URL")"
[[ "$pyth_code" != "0x" ]] || {
  echo "Arbitrum One Pyth address has no code" >&2
  exit 1
}

usdg_code="$(cast code "$release_usdg" --rpc-url "$ARB_ONE_RPC_URL")"
[[ "$usdg_code" != "0x" ]] || {
  echo "Arbitrum One USDG address has no code" >&2
  exit 1
}
usdg_decimals="$(cast call "$release_usdg" "decimals()(uint8)" --rpc-url "$ARB_ONE_RPC_URL")"
[[ "$usdg_decimals" == "6" ]] || {
  echo "Expected USDG decimals 6, found: $usdg_decimals" >&2
  exit 1
}
usdg_symbol="$(cast call "$release_usdg" "symbol()(string)" --rpc-url "$ARB_ONE_RPC_URL")"
[[ "$usdg_symbol" == "\"USDG\"" ]] || {
  echo "Expected USDG symbol \"USDG\", found: $usdg_symbol" >&2
  exit 1
}
usdg_name="$(cast call "$release_usdg" "name()(string)" --rpc-url "$ARB_ONE_RPC_URL")"
[[ "$usdg_name" == "\"Global Dollar\"" ]] || {
  echo "Expected USDG name \"Global Dollar\", found: $usdg_name" >&2
  exit 1
}

deployer="$(cast wallet address --private-key "$DEPLOYER_PRIVATE_KEY")"
deployer_lower="$(printf '%s' "$deployer" | tr '[:upper:]' '[:lower:]')"
treasury_lower="$(printf '%s' "$PERPS_TREASURY" | tr '[:upper:]' '[:lower:]')"
[[ "$treasury_lower" != "0x0000000000000000000000000000000000000000" ]] || {
  echo "PERPS_TREASURY must be nonzero" >&2
  exit 1
}
[[ "$treasury_lower" != "$deployer_lower" ]] || {
  echo "PERPS_TREASURY must not equal deployer" >&2
  exit 1
}

deployer_balance="$(cast balance "$deployer" --rpc-url "$ARB_ONE_RPC_URL")"
[[ "$deployer_balance" =~ ^[0-9]+$ && "$deployer_balance" -gt 0 ]] || {
  echo "Deployer has no Arbitrum One ETH" >&2
  exit 1
}

deployer_usdg_raw="$(cast call "$release_usdg" "balanceOf(address)(uint256)" "$deployer" --rpc-url "$ARB_ONE_RPC_URL")"
deployer_usdg="${deployer_usdg_raw%% *}"
[[ "$deployer_usdg" =~ ^[0-9]+$ && "$deployer_usdg" -ge "$required_seed_usdg" ]] || {
  echo "Deployer needs at least ${required_seed_usdg} raw USDG (2 USDG) for permanent seeding; found ${deployer_usdg}" >&2
  exit 1
}

query=""
for feed_id in "${feed_ids[@]}"; do
  query+="&ids[]=${feed_id}"
done
query="${query:1}"

hermes_response="$(
  curl -fsS \
    -H "Authorization: Bearer ${PYTH_API_KEY}" \
    "${hermes_url}?${query}&encoding=hex&parsed=true"
)"
jq -e '.parsed | length == 6' >/dev/null <<<"$hermes_response"
jq -e '.binary.data | length > 0' >/dev/null <<<"$hermes_response"

update_csv="$(jq -r '.binary.data[] | "0x" + .' <<<"$hermes_response" | paste -sd, -)"
[[ -n "$update_csv" ]] || {
  echo "Hermes returned no binary update payload" >&2
  exit 1
}
cast call "$release_pyth" "getUpdateFee(bytes[])(uint256)" "[$update_csv]" \
  --rpc-url "$ARB_ONE_RPC_URL" >/dev/null

echo "Running no-broadcast Arbitrum One deployment simulation from $RELEASE_COMMIT..."
forge script script/DeployPerpsArbitrumOne.s.sol:DeployPerpsArbitrumOne \
  --rpc-url "$ARB_ONE_RPC_URL"

echo "Preflight and authenticated Arbitrum One Pyth dry run passed. No transactions were broadcast."
