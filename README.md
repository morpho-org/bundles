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

### [MidnightAdapterBundlesV1](src/midnight-adapter/MidnightAdapterBundlesV1.sol)

If a vault that has the bundle as an allocator also has custom adapters, each one that checks the vault's allocator list for `take()` or `setConsumed()` must return that vault from `parentVault()`, even if that adapter is never used through the bundle.

Maker-side:

- `midnightAdapterBundlesV1CancelAndMake` — cancel, post or replace the MidnightAdapter's offers in a single transaction.

Both the caller and the bundle must be allocators of the adapter's parent vault. No Midnight authorization is needed.
Supports `MidnightAdapterPriceRatifierV1` and `MidnightAdapterRateRatifierV1`. The adapter must enable the selected sub-ratifier before the offers can be taken.
The payload is logged as provided and is not checked against the root.

Taker-side:

Takes Midnight offers for a Vault V2 through its MidnightAdapter, with slippage protection.
Offers whose take reverts are skipped.

- `midnightAdapterBundlesV1BuyWithUnitsTarget` — buy a target number of units for the vault across offers.
- `midnightAdapterBundlesV1BuyWithAssetsTarget` — buy credit for the vault with a target loan-asset amount across offers.
- `midnightAdapterBundlesV1SellWithUnitsTarget` — sell a target number of units (or all of the adapter's credit in the market), filling it first by withdrawing credit and then across offers.
- `midnightAdapterBundlesV1SellWithAssetsTarget` — sell credit for a target loan-asset amount, filling it first by withdrawing credit and then across offers.

Both the caller and the bundle must be allocators of the vault.
Nothing is authorized on Midnight and no token approval is needed: the vault pays and receives through the adapter.

Orders may leave up to a maximum unfilled amount (zero for "fill-or-kill").
Slippage is bounded by an average price of assets per unit.

Withdrawing credit (only) can be done through the sell functions with a nonzero target and an empty `offerFills` array.
The bundle withdraws through `VaultV2.deallocate`.

### [MidnightToBlueRollingBundlesV1](src/midnight-to-blue-rolling/MidnightToBlueRollingBundlesV1.sol)

Roll the caller's debt from Midnight to Blue with the same loan token. Authorize the bundle on both protocols first.
Choose the Midnight collateral index matching Blue's collateral token and an amount independently of the debt.
Pass the exact positive amount, including for a full withdrawal. Both positions must remain healthy.

Use `midnightToBlueRollingBundlesV1Roll` with an empty offer list and `repayEnabled` to repay at face value.
Pass sell offers to buy back debt first. The bundle skips offers whose buyer price exceeds par after settlement fees. If the offers fall short, `repayEnabled` allows repayment of the remainder at par.
Blue credits the requested collateral before collecting it. The bundle borrows `maxBorrowAssets` up front, skips offers
that exceed the remaining budget including fees, repays unused assets to Blue and withdraws the collateral from Midnight once.
The user needs borrowing capacity for the full budget. Blue rounds borrow shares up and repayment shares down.
Set `maxBorrowAssets` to `type(uint256).max` for par plus the referral fee, and `targetUnits` to `type(uint256).max` for all debt.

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

`MidnightBundlesV2`, `MidnightAdapterBundlesV1`, `BlueBundlesV1`, `ZeroExLeverageBundlesV1`, `VaultBundlesV1`, `VaultExitBundlesV1`, and the Blue–Midnight rolling bundles are licensed under `BUSL-1.1` (see [LICENSE](./LICENSE)).

All other files authored for this repository, including interfaces, libraries, tests, and formal verification, are under `MIT` (see [LICENSE-MIT](./LICENSE-MIT)).
