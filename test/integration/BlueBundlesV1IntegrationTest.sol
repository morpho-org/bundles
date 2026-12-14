// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {ITestToken, TokenTest} from "../helpers/TokenTest.sol";
import {IBluePublicAllocatorConfig} from "../helpers/IBluePublicAllocatorConfig.sol";
import {WETHMock} from "../helpers/WETHMock.sol";
import {BlueBundlesV1} from "../../src/blue/BlueBundlesV1.sol";
import {SignedAuthorization, PublicAllocations} from "../../src/blue/interfaces/IBlueBundlesV1.sol";
import {TokenPermit, PermitKind} from "../../src/libraries/TokenLib.sol";
import {IMorpho, MarketParams} from "../../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {MarketParamsLib} from "../../lib/morpho-blue/src/libraries/MarketParamsLib.sol";
import {ORACLE_PRICE_SCALE} from "../../lib/morpho-blue/src/libraries/ConstantsLib.sol";
import {OracleMock} from "../../lib/morpho-blue/src/mocks/OracleMock.sol";
import {IVaultV2} from "../../lib/vault-v2/src/interfaces/IVaultV2.sol";
import {IVaultV2Factory} from "../../lib/vault-v2/src/interfaces/IVaultV2Factory.sol";
import {MAX_MAX_RATE, WAD} from "../../lib/vault-v2/src/libraries/ConstantsLib.sol";
import {
    IMorphoMarketV1AdapterV2Factory
} from "../../lib/vault-v2/src/adapters/interfaces/IMorphoMarketV1AdapterV2Factory.sol";

