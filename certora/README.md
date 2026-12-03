This folder contains the verification of the bundle contracts using CVL, Certora's Verification Language.

Each spec verifies a bundler against its underlying protocol; see the repository [`README`](../README.md) and the individual bundler sources under [`src/`](../src) for the contracts themselves.

# Verified properties

## No third party pull

`NoThirdPartyPull` is the shared rule that bundles only pull tokens from `msg.sender`.
`NoThirdPartyPullVault` also checks that vault withdrawals and redemptions only use ERC-4626 shares owned by `msg.sender`.
`NoThirdPartyPullVaultExit` checks that same ownership requirement for withdrawals, including through Blue callbacks reached from the entrypoints.
`NoThirdPartyPullMidnight` extends the shared rule to Midnight's take and repay callbacks.
`NoThirdPartyPullBlue` and `NoThirdPartyPullLeverage` check callbacks through the entrypoints that trigger them and prove that each bundler only borrows and withdraws collateral on Blue on behalf of `msg.sender`.
`NoThirdPartyPullBlue` also checks that the bundler only withdraws supplied assets on behalf of `msg.sender`.
