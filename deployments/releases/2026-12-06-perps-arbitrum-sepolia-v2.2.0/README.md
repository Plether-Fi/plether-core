# Perps v2.2.0 — Arbitrum Sepolia

USDG-settled Perps release integrating PRs #175–#178, #180, #182, and #183 (v3 `HousePoolRedemptionMathSidecar`, `minOpenSlippageToleranceBps = 5`, `fadMaxStaleness = 5 days`, `lastPoolReconcilePublishTime` floor, close-bound cleanup, and degraded-mode LP cancel & healthy free-cash unblocks). Trading is active.

- Source: `39632b624678a74c5e5644232419ac927359107a` (`integration_branch_open_prs`). Solidity 0.8.39, optimizer 200, via-IR, Prague, Forge `1.5.1-stable`.
- Owner, treasury, guardian, and both permanent seed recipients: `0x5a71a4094Ec81165Ada48AA4c27dA48ec27E0d6B`.
- Permanent seeds: 1 USDG per vault. Junior maintenance fee: 0 bps.
- Key v2.2.0 updates over v2.1.0: `minOpenSlippageToleranceBps = 5`, `fadMaxStaleness = 5 days` (4-day contiguous frozen cap), `Plether.HousePoolRedemptionMathSidecar.v3` (excluding favorable unrealized marks from pre-recap loss recognition + avoiding deferred pending claimant double-reserve), `lastPoolReconcilePublishTime` historical order floor, close post-position bound rejection, and degraded-mode LP deposit cancellation + healthy free-cash withdrawal unblocks.
- All 31 contracts have verified source on Arbiscan (exact matches).
- [HousePool](https://sepolia.arbiscan.io/address/0xbC989D4110C10155e9a07C33374480fE61Ca66bF#code) · [OrderRouter](https://sepolia.arbiscan.io/address/0x3c1FD71b95EDc38263D4fF6E592D35AC4A93f8Df#code) · [CfdEngine](https://sepolia.arbiscan.io/address/0x422A73695C068794d9517357e054e590f36b3617#code) · [MockUSDG](https://sepolia.arbiscan.io/address/0x7dD0D115cC2dd69cB5De0BDe6e12B34c487D9E1D#code)
- [Addresses, configuration, and transaction hashes](manifest.json) · [Public script environment](addresses.env)

Liquidity: Junior 1,000,000 USDG is queued for epoch `499063` (2026-12-07 07:00 UTC / 08:00 CET). After it settles, Senior 1,000,000 USDG can be requested for the next hourly epoch.

Preflight dry run, deployed, seeded, and active on-chain verification phases all passed. Existing historical deployment records and consumers are unchanged.
