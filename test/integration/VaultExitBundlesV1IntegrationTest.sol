// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {ITestToken, TokenTest} from "../helpers/TokenTest.sol";
import {VaultExitBundlesV1} from "../../src/vault-exit/VaultExitBundlesV1.sol";
import {Permit} from "../../src/vault-exit/interfaces/IVaultExitBundlesV1.sol";
import {IVaultV2} from "../../lib/vault-v2/src/interfaces/IVaultV2.sol";
import {IVaultV2Factory} from "../../lib/vault-v2/src/interfaces/IVaultV2Factory.sol";
import {MAX_MAX_RATE, WAD} from "../../lib/vault-v2/src/libraries/ConstantsLib.sol";
import {
    IMorphoMarketV1AdapterV2Factory
} from "../../lib/vault-v2/src/adapters/interfaces/IMorphoMarketV1AdapterV2Factory.sol";
import {IMetaMorpho} from "../../lib/metamorpho/src/interfaces/IMetaMorpho.sol";
import {IMorpho, MarketParams, Id} from "../../lib/metamorpho/lib/morpho-blue/src/interfaces/IMorpho.sol";
import {MarketParamsLib} from "../../lib/metamorpho/lib/morpho-blue/src/libraries/MarketParamsLib.sol";
import {ORACLE_PRICE_SCALE} from "../../lib/metamorpho/lib/morpho-blue/src/libraries/ConstantsLib.sol";
import {OracleMock} from "../../lib/metamorpho/lib/morpho-blue/src/mocks/OracleMock.sol";

