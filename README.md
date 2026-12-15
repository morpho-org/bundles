# Morpho Bundles

Opinionated bundles to interact with the Morpho protocols.
Each entrypoint executes a chain of calls, enabling multiple interactions in a single transaction.
Bundles have other benefits as well: being able to do atomic checks, being able to receive callbacks (e.g. to use flashloans), and simplifying calldata verification.
Entrypoints are end-user-facing: they should be usable out of the box and are not meant to be called by other contracts.

Bundles are not meant to hold token balances (including native tokens) between transactions.
Users should expect tokens left to the bundles as lost.

## Bundles

### [MidnightBundlesV2](src/midnight/MidnightBundlesV2.sol)

Maker-side:

- `midnightBundlesV2CancelAndMake` — cancel offer groups, optionally park loan assets on Blue and/or supply collateral on Midnight, and publish new maker offers.

Supports `PriceRatifierV1` and `RateRatifierV1`, with optional signed root activation.
The maker must authorize the bundle on Midnight and approve it to pull any supplied loan or collateral assets.
See the entrypoint's NatSpec for parameters, validation limits, and ratifier authorization requirements.

Taker-side:

- `midnightBundlesV2BuyWithUnitsTargetAndWithdrawCollateral` — buy a target number of units across offers, repay debt if `repayEnabled` and the target is not reached, then withdraw collateral.
- `midnightBundlesV2BuyWithAssetsTargetAndWithdrawCollateral` — buy a target loan-asset amount across offers, repay debt if `repayEnabled` and the target is not reached, then withdraw collateral.
- `midnightBundlesV2SupplyCollateralAndSellWithUnitsTarget` — supply collateral, then sell a target number of units, filling it first by withdrawing credit and then across offers.
- `midnightBundlesV2SupplyCollateralAndSellWithAssetsTarget` — supply collateral, then sell a target loan-asset amount, filling it first by withdrawing credit and then across offers.

Repaying and withdrawing collateral (only) is done through the buy functions with `repayEnabled`, a nonzero target and an empty `offerFills` array.
Withdrawing credit (only) can be done through the sell functions with a nonzero target and an empty `offerFills` array.

The taker is msg.sender and must authorize the bundle on Midnight and approve it to pull the tokens it needs.

### [MidnightTakeRollingBundlesV1](src/midnight-rolling/MidnightTakeRollingBundlesV1.sol)

- `midnightTakeRollingBundlesV1RollBorrowWithRepay` — repay debt on a source market at face value, move collateral to a destination market with the same loan token, and sell there exactly what the repayment costs.
- `midnightTakeRollingBundlesV1RollBorrowWithBuy` — buy back debt across offers on a source market with a flash loan from Blue and, repay debt if `repayEnabled` and target is not reached, move collateral to a destination market with the same loan token, and sell there exactly what the purchases cost.
- `midnightTakeRollingBundlesV1RollLendWithSell` — sell credit on a source market, filling it first by withdrawing credit and then across offers, and buy on a destination market with the same loan token with exactly the proceeds.
- `midnightTakeRollingBundlesV1RollLendWithWithdraw` — withdraw credit from a source market at face value, and buy on a destination market with the same loan token with exactly the proceeds.

No loan token is pulled from or sent to the user, and no flash loan is used except in `midnightTakeRollingBundlesV1RollBorrowWithBuy`.
The roller is msg.sender and must authorize the bundle on Midnight.

### [BlueBundlesV1](src/blue/BlueBundlesV1.sol)

- `blueBundlesV1SupplyCollateralAndBorrow` — supply collateral and borrow.
- `blueBundlesV1RepayAndWithdrawCollateral` — repay debt (optionally by shares) and withdraw collateral.
- `blueBundlesV1Supply` — supply loan assets to a market.
- `blueBundlesV1Withdraw` — withdraw supplied loan assets (optionally by shares).
- `blueBundlesV1MigrateBorrowPosition` — move a full borrow position (collateral and debt) from one market to another.

The three entrypoints that consume market liquidity (`blueBundlesV1SupplyCollateralAndBorrow`, `blueBundlesV1Withdraw`, and `blueBundlesV1MigrateBorrowPosition`) support VaultV2's BluePublicAllocator.

### [VaultBundlesV1](src/vault/VaultBundlesV1.sol)

- `vaultBundlesV1Deposit` — deposit assets into a vault.
- `vaultBundlesV1Withdraw` — withdraw assets from a vault.
- `vaultBundlesV1Migrate` — migrate assets from one vault to another.

### [VaultExitBundlesV1](src/vault-exit/VaultExitBundlesV1.sol)

- `vaultExitBundlesV1InKindRedemptionVaultV1` — in-kind redeem from an illiquid Vault V1.
- `vaultExitBundlesV1InKindRedemptionVaultV2` — withdraw idle assets and redeem the remainder in kind from an illiquid Vault V2.
- `vaultExitBundlesV1ForceWithdrawVaultV2` — force withdraw from a liquid Vault V2.

### [ZeroExLeverageBundlesV1](src/leverage/ZeroExLeverageBundlesV1.sol)

- `zeroExLeverageBundlesV1Lever` — pull collateral and/or loan assets, borrow, and swap loan assets for collateral through 0x to open or increase a leveraged position; either a chosen amount of collateral is bought, or a chosen amount of loan assets is sold.
  Supports VaultV2's BluePublicAllocator to bring liquidity to the market before the borrow.
  Any excess token is used in the position if possible.
- `zeroExLeverageBundlesV1Delever` — swap collateral for loan assets through 0x and repay debt with the proceeds; either a chosen amount of collateral is sold, or a chosen amount of loan assets is bought.
  Any excess token is used in the position if possible.
- `zeroExLeverageBundlesV1Close` — repay the full debt by swapping collateral through 0x; either a chosen amount of loan token is bought, or all of the collateral is sold.
  Any excess token is transferred to the user.

## Changelog

Changes between versions and source code of all versions are listed in the [CHANGELOG](./CHANGELOG.md).

## Developers

Compilation, testing and formatting are done with [forge](https://book.getfoundry.sh/getting-started/installation).

Formal verification of the bundles is done with the [Certora Prover](https://www.certora.com/prover).
See the [Certora README](./certora/README.md) for the full list of verified properties and the modeling assumptions they rely on.

## Audits

Audits can be found in the [audits](./audits/) folder.

## Licenses

`MidnightBundlesV2`, `MidnightTakeRollingBundlesV1`, `BlueBundlesV1`, `ZeroExLeverageBundlesV1`, `VaultBundlesV1`, and `VaultExitBundlesV1` are licensed under `BUSL-1.1` (see [LICENSE](./LICENSE)).

All other files authored for this repository, including interfaces, libraries, tests, and formal verification, are under `MIT` (see [LICENSE-MIT](./LICENSE-MIT)).
