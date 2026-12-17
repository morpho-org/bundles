// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {ITestToken, TokenTest} from "../helpers/TokenTest.sol";
import {WETHMock} from "../helpers/WETHMock.sol";
import {BlueBundlesV1} from "../../src/blue/BlueBundlesV1.sol";
import {SignedAuthorization, PublicAllocations} from "../../src/blue/interfaces/IBlueBundlesV1.sol";
import {TokenPermit, PermitKind} from "../../src/libraries/TokenLib.sol";
import {IMorpho, MarketParams} from "../../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {MarketParamsLib} from "../../lib/morpho-blue/src/libraries/MarketParamsLib.sol";
import {ORACLE_PRICE_SCALE} from "../../lib/morpho-blue/src/libraries/ConstantsLib.sol";
import {OracleMock} from "../../lib/morpho-blue/src/mocks/OracleMock.sol";

/// @dev Spec tests: full production flows of BlueBundlesV1, which only check that nothing reverts. Changes to this file require a human review.
contract BlueBundlesV1IntegrationTest is TokenTest {
    using MarketParamsLib for MarketParams;

    uint256 internal constant SUPPLY_ASSETS = 1000e18;
    uint256 internal constant COLLATERAL = 20e18;
    uint256 internal constant ASSETS = 10e18;

    address internal owner = makeAddr("owner");
    address internal supplier = makeAddr("supplier");
    address internal user = makeAddr("user");

    IMorpho internal morpho;
    BlueBundlesV1 internal bundles;
    ITestToken internal loanToken;
    ITestToken internal collateralToken;
    /// @dev The market the user acts on.
    MarketParams internal marketParams;
    /// @dev The destination of the migration.
    MarketParams internal destMarketParams;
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
        morpho.createMarket(marketParams);
        morpho.createMarket(destMarketParams);
        nativeLoanMarketParams = MarketParams({
            loanToken: address(new WETHMock()),
            collateralToken: address(collateralToken),
            oracle: address(oracle),
            irm: address(0),
            lltv: 0.8e18
        });
        morpho.createMarket(nativeLoanMarketParams);

        deal(address(loanToken), supplier, 2 * SUPPLY_ASSETS);
        vm.startPrank(supplier);
        safeApprove(loanToken, address(morpho), 2 * SUPPLY_ASSETS);
        morpho.supply(marketParams, SUPPLY_ASSETS, 0, supplier, "");
        morpho.supply(destMarketParams, SUPPLY_ASSETS, 0, supplier, "");
        vm.stopPrank();

        bundles = new BlueBundlesV1(address(morpho), address(0));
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

    function testSupplyCollateralAndBorrow() public {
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
            reallocations: new PublicAllocations[](0),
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

    function testMigrateBorrowPosition() public {
        testSupplyCollateralAndBorrow();
        SignedAuthorization memory noSignedAuthorization;
        // Already authorized from testSupplyCollateralAndBorrow.
        vm.prank(user);
        bundles.blueBundlesV1MigrateBorrowPosition({
            sourceMarketParams: marketParams,
            destMarketParams: destMarketParams,
            maxLtv: 0.9e18,
            signedAuthorization: noSignedAuthorization,
            reallocations: new PublicAllocations[](0),
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
    }

    /// @dev Wrap ETH on supply, then repay the full debt with 1 ETH extra to exercise the native refund.
    function testSupplyNativeRefund() public {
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

        marketParams = nativeLoanMarketParams;
        testSupplyCollateralAndBorrow();

        SignedAuthorization memory noSignedAuthorization;
        uint256 maxRepayAssets = ASSETS + 1 ether;
        vm.deal(user, maxRepayAssets);
        vm.prank(user);
        bundles.blueBundlesV1RepayAndWithdrawCollateral{value: maxRepayAssets}({
            marketParams: nativeLoanMarketParams,
            repayAssets: 0,
            repayShares: type(uint256).max,
            maxRepayAssets: maxRepayAssets,
            collateralAssets: COLLATERAL,
            maxLtv: 0.8e18,
            loanTokenPermit: TokenPermit({kind: PermitKind.None, data: ""}),
            signedAuthorization: noSignedAuthorization,
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
    }
}
