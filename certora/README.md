This folder contains the verification of the bundle contracts using CVL, Certora's Verification Language.

Each spec verifies a bundler against its underlying protocol; see the repository [`README`](../README.md) and the individual bundler sources under [`src/`](../src) for the contracts themselves.

# Verified properties

## No third party pull

`NoThirdPartyPull` proves that `BlueBundlesV1`, `MidnightBundlesV2`, `VaultBundlesV1` and `VaultExitBundlesV1` only pull tokens from, and only withdraw or redeem ERC-4626 shares of, `msg.sender`. `MidnightNoThirdPartyPull` extends it to the take and repay callbacks of Midnight, `VaultExitNoThirdPartyPull` checks the Blue callbacks through the entrypoints that trigger them, and `LeverageNoThirdPartyPull` does the same for `ZeroExLeverageBundlesV1`, also proving that it only borrows and withdraws collateral on Blue on behalf of `msg.sender`.