/// @dev Spec tests: full production flows of BlueBundlesV1, which only check that nothing reverts. Changes to this file require a human review.
contract BlueBundlesV1IntegrationTest is TokenTest {
    using MarketParamsLib for MarketParams;

    uint64 internal constant PENALTY = 0.01e18;
    uint256 internal constant VAULT_ASSETS = 1000e18;
    uint256 internal constant COLLATERAL = 20e18;
    uint256 internal constant ASSETS = 10e18;

    address internal owner = makeAddr("owner");
    address internal curator = makeAddr("curator");
    address internal allocator = makeAddr("allocator");
    address internal depositor = makeAddr("depositor");
    address internal user = makeAddr("user");

    IMorpho internal morpho;
    IVaultV2 internal vault;
    address internal adapter;
    BlueBundlesV1 internal bundles;
    ITestToken internal loanToken;
    ITestToken internal collateralToken;
    /// @dev The market the user acts on. It has no liquidity.
    MarketParams internal marketParams;
    /// @dev The destination of the migration. It has no liquidity.
    MarketParams internal destMarketParams;
    /// @dev The market that the vault's assets are allocated to.
    MarketParams internal vaultMarketParams;
    /// @dev A market with the wrapped-native token as loan token.
    MarketParams internal nativeLoanMarketParams;

    function setUp() public {
        morpho = IMorpho(deployCode("Morpho.sol:Morpho", abi.encode(owner)));
        loanToken = deployToken("loan");
        collateralToken = deployToken("collateral");
        OracleMock oracle = new OracleMock();
        oracle.setPrice(ORACLE_PRICE_SCALE);
        vm.startPrank(owner);
        morpho.enableIrm(address(0));
        morpho.enableLltv(0.8e18);
        morpho.enableLltv(0.9e18);
        morpho.enableLltv(0.95e18);
        vm.stopPrank();
        marketParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: address(oracle),
            irm: address(0),
            lltv: 0.8e18
        });
        destMarketParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: address(oracle),
            irm: address(0),
            lltv: 0.9e18
        });
        vaultMarketParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: address(oracle),
            irm: address(0),
            lltv: 0.95e18
        });
        morpho.createMarket(marketParams);
        morpho.createMarket(destMarketParams);
        morpho.createMarket(vaultMarketParams);
        nativeLoanMarketParams = MarketParams({
            loanToken: address(new WETHMock()),
            collateralToken: address(collateralToken),
            oracle: address(oracle),
            irm: address(0),
            lltv: 0.8e18
        });
        morpho.createMarket(nativeLoanMarketParams);

        IVaultV2Factory vaultFactory = IVaultV2Factory(deployCode("VaultV2Factory.sol:VaultV2Factory"));
        vault = IVaultV2(vaultFactory.createVaultV2(owner, address(loanToken), bytes32(0)));
        vm.prank(owner);
        vault.setCurator(curator);
        adapter = IMorphoMarketV1AdapterV2Factory(
                deployCode(
                    "MorphoMarketV1AdapterV2Factory.sol:MorphoMarketV1AdapterV2Factory",
                    abi.encode(address(morpho), address(0))
                )
            )
            .createMorphoMarketV1AdapterV2(address(vault));
        IBluePublicAllocatorConfig publicAllocator = IBluePublicAllocatorConfig(
            deployCode("BluePublicAllocator.sol:BluePublicAllocator", abi.encode(address(vaultFactory)))
        );
        _submitAndSet(abi.encodeCall(IVaultV2.setIsAllocator, (allocator, true)));
        _submitAndSet(abi.encodeCall(IVaultV2.setIsAllocator, (address(publicAllocator), true)));
        _submitAndSet(abi.encodeCall(IVaultV2.addAdapter, (adapter)));
        _increaseCaps(abi.encode("this", adapter));
        _increaseCaps(abi.encode("collateralToken", address(collateralToken)));
        _increaseCaps(abi.encode("this/marketParams", adapter, marketParams));
        _increaseCaps(abi.encode("this/marketParams", adapter, destMarketParams));
        _increaseCaps(abi.encode("this/marketParams", adapter, vaultMarketParams));
        vm.startPrank(allocator);
        vault.setMaxRate(MAX_MAX_RATE);
        publicAllocator.setIsActiveAdapter(address(vault), adapter, true);
        publicAllocator.setAbsoluteCap(address(vault), adapter, marketParams, type(uint128).max);
        publicAllocator.setAbsoluteCap(address(vault), adapter, destMarketParams, type(uint128).max);
        publicAllocator.setCanPullFromMarket(address(vault), adapter, vaultMarketParams, true);
        publicAllocator.setPenalty(address(vault), PENALTY);
        vm.stopPrank();

        deal(address(loanToken), depositor, VAULT_ASSETS);
        vm.startPrank(depositor);
        safeApprove(loanToken, address(vault), VAULT_ASSETS);
        vault.deposit(VAULT_ASSETS, depositor);
        vm.stopPrank();
        vm.prank(allocator);
        vault.allocate(adapter, abi.encode(vaultMarketParams), VAULT_ASSETS);

        bundles = new BlueBundlesV1(address(morpho), address(publicAllocator));
    }

    function testSupply() public {
        deal(address(loanToken), user, ASSETS);
        vm.startPrank(user);
        safeApprove(loanToken, address(bundles), ASSETS);
        bundles.blueBundlesV1Supply({
            marketParams: marketParams,
            assets: ASSETS,
            loanTokenPermit: TokenPermit({kind: PermitKind.None, data: ""}),
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
        vm.stopPrank();
    }

    function testWithdraw() public {
        testSupply();
        uint256 shares = morpho.position(marketParams.id(), user).supplyShares;
        vm.startPrank(user);
        SignedAuthorization memory noSignedAuthorization;
        morpho.setAuthorization(address(bundles), true);
        bundles.blueBundlesV1Withdraw({
            marketParams: marketParams,
            withdrawAssets: 0,
            withdrawShares: shares,
            signedAuthorization: noSignedAuthorization,
            reallocations: new PublicAllocations[](0),
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
        vm.stopPrank();
    }

    /// @dev The borrowed assets are reallocated from the vault's market.
    function testSupplyCollateralAndBorrow() public {
        PublicAllocations[] memory reallocations = new PublicAllocations[](1);
        reallocations[0] = PublicAllocations({
            vault: address(vault),
            adapter: adapter,
            marketParams: marketParams,
            fromIdle: false,
            sourceAdapter: adapter,
            sourceMarketParams: vaultMarketParams,
            assets: uint128(ASSETS),
            penalty: PENALTY
        });
        vm.startPrank(user);
        SignedAuthorization memory noSignedAuthorization;
        morpho.setAuthorization(address(bundles), true);
        deal(address(collateralToken), user, COLLATERAL);
        safeApprove(collateralToken, address(bundles), COLLATERAL);
        bundles.blueBundlesV1SupplyCollateralAndBorrow({
            marketParams: marketParams,
            collateralAssets: COLLATERAL,
            borrowAssets: ASSETS,
            maxLtv: 0.8e18,
            collateralPermit: TokenPermit({kind: PermitKind.None, data: ""}),
            signedAuthorization: noSignedAuthorization,
            reallocations: reallocations,
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
        vm.stopPrank();
    }

    function testRepayAndWithdrawCollateral() public {
        testSupplyCollateralAndBorrow();
        SignedAuthorization memory noSignedAuthorization;
        // Already authorized from testSupplyCollateralAndBorrow.
        vm.startPrank(user);
        deal(address(loanToken), user, ASSETS);
        safeApprove(loanToken, address(bundles), ASSETS);
        bundles.blueBundlesV1RepayAndWithdrawCollateral({
            marketParams: marketParams,
            repayAssets: 0,
            repayShares: type(uint256).max,
            maxRepayAssets: ASSETS,
            collateralAssets: COLLATERAL,
            maxLtv: 0.8e18,
            loanTokenPermit: TokenPermit({kind: PermitKind.None, data: ""}),
            signedAuthorization: noSignedAuthorization,
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
        vm.stopPrank();
    }

    /// @dev The assets borrowed on the destination market are reallocated from the vault's market.
    function testMigrateBorrowPosition() public {
        testSupplyCollateralAndBorrow();
        PublicAllocations[] memory reallocations = new PublicAllocations[](1);
        reallocations[0] = PublicAllocations({
            vault: address(vault),
            adapter: adapter,
            marketParams: destMarketParams,
            fromIdle: false,
            sourceAdapter: adapter,
            sourceMarketParams: vaultMarketParams,
            assets: uint128(2 * ASSETS),
            penalty: PENALTY
        });
        SignedAuthorization memory noSignedAuthorization;
        // Already authorized from testSupplyCollateralAndBorrow.
        vm.prank(user);
        bundles.blueBundlesV1MigrateBorrowPosition({
            sourceMarketParams: marketParams,
            destMarketParams: destMarketParams,
            maxLtv: 0.9e18,
            signedAuthorization: noSignedAuthorization,
            reallocations: reallocations,
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
    }

    /// @dev The only test of this file that sends native tokens: it is there to test the wrapping path.
    function testSupplyNative() public {
        vm.deal(user, ASSETS);
        vm.prank(user);
        bundles.blueBundlesV1Supply{value: ASSETS}({
            marketParams: nativeLoanMarketParams,
            assets: ASSETS,
            loanTokenPermit: TokenPermit({kind: PermitKind.None, data: ""}),
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
    }

    function _submitAndSet(bytes memory data) internal {
        vm.prank(curator);
        vault.submit(data);
        (bool success,) = address(vault).call(data);
        require(success);
    }

    function _increaseCaps(bytes memory idData) internal {
        _submitAndSet(abi.encodeCall(IVaultV2.increaseAbsoluteCap, (idData, type(uint128).max)));
        _submitAndSet(abi.encodeCall(IVaultV2.increaseRelativeCap, (idData, WAD)));
    }
}
