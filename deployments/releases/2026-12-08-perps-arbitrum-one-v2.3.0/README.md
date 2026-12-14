# Perps v2.3.0 — Arbitrum One

Production Arbitrum One (`chainId: 42161`) launch of Plether Perps settling in canonical Paxos Global Dollar (`USDG`, `0x004B506865409877C9fA29bfb1ebA929984B9bbC`) with six-feed Arbitrum One Pyth (`0xff1a0f4744e8582DF1aE09D5611b887B6a12925C`), integrating Immunefi audit hardening (PR #187) and live Arbitrum One fork verification (PR #188). Trading is active and ownership of all six `Ownable2Step` contracts has been transferred to the 3-of-5 production Safe multisig.

- Source: `6000e59b3b1d951f3e5801edf466243346665955` (`master`). Solidity `0.8.39`, optimizer `200`, via-IR, Prague, Forge `1.5.1-stable`.
- Deployment block: `531403016` (32 deployment transactions spanning blocks `531403016`–`531403157`).
- Owner (3-of-5 Safe v1.4.1+L2): `0x715251c1e0f98955c982aa7b1EFc273c57Cc67CB` (ownership accepted in [`0x058e7fff…ea501`](https://arbiscan.io/tx/0x058e7fff8858db5b880c721f2c8da65b80608464b4def80b858dcda1f18ea501)).
- Protocol treasury & permanent seed receiver (Senior & Junior): `0x3b93F0045c2Bc988A011E78EF7EB444860FB6C19`.
- Emergency guardian & deployer: `0x5a71a4094Ec81165Ada48AA4c27dA48ec27E0d6B`.
- Permanent seeds: `1 USDG` per vault (real canonical Paxos USDG). Junior maintenance fee: `0` bps.
- Key v2.3.0 updates over v2.2.0: Arbitrum One mainnet deployment with canonical Paxos USDG and 6-contract `Ownable2Step` Safe multisig handoff, `maxPendingOrders = 2`, plus Immunefi audit insight fixes #7–#14 and #16–#22 (PR #187) and aligned fork suite coverage (PR #188).
- All 30 deployed Plether contracts (22 top-level + 8 constructor-created children) have verified source on Arbiscan.
- [HousePool](https://arbiscan.io/address/0x128f195B92b50db1eEBCbBd249d5C5e946DCd786#code) · [OrderRouter](https://arbiscan.io/address/0x485703D16fE36369c134dEe2A61c057733E7830f#code) · [CfdEngine](https://arbiscan.io/address/0x8F21285D61A401aca4DB69e042f991Ac3bAEe602#code) · [MarginClearinghouse](https://arbiscan.io/address/0x009Be4f9b826d0eF4D19975FB6c40b8b5A39AEF8#code) · [USDG](https://arbiscan.io/address/0x004B506865409877C9fA29bfb1ebA929984B9bbC#code) · [JuniorVault](https://arbiscan.io/address/0x28cb1A0a534302f4B63775467aC0b7188Cb506f3#code) · [SeniorVault](https://arbiscan.io/address/0xD9EE316806F230DC687c97908844A1E765C58236#code)
- [Addresses, configuration, and transaction hashes](manifest.json) · [Public script environment](addresses.env)
- [Immunefi mitigation review report (Dec 11, 2026)](../../../audits/plether-immunefi-mitigation-review-report-2026-12-11.pdf) (mitigation review of `v2.1.0` fixes; Critical & Medium fixes merged in `a30cd8a4`, 16 insights in PR #187)

Preflight dry run (authenticated 6-feed Pyth), `deployed`, `seeded`, `handoff_pending`, and `active` on-chain verification phases all passed. Existing historical deployment records and consumers are unchanged.
