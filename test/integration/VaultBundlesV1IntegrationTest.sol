// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {ITestToken, TokenTest} from "../helpers/TokenTest.sol";
import {WETHMock} from "../helpers/WETHMock.sol";
import {VaultBundlesV1} from "../../src/vault/VaultBundlesV1.sol";
import {Permit} from "../../src/vault/interfaces/IVaultBundlesV1.sol";
import {TokenPermit, PermitKind} from "../../src/libraries/TokenLib.sol";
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

/// @dev Spec tests: full production flows of VaultBundlesV1, which only check that nothing reverts. Changes to this file require a human review.
contract VaultBundlesV1IntegrationTest is TokenTest {
    using MarketParamsLib for MarketParams;

    uint256 internal constant ASSETS = 1000e18;

    address internal owner = makeAddr("owner");
    address internal curator = makeAddr("curator");
    address internal allocator = makeAddr("allocator");
    address internal user = makeAddr("user");

    IMetaMorpho internal vaultV1;
    IVaultV2 internal vaultV2;
    /// @dev A Vault V2 of the wrapped-native token, which keeps its assets idle.
    IVaultV2 internal nativeVaultV2;
    VaultBundlesV1 internal bundles;
    ITestToken internal loanToken;

    function setUp() public {
        IMorpho morpho = IMorpho(deployCode("Morpho.sol:Morpho", abi.encode(owner)));
        loanToken = deployToken("loan");
        OracleMock oracle = new OracleMock();
        oracle.setPrice(ORACLE_PRICE_SCALE);
        vm.startPrank(owner);
        morpho.enableIrm(address(0));
        morpho.enableLltv(0.8e18);
        vm.stopPrank();
        MarketParams memory marketParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(deployToken("collateral")),
            oracle: address(oracle),
            irm: address(0),
            lltv: 0.8e18
        });
        morpho.createMarket(marketParams);

        // Vault V1, supplying deposits to the market.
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

        // Vault V2, with the market as liquidity market.
        IVaultV2Factory vaultFactory = IVaultV2Factory(deployCode("VaultV2Factory.sol:VaultV2Factory"));
        vaultV2 = IVaultV2(vaultFactory.createVaultV2(owner, address(loanToken), bytes32(0)));
        nativeVaultV2 = IVaultV2(vaultFactory.createVaultV2(owner, address(new WETHMock()), bytes32(0)));
        vm.prank(owner);
        vaultV2.setCurator(curator);
        address adapter = IMorphoMarketV1AdapterV2Factory(
                deployCode(
                    "MorphoMarketV1AdapterV2Factory.sol:MorphoMarketV1AdapterV2Factory",
                    abi.encode(address(morpho), address(0))
                )
            )
            .createMorphoMarketV1AdapterV2(address(vaultV2));
        _submitAndSet(abi.encodeCall(IVaultV2.setIsAllocator, (allocator, true)));
        _submitAndSet(abi.encodeCall(IVaultV2.addAdapter, (adapter)));
        _increaseCaps(abi.encode("this", adapter));
        _increaseCaps(abi.encode("collateralToken", marketParams.collateralToken));
        _increaseCaps(abi.encode("this/marketParams", adapter, marketParams));
        vm.startPrank(allocator);
        vaultV2.setMaxRate(MAX_MAX_RATE);
        vaultV2.setLiquidityAdapterAndData(adapter, abi.encode(marketParams));
        vm.stopPrank();

        bundles = new VaultBundlesV1();
    }

    function testDepositVaultV1() public {
        vm.startPrank(user);
        deal(address(loanToken), user, ASSETS);
        safeApprove(loanToken, address(bundles), ASSETS);
        bundles.vaultBundlesV1Deposit({
            vault: address(vaultV1),
            assets: ASSETS,
            maxSharePriceE27: type(uint256).max,
            assetPermit: TokenPermit({kind: PermitKind.None, data: ""}),
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
        vm.stopPrank();
    }

    function testDepositVaultV2() public {
        vm.startPrank(user);
        deal(address(loanToken), user, ASSETS);
        safeApprove(loanToken, address(bundles), ASSETS);
        bundles.vaultBundlesV1Deposit({
            vault: address(vaultV2),
            assets: ASSETS,
            maxSharePriceE27: type(uint256).max,
            assetPermit: TokenPermit({kind: PermitKind.None, data: ""}),
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
        vm.stopPrank();
    }

    /// @dev The only test of this file that sends native tokens: it is there to test the wrapping path.
    function testDepositNativeVaultV2() public {
        vm.deal(user, ASSETS);
        vm.prank(user);
        bundles.vaultBundlesV1Deposit{value: ASSETS}({
            vault: address(nativeVaultV2),
            assets: ASSETS,
            maxSharePriceE27: type(uint256).max,
            assetPermit: TokenPermit({kind: PermitKind.None, data: ""}),
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
    }

    function testWithdrawVaultV1() public {
        testDepositVaultV1();
        uint256 shares = vaultV1.balanceOf(user);
        Permit memory noSharesPermit;
        vm.startPrank(user);
        vaultV1.approve(address(bundles), shares);
        bundles.vaultBundlesV1Withdraw({
            vault: address(vaultV1),
            assets: 0,
            shares: shares,
            sharesPermit: noSharesPermit,
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
        vm.stopPrank();
    }

    function testWithdrawVaultV2() public {
        testDepositVaultV2();
        uint256 shares = vaultV2.balanceOf(user);
        Permit memory noSharesPermit;
        vm.startPrank(user);
        vaultV2.approve(address(bundles), shares);
        bundles.vaultBundlesV1Withdraw({
            vault: address(vaultV2),
            assets: 0,
            shares: shares,
            sharesPermit: noSharesPermit,
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
        vm.stopPrank();
    }

    function testMigrateVaultV1ToVaultV2() public {
        testDepositVaultV1();
        uint256 shares = vaultV1.balanceOf(user);
        Permit memory noSharesPermit;
        vm.startPrank(user);
        vaultV1.approve(address(bundles), shares);
        bundles.vaultBundlesV1Migrate({
            sourceVault: address(vaultV1),
            destVault: address(vaultV2),
            assetsWithdrawn: 0,
            sharesRedeemed: shares,
            destMaxSharePriceE27: type(uint256).max,
            sharesPermit: noSharesPermit,
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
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
