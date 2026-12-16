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

    uint256 internal constant VAULT_ASSETS = 1000e18;
    uint256 internal constant EXIT_ASSETS = VAULT_ASSETS / 2;

    address internal owner = makeAddr("owner");
    address internal curator = makeAddr("curator");
    address internal allocator = makeAddr("allocator");
    address internal user = makeAddr("user");
    address internal borrower = makeAddr("borrower");

    IMorpho internal morpho;
    IMetaMorpho internal vaultV1;
    IVaultV2 internal vaultV2;
    address internal adapter;
    VaultExitBundlesV1 internal bundles;
    ITestToken internal loanToken;
    ITestToken internal collateralToken;
    MarketParams internal marketParams;

    function setUp() public {
        morpho = IMorpho(deployCode("Morpho.sol:Morpho", abi.encode(owner)));
        loanToken = deployToken("loan");
        collateralToken = deployToken("collateral");
        OracleMock oracle = new OracleMock();
        oracle.setPrice(ORACLE_PRICE_SCALE);
        vm.startPrank(owner);
        morpho.enableIrm(address(0));
        morpho.enableLltv(0.8e18);
        vm.stopPrank();
        marketParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: address(oracle),
            irm: address(0),
            lltv: 0.8e18
        });
        morpho.createMarket(marketParams);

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
        vm.prank(allocator);
        vaultV2.setMaxRate(MAX_MAX_RATE);

        bundles = new VaultExitBundlesV1(address(morpho));
    }

    function testInKindRedemptionVaultV1() public {
        deal(address(loanToken), user, VAULT_ASSETS);
        vm.startPrank(user);
        safeApprove(loanToken, address(vaultV1), VAULT_ASSETS);
        vaultV1.deposit(VAULT_ASSETS, user);
        vm.stopPrank();
        _borrowAll();
        // Blue must hold the flash loaned assets.
        deal(address(loanToken), address(morpho), EXIT_ASSETS);

        MarketParams[] memory marketParamsList = new MarketParams[](1);
        marketParamsList[0] = marketParams;
        Permit memory noSharesPermit;
        vm.startPrank(user);
        vaultV1.approve(address(bundles), vaultV1.balanceOf(user));
        bundles.vaultExitBundlesV1InKindRedemptionVaultV1({
            vault: address(vaultV1),
            marketParamsList: marketParamsList,
            exitAssets: EXIT_ASSETS,
            sharesPermit: noSharesPermit,
            deadline: block.timestamp
        });
        vm.stopPrank();
    }

    function testInKindRedemptionVaultV2() public {
        deal(address(loanToken), user, VAULT_ASSETS);
        vm.startPrank(user);
        safeApprove(loanToken, address(vaultV2), VAULT_ASSETS);
        vaultV2.deposit(VAULT_ASSETS, user);
        vm.stopPrank();
        vm.prank(allocator);
        vaultV2.allocate(adapter, abi.encode(marketParams), VAULT_ASSETS);
        _borrowAll();
        // Blue must hold the force deallocated assets, which are withdrawn before the assets are actually supplied.
        deal(address(loanToken), address(morpho), EXIT_ASSETS * WAD / (WAD + vaultV2.forceDeallocatePenalty(adapter)));

        MarketParams[] memory marketParamsList = new MarketParams[](1);
        marketParamsList[0] = marketParams;
        Permit memory noSharesPermit;
        vm.startPrank(user);
        vaultV2.approve(address(bundles), vaultV2.balanceOf(user));
        bundles.vaultExitBundlesV1InKindRedemptionVaultV2({
            vault: address(vaultV2),
            adapter: adapter,
            marketParamsList: marketParamsList,
            exitAssets: EXIT_ASSETS,
            sharesPermit: noSharesPermit,
            deadline: block.timestamp
        });
        vm.stopPrank();
    }

    function testForceWithdrawVaultV2() public {
        uint256 idleAssets = 100e18;
        deal(address(loanToken), user, VAULT_ASSETS);
        vm.startPrank(user);
        safeApprove(loanToken, address(vaultV2), VAULT_ASSETS);
        vaultV2.deposit(VAULT_ASSETS, user);
        vm.stopPrank();
        vm.prank(allocator);
        vaultV2.allocate(adapter, abi.encode(marketParams), VAULT_ASSETS - idleAssets);

        Permit memory noSharesPermit;
        vm.startPrank(user);
        vaultV2.approve(address(bundles), vaultV2.balanceOf(user));
        bundles.vaultExitBundlesV1ForceWithdrawVaultV2({
            vault: address(vaultV2),
            adapter: adapter,
            exitAssets: EXIT_ASSETS,
            minSharePriceE27: 0,
            sharesPermit: noSharesPermit,
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
        vm.stopPrank();
    }

    /// @dev Exhaust the liquidity market before force deallocating from the other market.
    function testForceWithdrawVaultV2WithLiquidityAdapter() public {
        MarketParams memory liquidityMarket = marketParams;
        OracleMock oracle = new OracleMock();
        oracle.setPrice(ORACLE_PRICE_SCALE);
        liquidityMarket.oracle = address(oracle);
        morpho.createMarket(liquidityMarket);
        _increaseCaps(abi.encode("this/marketParams", adapter, liquidityMarket));

        deal(address(loanToken), user, VAULT_ASSETS);
        vm.startPrank(user);
        safeApprove(loanToken, address(vaultV2), VAULT_ASSETS);
        vaultV2.deposit(VAULT_ASSETS, user);
        vm.stopPrank();
        vm.startPrank(allocator);
        vaultV2.allocate(adapter, abi.encode(liquidityMarket), 100e18);
        vaultV2.allocate(adapter, abi.encode(marketParams), VAULT_ASSETS - 100e18);
        vaultV2.setLiquidityAdapterAndData(adapter, abi.encode(liquidityMarket));
        vm.stopPrank();

        Permit memory noSharesPermit;
        vm.startPrank(user);
        vaultV2.approve(address(bundles), vaultV2.balanceOf(user));
        bundles.vaultExitBundlesV1ForceWithdrawVaultV2({
            vault: address(vaultV2),
            adapter: adapter,
            exitAssets: EXIT_ASSETS,
            minSharePriceE27: 0,
            sharesPermit: noSharesPermit,
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
        vm.stopPrank();
    }

    function _borrowAll() internal {
        deal(address(collateralToken), borrower, 2 * VAULT_ASSETS);
        vm.startPrank(borrower);
        safeApprove(collateralToken, address(morpho), 2 * VAULT_ASSETS);
        morpho.supplyCollateral(marketParams, 2 * VAULT_ASSETS, borrower, "");
        morpho.borrow(marketParams, VAULT_ASSETS, 0, borrower, borrower);
        vm.stopPrank();
        require(
            morpho.market(marketParams.id()).totalSupplyAssets == morpho.market(marketParams.id()).totalBorrowAssets
        );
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
