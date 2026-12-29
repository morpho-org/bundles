// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {IMidnight, Market, Offer, CollateralParams} from "../lib/midnight/src/interfaces/IMidnight.sol";
import {MAX_TICK} from "../lib/midnight/src/libraries/TickLib.sol";
import {IMorpho, MarketParams, Id} from "../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {MarketParamsLib} from "../lib/morpho-blue/src/libraries/MarketParamsLib.sol";
import {ITestToken, TokenTest} from "./helpers/TokenTest.sol";
import {Oracle} from "../lib/midnight/test/helpers/Oracle.sol";
import {DummyRatifier} from "../lib/midnight/test/helpers/DummyRatifier.sol";
import {BlueMidnightRollingBundlesV1} from "../src/blue-midnight-rolling/BlueMidnightRollingBundlesV1.sol";
import {
    IBlueMidnightRollingBundlesV1,
    RollParams
} from "../src/blue-midnight-rolling/interfaces/IBlueMidnightRollingBundlesV1.sol";
import {OfferFill, CollateralTransfer} from "../src/midnight/interfaces/IMidnightBundlesV2.sol";

contract BlueMidnightRollingBundlesV1Test is TokenTest {
    uint256 internal constant ALL = type(uint256).max;
    address internal lender = makeAddr("lender");
    address internal borrower = makeAddr("borrower");
    address internal recipient = makeAddr("recipient");
    IMidnight internal midnight;
    IMorpho internal blue;
    BlueMidnightRollingBundlesV1 internal bundles;
    ITestToken internal loan;
    ITestToken internal collateral;
    Market internal market;
    RollParams internal roll;
    bytes32 internal id;
    Id internal blueId;
    address internal ratifier;

    function setUp() public {
        midnight = IMidnight(deployCode("Midnight"));
        blue = IMorpho(deployCode("Morpho.sol:Morpho", abi.encode(address(this))));
        bundles = new BlueMidnightRollingBundlesV1(address(midnight), address(blue));
        ratifier = address(new DummyRatifier());
        midnight.enableLltv(0.8e18);
        midnight.enableLiquidationCursor(0.25e18);
        blue.enableIrm(address(0));
        blue.enableLltv(0.8e18);

        loan = deployToken("loan");
        ITestToken other = deployToken("other");
        collateral = deployToken("collateral");
        if (address(other) > address(collateral)) (other, collateral) = (collateral, other);
        address oracle = address(new Oracle());
        market.loanToken = address(loan);
        market.chainId = block.chainid;
        market.midnight = address(midnight);
        market.maturity = block.timestamp + 30 days;
        market.collateralParams
            .push(CollateralParams({token: address(other), lltv: 0.8e18, liquidationCursor: 0.25e18, oracle: oracle}));
        market.collateralParams
            .push(
                CollateralParams({token: address(collateral), lltv: 0.8e18, liquidationCursor: 0.25e18, oracle: oracle})
            );
        id = midnight.touchMarket(market);
        roll.blueMarket = MarketParams({
            loanToken: address(loan),
            collateralToken: address(collateral),
            oracle: oracle,
            irm: address(0),
            lltv: 0.8e18
        });
        roll.collateral = CollateralTransfer({collateralIndex: 1, assets: ALL});
        roll.deadline = block.timestamp;
        roll.referralFeeRecipient = recipient;
        blueId = MarketParamsLib.id(roll.blueMarket);
        blue.createMarket(roll.blueMarket);

        deal(address(loan), lender, 2000e18);
        vm.startPrank(lender);
        midnight.setIsAuthorized(ratifier, true, lender);
        safeApprove(loan, address(midnight), ALL);
        safeApprove(loan, address(blue), ALL);
        blue.supply(roll.blueMarket, 1000e18, 0, lender, "");
        vm.stopPrank();

        deal(address(collateral), borrower, 200e18);
        vm.startPrank(borrower);
        midnight.setIsAuthorized(address(bundles), true, borrower);
        blue.setAuthorization(address(bundles), true);
        safeApprove(collateral, address(midnight), ALL);
        safeApprove(collateral, address(blue), ALL);
        vm.stopPrank();
    }

    function offer(bool buy, uint128 units, uint256 group) internal view returns (Offer memory result) {
        result.market = market;
        result.maker = lender;
        result.buy = buy;
        result.maxUnits = units;
        result.group = bytes32(group);
        result.tick = buy ? MAX_TICK : MAX_TICK / 2;
        result.expiry = market.maturity;
        result.ratifier = ratifier;
        if (!buy) result.receiverIfMakerIsSeller = lender;
        result.reduceOnly = !buy;
    }

    function openMidnight() internal {
        vm.startPrank(borrower);
        midnight.supplyCollateral(market, 1, 200e18, borrower);
        midnight.take(offer(true, 100e18, 1), "", 100e18, borrower, borrower, address(0), "");
        vm.stopPrank();
    }

    function assertRoll(uint256 midnightDebt, uint256 blueDebt, uint256 blueCollateral) internal view {
        assertEq(midnight.debt(id, borrower), midnightDebt);
        assertEq(midnight.collateral(id, borrower, 1), 200e18 - blueCollateral);
        assertEq(blue.position(blueId, borrower).collateral, blueCollateral);
        assertEq(blue.market(blueId).totalBorrowAssets, blueDebt);
        assertEq(loan.balanceOf(address(bundles)), 0);
        assertEq(collateral.balanceOf(address(bundles)), 0);
    }

    function testPrimaryFullAfterMaturity() public {
        openMidnight();
        vm.warp(market.maturity + 1);
        roll.deadline = vm.getBlockTimestamp();
        vm.prank(borrower);
        bundles.blueMidnightRollingBundlesV1RollToBlueWithRepay(market, roll, ALL, 100e18);
        assertRoll(0, 100e18, 200e18);
    }

    function testFuzzPrimaryGranular(uint256 assets) public {
        openMidnight();
        roll.collateral.assets = bound(assets, 63e18, 137e18);
        vm.prank(borrower);
        bundles.blueMidnightRollingBundlesV1RollToBlueWithRepay(market, roll, 50e18, 50e18);
        assertRoll(50e18, 50e18, roll.collateral.assets);
    }

    function testZeroCollateralUsesExistingBluePosition() public {
        openMidnight();
        vm.startPrank(borrower);
        roll.collateral.assets = 130e18;
        bundles.blueMidnightRollingBundlesV1RollToBlueWithRepay(market, roll, 50e18, 50e18);
        roll.collateral.assets = 0;
        bundles.blueMidnightRollingBundlesV1RollToBlueWithRepay(market, roll, ALL, 50e18);
        vm.stopPrank();
        assertRoll(0, 100e18, 130e18);
    }

    function testUnhealthyRollRevertsAtomically() public {
        openMidnight();
        vm.startPrank(borrower);
        vm.expectRevert();
        bundles.blueMidnightRollingBundlesV1RollToBlueWithRepay(market, roll, 50e18, ALL);
        roll.collateral.assets = 1;
        vm.expectRevert();
        bundles.blueMidnightRollingBundlesV1RollToBlueWithRepay(market, roll, ALL, ALL);
        vm.stopPrank();
        assertRoll(100e18, 0, 0);
    }

    function testSecondaryMultiFill() public {
        openMidnight();
        OfferFill[] memory fills = new OfferFill[](3);
        fills[0].offer = offer(false, 100e18, 2);
        fills[0].units = ALL;
        fills[0].offer.start = block.timestamp + 1;
        fills[1].offer = offer(false, 50e18, 3);
        fills[1].units = 40e18;
        fills[2].offer = offer(false, 60e18, 4);
        fills[2].units = ALL;
        vm.prank(borrower);
        bundles.blueMidnightRollingBundlesV1RollToBlueWithBuy(market, roll, ALL, 50e18, fills, false);
        assertRoll(0, 50e18, 200e18);
    }

    function testSecondaryFallbackAndFee() public {
        openMidnight();
        OfferFill[] memory fills = new OfferFill[](1);
        fills[0].offer = offer(false, 20e18, 2);
        fills[0].units = ALL;
        roll.referralFeePct = 0.1e18;
        vm.startPrank(borrower);
        vm.expectRevert(IBlueMidnightRollingBundlesV1.OutOfOffers.selector);
        bundles.blueMidnightRollingBundlesV1RollToBlueWithBuy(market, roll, ALL, 100e18, fills, false);
        vm.expectRevert(IBlueMidnightRollingBundlesV1.BorrowAssetsTooHigh.selector);
        bundles.blueMidnightRollingBundlesV1RollToBlueWithBuy(market, roll, ALL, 100e18 - 1, fills, true);
        assertRoll(100e18, 0, 0);
        bundles.blueMidnightRollingBundlesV1RollToBlueWithBuy(market, roll, ALL, 100e18, fills, true);
        vm.stopPrank();
        assertEq(loan.balanceOf(recipient), 10e18);
        assertRoll(0, 100e18, 200e18);
    }

    function testInvalidInputs() public {
        openMidnight();
        vm.startPrank(borrower);
        vm.expectRevert(IBlueMidnightRollingBundlesV1.InvalidUnits.selector);
        bundles.blueMidnightRollingBundlesV1RollToBlueWithRepay(market, roll, 100e18 + 1, ALL);
        roll.collateral.collateralIndex = 0;
        vm.expectRevert(IBlueMidnightRollingBundlesV1.InconsistentCollateralToken.selector);
        bundles.blueMidnightRollingBundlesV1RollToBlueWithRepay(market, roll, ALL, ALL);
        roll.blueMarket.loanToken = address(0);
        vm.expectRevert(IBlueMidnightRollingBundlesV1.InconsistentLoanToken.selector);
        bundles.blueMidnightRollingBundlesV1RollToBlueWithRepay(market, roll, ALL, ALL);
        roll.deadline = 0;
        vm.expectRevert(IBlueMidnightRollingBundlesV1.DeadlinePassed.selector);
        bundles.blueMidnightRollingBundlesV1RollToBlueWithRepay(market, roll, ALL, ALL);
        vm.stopPrank();
    }

    function testUnauthorizedCallbacks() public {
        vm.expectRevert(IBlueMidnightRollingBundlesV1.UnauthorizedCallback.selector);
        midnight.repay(market, 0, address(this), address(bundles), "");
        vm.expectRevert(IBlueMidnightRollingBundlesV1.UnauthorizedCallback.selector);
        bundles.onMorphoFlashLoan(1, "");
    }
}
