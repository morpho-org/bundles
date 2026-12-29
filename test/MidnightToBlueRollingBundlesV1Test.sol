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
import {MidnightToBlueRollingBundlesV1} from "../src/midnight-to-blue-rolling/MidnightToBlueRollingBundlesV1.sol";
import {
    IMidnightToBlueRollingBundlesV1
} from "../src/midnight-to-blue-rolling/interfaces/IMidnightToBlueRollingBundlesV1.sol";
import {OfferFill} from "../src/midnight/interfaces/IMidnightBundlesV2.sol";

contract MidnightToBlueRollingBundlesV1Test is TokenTest {
    uint256 internal constant ALL = type(uint256).max;
    address internal lender = makeAddr("lender");
    address internal borrower = makeAddr("borrower");
    address internal recipient = makeAddr("recipient");
    IMidnight internal midnight;
    IMorpho internal blue;
    MidnightToBlueRollingBundlesV1 internal bundles;
    ITestToken internal loan;
    ITestToken internal collateral;
    Market internal market;
    MarketParams internal blueMarket;
    uint256 internal collateralIndex = 1;
    uint256 internal collateralAssets = 200e18;
    uint256 internal referralFeePct;
    uint256 internal deadline;
    bytes32 internal id;
    Id internal blueId;
    address internal ratifier;

    function setUp() public {
        midnight = IMidnight(deployCode("Midnight"));
        blue = IMorpho(deployCode("Morpho.sol:Morpho", abi.encode(address(this))));
        bundles = new MidnightToBlueRollingBundlesV1(address(midnight), address(blue));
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
        blueMarket = MarketParams({
            loanToken: address(loan),
            collateralToken: address(collateral),
            oracle: oracle,
            irm: address(0),
            lltv: 0.8e18
        });
        deadline = block.timestamp;
        blueId = MarketParamsLib.id(blueMarket);
        blue.createMarket(blueMarket);

        deal(address(loan), lender, 2000e18);
        vm.startPrank(lender);
        midnight.setIsAuthorized(ratifier, true, lender);
        safeApprove(loan, address(midnight), ALL);
        safeApprove(loan, address(blue), ALL);
        blue.supply(blueMarket, 1000e18, 0, lender, "");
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

    function roll(uint256 target, uint256 maxBorrowAssets, bool repayEnabled, OfferFill[] memory fills) internal {
        bundles.midnightToBlueRollingBundlesV1Roll(
            market,
            blueMarket,
            target,
            maxBorrowAssets,
            repayEnabled,
            fills,
            collateralIndex,
            collateralAssets,
            referralFeePct,
            recipient,
            deadline
        );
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
        deadline = vm.getBlockTimestamp();
        vm.prank(borrower);
        roll(ALL, 100e18, true, new OfferFill[](0));
        assertRoll(0, 100e18, 200e18);
    }

    function testFuzzPrimaryGranular(uint256 assets) public {
        openMidnight();
        collateralAssets = bound(assets, 63e18, 137e18);
        vm.prank(borrower);
        roll(50e18, 50e18, true, new OfferFill[](0));
        assertRoll(50e18, 50e18, collateralAssets);
    }

    function testZeroCollateralReverts() public {
        openMidnight();
        collateralAssets = 0;
        vm.prank(borrower);
        vm.expectRevert(bytes("zero assets"));
        roll(ALL, 100e18, true, new OfferFill[](0));
        assertRoll(100e18, 0, 0);
    }

    function testUnhealthyRollRevertsAtomically() public {
        openMidnight();
        vm.startPrank(borrower);
        vm.expectRevert();
        roll(50e18, ALL, true, new OfferFill[](0));
        collateralAssets = 1;
        vm.expectRevert();
        roll(ALL, ALL, true, new OfferFill[](0));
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
        collateralAssets = 150e18 + 1;
        vm.prank(borrower);
        roll(ALL, 50e18, false, fills);
        assertRoll(0, 50e18, 150e18 + 1);
    }

    function testRepayUnusedBudget() public {
        openMidnight();
        OfferFill[] memory fills = new OfferFill[](1);
        fills[0].offer = offer(false, 100e18, 2);
        fills[0].units = ALL;
        vm.prank(borrower);
        roll(ALL, ALL, false, fills);
        assertRoll(0, 50e18, 200e18);
        assertEq(blue.position(blueId, borrower).borrowShares, 50e18 * 1e6);
    }

    function testSkipOverBudgetOfferWithDonation() public {
        openMidnight();
        deal(address(loan), address(bundles), 50e18);
        OfferFill[] memory fills = new OfferFill[](2);
        fills[0].offer = offer(false, 100e18, 2);
        fills[0].offer.tick = MAX_TICK;
        fills[0].units = ALL;
        fills[1].offer = offer(false, 100e18, 3);
        fills[1].units = ALL;
        vm.prank(borrower);
        roll(ALL, 50e18, false, fills);
        assertEq(loan.balanceOf(address(bundles)), 50e18);
        assertEq(midnight.debt(id, borrower), 0);
        assertEq(blue.market(blueId).totalBorrowAssets, 50e18);
    }

    function testFreeAssetCappedOffer() public {
        openMidnight();
        OfferFill[] memory fills = new OfferFill[](1);
        fills[0].offer = offer(false, 0, 2);
        fills[0].offer.maxAssets = 1;
        fills[0].offer.tick = 0;
        fills[0].units = ALL;
        vm.prank(borrower);
        roll(ALL, 0, false, fills);
        assertRoll(0, 0, 200e18);
    }

    function testSkipAboveParBeforeFallback() public {
        openMidnight();
        midnight.setFeeSetter(address(this));
        midnight.setMarketSettlementFee(id, 3, 0.0001e18);
        OfferFill[] memory fills = new OfferFill[](1);
        fills[0].offer = offer(false, 50e18, 2);
        fills[0].offer.tick = MAX_TICK;
        fills[0].units = ALL;

        vm.prank(borrower);
        roll(ALL, 100e18, true, fills);
        assertRoll(0, 100e18, 200e18);
    }

    function testSkipAboveParBeforeCheaperOffer() public {
        openMidnight();
        midnight.setFeeSetter(address(this));
        midnight.setMarketSettlementFee(id, 3, 0.0001e18);
        OfferFill[] memory fills = new OfferFill[](2);
        fills[0].offer = offer(false, 50e18, 2);
        fills[0].offer.tick = MAX_TICK;
        fills[0].units = ALL;
        fills[1].offer = offer(false, 100e18, 3);
        fills[1].units = ALL;

        vm.prank(borrower);
        roll(ALL, 100e18, false, fills);
        assertRoll(0, 50.01e18, 200e18);
    }

    function testTakeAtPar() public {
        openMidnight();
        OfferFill[] memory fills = new OfferFill[](1);
        fills[0].offer = offer(false, 100e18, 2);
        fills[0].offer.tick = MAX_TICK;
        fills[0].units = ALL;

        vm.prank(borrower);
        roll(ALL, 100e18, false, fills);
        assertRoll(0, 100e18, 200e18);
    }

    function testSecondaryFallbackAndFee() public {
        openMidnight();
        OfferFill[] memory fills = new OfferFill[](1);
        fills[0].offer = offer(false, 20e18, 2);
        fills[0].units = ALL;
        referralFeePct = 0.1e18;
        vm.startPrank(borrower);
        vm.expectRevert(IMidnightToBlueRollingBundlesV1.OutOfOffers.selector);
        roll(ALL, 100e18, false, fills);
        vm.expectRevert(IMidnightToBlueRollingBundlesV1.BorrowAssetsTooHigh.selector);
        roll(ALL, 100e18 - 1, true, fills);
        assertRoll(100e18, 0, 0);
        roll(ALL, 100e18, true, fills);
        vm.stopPrank();
        assertEq(loan.balanceOf(recipient), 10e18);
        assertRoll(0, 100e18, 200e18);
    }

    function testInvalidInputs() public {
        openMidnight();
        vm.startPrank(borrower);
        vm.expectRevert(IMidnightToBlueRollingBundlesV1.InvalidUnits.selector);
        roll(100e18 + 1, ALL, true, new OfferFill[](0));
        OfferFill[] memory fills = new OfferFill[](1);
        fills[0].offer = offer(true, 100e18, 2);
        vm.expectRevert(IMidnightToBlueRollingBundlesV1.InconsistentSide.selector);
        roll(ALL, ALL, true, fills);
        fills[0].offer.buy = false;
        fills[0].offer.market.maturity++;
        vm.expectRevert(IMidnightToBlueRollingBundlesV1.InconsistentMarket.selector);
        roll(ALL, ALL, true, fills);
        collateralIndex = 0;
        vm.expectRevert(IMidnightToBlueRollingBundlesV1.InconsistentCollateralToken.selector);
        roll(ALL, ALL, true, new OfferFill[](0));
        blueMarket.loanToken = address(0);
        vm.expectRevert(IMidnightToBlueRollingBundlesV1.InconsistentLoanToken.selector);
        roll(ALL, ALL, true, new OfferFill[](0));
        deadline = 0;
        vm.expectRevert(IMidnightToBlueRollingBundlesV1.DeadlinePassed.selector);
        roll(ALL, ALL, true, new OfferFill[](0));
        vm.stopPrank();
    }

    function testUnauthorizedCallback() public {
        vm.expectRevert(IMidnightToBlueRollingBundlesV1.UnauthorizedCallback.selector);
        bundles.onMorphoSupplyCollateral(1, "");
    }
}