/// @dev Spec tests: full production flows of VaultExitBundlesV1, which only check that nothing reverts. Changes to this file require a human review.
contract VaultExitBundlesV1IntegrationTest is TokenTest {
    using MarketParamsLib for MarketParams;

    uint256 internal constant ASSETS = 1000e18;

    address internal owner = makeAddr("owner");
    address internal curator = makeAddr("curator");
    address internal allocator = makeAddr("allocator");
    address internal user = makeAddr("user");
    address internal borrower = makeAddr("borrower");
    address internal otherSupplier = makeAddr("otherSupplier");

    IMorpho internal morpho;
    IMetaMorpho internal vaultV1;
    IVaultV2 internal vaultV2;
    address internal adapter;
    VaultExitBundlesV1 internal bundles;
    ITestToken internal loanToken;
    ITestToken internal collateralToken;
    /// @dev The market of both vaults.
    MarketParams internal marketParams;
    /// @dev Another market of the same loan token.
    MarketParams internal otherMarketParams;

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
        vm.stopPrank();
        marketParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: address(oracle),
            irm: address(0),
            lltv: 0.8e18
        });
        morpho.createMarket(marketParams);

        // Another market of the same loan token, so that Blue holds the assets of the in-kind redemptions.
        otherMarketParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: address(oracle),
            irm: address(0),
            lltv: 0.9e18
        });
        morpho.createMarket(otherMarketParams);
        deal(address(loanToken), otherSupplier, ASSETS);
        vm.startPrank(otherSupplier);
        safeApprove(loanToken, address(morpho), ASSETS);
        morpho.supply(otherMarketParams, ASSETS, 0, otherSupplier, "");
        vm.stopPrank();

        vaultV1 = IMetaMorpho(
            deployCode(
                "MetaMorpho.sol:MetaMorpho", abi.encode(owner, address(morpho), 1 days, address(loanToken), "V1", "V1")
            )
        );
        Id[] memory supplyQueue = new Id[](1);
        supplyQueue[0] = marketParams.id();
        vm.startPrank(owner);
        vaultV1.submitCap(marketParams, type(uint184).max);
        vm.warp(block.timestamp + 1 days);
        vaultV1.acceptCap(marketParams);
        vaultV1.setSupplyQueue(supplyQueue);
        vm.stopPrank();

        vaultV2 = IVaultV2(
            IVaultV2Factory(deployCode("VaultV2Factory.sol:VaultV2Factory"))
                .createVaultV2(owner, address(loanToken), bytes32(0))
        );
        vm.prank(owner);
        vaultV2.setCurator(curator);
        adapter = IMorphoMarketV1AdapterV2Factory(
                deployCode(
                    "MorphoMarketV1AdapterV2Factory.sol:MorphoMarketV1AdapterV2Factory",
                    abi.encode(address(morpho), address(0))
                )
            )
            .createMorphoMarketV1AdapterV2(address(vaultV2));
        _submitAndSet(abi.encodeCall(IVaultV2.setIsAllocator, (allocator, true)));
        _submitAndSet(abi.encodeCall(IVaultV2.addAdapter, (adapter)));
        _submitAndSet(abi.encodeCall(IVaultV2.setForceDeallocatePenalty, (adapter, 0.01e18)));
        _increaseCaps(abi.encode("this", adapter));
        _increaseCaps(abi.encode("collateralToken", address(collateralToken)));
        _increaseCaps(abi.encode("this/marketParams", adapter, marketParams));
        _increaseCaps(abi.encode("this/marketParams", adapter, otherMarketParams));
        vm.prank(allocator);
        vaultV2.setMaxRate(MAX_MAX_RATE);

        bundles = new VaultExitBundlesV1(address(morpho));
    }

    function testInKindRedemptionVaultV1() public {
        deal(address(loanToken), user, ASSETS);
        vm.startPrank(user);
        safeApprove(loanToken, address(vaultV1), ASSETS);
        vaultV1.deposit(ASSETS, user);
        vm.stopPrank();
        _borrowAll();

        MarketParams[] memory marketParamsList = new MarketParams[](1);
        marketParamsList[0] = marketParams;
        Permit memory noSharesPermit;
        vm.startPrank(user);
        vaultV1.approve(address(bundles), vaultV1.balanceOf(user));
        bundles.vaultExitBundlesV1InKindRedemptionVaultV1(
            address(vaultV1), marketParamsList, ASSETS / 2, noSharesPermit, block.timestamp
        );
        vm.stopPrank();
    }

    function testInKindRedemptionVaultV2() public {
        _depositAndAllocateVaultV2();
        _borrowAll();

        MarketParams[] memory marketParamsList = new MarketParams[](1);
        marketParamsList[0] = marketParams;
        Permit memory noSharesPermit;
        vm.startPrank(user);
        vaultV2.approve(address(bundles), vaultV2.balanceOf(user));
        bundles.vaultExitBundlesV1InKindRedemptionVaultV2(
            address(vaultV2), adapter, marketParamsList, ASSETS / 2, noSharesPermit, block.timestamp
        );
        vm.stopPrank();
    }

    /// @dev A quarter of the vault's assets is idle, a quarter is in its liquidity market, and half is in the other market.
    /// @dev The user exits three quarters: half is withdrawn without penalty, and the rest is force deallocated from the other market.
    function testForceWithdrawVaultV2() public {
        deal(address(loanToken), user, ASSETS);
        vm.startPrank(user);
        safeApprove(loanToken, address(vaultV2), ASSETS);
        vaultV2.deposit(ASSETS, user);
        vm.stopPrank();
        vm.startPrank(allocator);
        vaultV2.allocate(adapter, abi.encode(marketParams), ASSETS / 4);
        vaultV2.allocate(adapter, abi.encode(otherMarketParams), ASSETS / 2);
        vaultV2.setLiquidityAdapterAndData(adapter, abi.encode(marketParams));
        vm.stopPrank();

        Permit memory noSharesPermit;
        vm.startPrank(user);
        vaultV2.approve(address(bundles), vaultV2.balanceOf(user));
        bundles.vaultExitBundlesV1ForceWithdrawVaultV2(
            address(vaultV2), adapter, 3 * ASSETS / 4, 0, noSharesPermit, 0, address(0), block.timestamp
        );
        vm.stopPrank();
    }

    function _depositAndAllocateVaultV2() internal {
        deal(address(loanToken), user, ASSETS);
        vm.startPrank(user);
        safeApprove(loanToken, address(vaultV2), ASSETS);
        vaultV2.deposit(ASSETS, user);
        vm.stopPrank();
        vm.prank(allocator);
        vaultV2.allocate(adapter, abi.encode(marketParams), ASSETS);
    }

    /// @dev Makes the vaults' market illiquid.
    function _borrowAll() internal {
        deal(address(collateralToken), borrower, 2 * ASSETS);
        vm.startPrank(borrower);
        safeApprove(collateralToken, address(morpho), 2 * ASSETS);
        morpho.supplyCollateral(marketParams, 2 * ASSETS, borrower, "");
        morpho.borrow(marketParams, ASSETS, 0, borrower, borrower);
        vm.stopPrank();
    }

    function _submitAndSet(bytes memory data) internal {
        vm.prank(curator);
        vaultV2.submit(data);
        (bool success,) = address(vaultV2).call(data);
        require(success);
    }

    function _increaseCaps(bytes memory idData) internal {
        _submitAndSet(abi.encodeCall(IVaultV2.increaseAbsoluteCap, (idData, type(uint128).max)));
        _submitAndSet(abi.encodeCall(IVaultV2.increaseRelativeCap, (idData, WAD)));
    }
}
