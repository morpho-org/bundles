// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {IMidnight, Market, Offer, CollateralParams} from "../lib/midnight/src/interfaces/IMidnight.sol";
import {IrmMock} from "../lib/morpho-blue/src/mocks/IrmMock.sol";
import {maxSettlementFee} from "../lib/midnight/src/libraries/ConstantsLib.sol";
import {MAX_TICK} from "../lib/midnight/src/libraries/TickLib.sol";
import {IMorpho, MarketParams, Id} from "../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {MarketParamsLib} from "../lib/morpho-blue/src/libraries/MarketParamsLib.sol";
import {ITestToken, TokenTest} from "./helpers/TokenTest.sol";
import {Oracle} from "../lib/midnight/test/helpers/Oracle.sol";
import {DummyRatifier} from "../lib/midnight/test/helpers/DummyRatifier.sol";
import {BlueToMidnightRollingBundlesV1} from "../src/blue-to-midnight-rolling/BlueToMidnightRollingBundlesV1.sol";
import {
    IBlueToMidnightRollingBundlesV1
} from "../src/blue-to-midnight-rolling/interfaces/IBlueToMidnightRollingBundlesV1.sol";
import {OfferFill} from "../src/midnight/interfaces/IMidnightBundlesV2.sol";

contract BlueToMidnightRollingBundlesV1Test is TokenTest {
    uint256 internal constant ALL = type(uint256).max;
    address internal lender = makeAddr("lender");
    address internal borrower = makeAddr("borrower");
    address internal recipient = makeAddr("recipient");
    IMidnight internal midnight;
    IMorpho internal blue;
    BlueToMidnightRollingBundlesV1 internal bundles;
    ITestToken internal loan;
    ITestToken internal collateral;
    Market internal market;
    MarketParams internal blueMarket;
    uint256 internal collateralAssets = 200e18;
    uint256 internal referralFeePct;
    uint256 internal deadline;
    bytes32 internal id;
    Id internal blueId;
    address internal ratifier;

    function setUp() public {
        midnight = IMidnight(deployCode("Midnight"));
        blue = IMorpho(deployCode("Morpho.sol:Morpho", abi.encode(address(this))));
        bundles = new BlueToMidnightRollingBundlesV1(address(midnight), address(blue));
        ratifier = address(new DummyRatifier());
        midnight.enableLltv(0.8e18);
        midnight.enableLiquidationCursor(0.25e18);
        address irm = address(new IrmMock());
        blue.enableIrm(irm);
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
            loanToken: address(loan), collateralToken: address(collateral), oracle: oracle, irm: irm, lltv: 0.8e18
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
        safeApprove(collateral, address(blue), ALL);
        vm.stopPrank();
    }

    function offer(uint128 units, uint256 group) internal view returns (Offer memory result) {
        result.market = market;
        result.maker = lender;
        result.buy = true;
        result.maxUnits = units;
        result.group = bytes32(group);
        result.tick = MAX_TICK;
        result.expiry = market.maturity;
        result.ratifier = ratifier;
    }

    function assertRoll(uint256 midnightDebt, uint256 blueDebt, uint256 blueCollateral) internal view {
        assertEq(midnight.debt(id, borrower), midnightDebt);
        assertEq(midnight.collateral(id, borrower, 1), 200e18 - blueCollateral);
        assertEq(blue.position(blueId, borrower).collateral, blueCollateral);
        assertEq(blue.market(blueId).totalBorrowAssets, blueDebt);
        assertEq(loan.balanceOf(address(bundles)), 0);
        assertEq(collateral.balanceOf(address(bundles)), 0);
    }

    function roll(uint256 repayAssets, uint256 repayShares, uint256 maxUnits, OfferFill[] memory fills) internal {
        bundles.blueToMidnightRollingBundlesV1Roll(
            market,
            blueMarket,
            repayAssets,
            repayShares,
            maxUnits,
            fills,
            1,
            collateralAssets,
            referralFeePct,
            recipient,
            deadline
        );
    }

    function testZeroCollateralReverts() public {
        openBlue();
        collateralAssets = 0;
        OfferFill[] memory fills = buyOffers();
        vm.prank(borrower);
        vm.expectRevert(bytes("zero assets"));
        roll(0, ALL, ALL, fills);
        assertRoll(0, 100e18, 200e18);
    }

    function openBlue() internal {
        vm.startPrank(borrower);
        blue.supplyCollateral(blueMarket, 200e18, borrower, "");
        blue.borrow(blueMarket, 100e18, 0, borrower, borrower);
        vm.stopPrank();
    }

    function buyOffers() internal view returns (OfferFill[] memory fills) {
        fills = new OfferFill[](2);
        fills[0].offer = offer(40e18, 1);
        fills[0].units = ALL;
        fills[1].offer = offer(150e18, 2);
        fills[1].units = ALL;
    }

    function testRollAllSharesWithAccruedInterestAndSettlementFee() public {
        openBlue();
        midnight.setFeeSetter(address(this));
        midnight.setMarketSettlementFee(id, 3, maxSettlementFee(3));
        vm.warp(market.maturity - 29 days);
        deadline = vm.getBlockTimestamp();
        OfferFill[] memory fills = buyOffers();
        vm.prank(borrower);
        roll(0, ALL, 110e18, fills);
        uint256 units = midnight.debt(id, borrower);
        assertGt(units, 100e18);
        assertEq(blue.position(blueId, borrower).borrowShares, 0);
        assertGt(loan.balanceOf(address(blue)), 1000e18);
        assertRoll(units, 0, 0);
    }

    function testFuzzRollAssetsToMidnight(uint256 assets) public {
        openBlue();
        collateralAssets = bound(assets, 63e18, 137e18);
        OfferFill[] memory fills = buyOffers();
        vm.prank(borrower);
        roll(50e18, 0, 50e18, fills);
        assertRoll(50e18, 50e18, 200e18 - collateralAssets);
    }

    function testRollPartialSharesWithFeeAndSkippedOffer() public {
        openBlue();
        uint256 shares = blue.position(blueId, borrower).borrowShares / 2;
        collateralAssets = 100e18;
        referralFeePct = 0.2e18;
        OfferFill[] memory fills = buyOffers();
        fills[0].offer.start = block.timestamp + 1;
        vm.prank(borrower);
        roll(0, shares, 62.5e18, fills);
        assertRoll(62.5e18, 50e18, 100e18);
        assertEq(loan.balanceOf(recipient), 12.5e18);
        assertEq(blue.position(blueId, borrower).borrowShares, shares);
    }

    function testRollToMidnightRevertsAtomically() public {
        openBlue();
        OfferFill[] memory fills = buyOffers();
        vm.startPrank(borrower);
        vm.expectRevert(IBlueToMidnightRollingBundlesV1.UnitsTooHigh.selector);
        roll(0, ALL, 100e18 - 1, fills);
        fills[1].units = 59e18;
        vm.expectRevert(IBlueToMidnightRollingBundlesV1.OutOfOffers.selector);
        roll(0, ALL, ALL, fills);
        fills[0].offer.buy = false;
        vm.expectRevert(IBlueToMidnightRollingBundlesV1.InconsistentSide.selector);
        roll(0, ALL, ALL, fills);
        fills[0].offer.buy = true;
        fills[0].offer.market.maturity++;
        vm.expectRevert(IBlueToMidnightRollingBundlesV1.InconsistentMarket.selector);
        roll(0, ALL, ALL, fills);
        vm.stopPrank();
        assertRoll(0, 100e18, 200e18);
    }

    function testMaturedDestination() public {
        openBlue();
        vm.warp(market.maturity + 1);
        deadline = vm.getBlockTimestamp();
        OfferFill[] memory fills = buyOffers();
        vm.prank(borrower);
        vm.expectRevert(IBlueToMidnightRollingBundlesV1.MarketMatured.selector);
        roll(0, ALL, ALL, fills);
    }

    function testUnauthorizedBlueRepayCallback() public {
        vm.expectRevert(IBlueToMidnightRollingBundlesV1.UnauthorizedCallback.selector);
        bundles.onMorphoRepay(1, "");
    }

    function testSkipOffersWithZeroProceeds() public {
        openBlue();
        OfferFill[] memory fills = new OfferFill[](3);
        fills[0].offer = offer(50e18, 1);
        fills[0].offer.tick = 0;
        fills[0].units = ALL;
        fills[1].offer = offer(1, 2);
        fills[1].offer.tick = MAX_TICK / 2;
        fills[1].units = ALL;
        fills[2].offer = offer(100e18, 3);
        fills[2].units = ALL;
        vm.prank(borrower);
        roll(0, ALL, 100e18, fills);
        assertRoll(100e18, 0, 0);
    }

    function testEmptyBoundReplyDoesNotBlockNextOffer() public {
        openBlue();
        OfferFill[] memory fills = buyOffers();
        fills[0].offer.callback = makeAddr("emptyCallback");
        vm.prank(borrower);
        roll(0, ALL, 100e18, fills);
        assertRoll(100e18, 0, 0);
    }
}
