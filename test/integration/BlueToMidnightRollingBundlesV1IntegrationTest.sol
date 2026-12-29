// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {ITestToken, TokenTest} from "../helpers/TokenTest.sol";
import {BlueToMidnightRollingBundlesV1} from "../../src/blue-to-midnight-rolling/BlueToMidnightRollingBundlesV1.sol";
import {OfferFill} from "../../src/midnight/interfaces/IMidnightBundlesV2.sol";
import {IMidnight, Market, Offer, CollateralParams} from "../../lib/midnight/src/interfaces/IMidnight.sol";
import {PriceRatifierV1} from "../../lib/midnight/src/ratifiers/PriceRatifierV1.sol";
import {HashLib} from "../../lib/midnight/src/ratifiers/libraries/HashLib.sol";
import {Oracle} from "../../lib/midnight/test/helpers/Oracle.sol";
import {IMorpho, MarketParams} from "../../lib/morpho-blue/src/interfaces/IMorpho.sol";

/// @dev Spec test of the production roll flow. Changes to this file require a human review.
contract BlueToMidnightRollingBundlesV1IntegrationTest is TokenTest {
    address internal lender = makeAddr("lender");
    address internal borrower = makeAddr("borrower");

    function testRollToMidnight() public {
        IMidnight midnight = IMidnight(deployCode("Midnight"));
        IMorpho blue = IMorpho(deployCode("Morpho.sol:Morpho", abi.encode(address(this))));
        PriceRatifierV1 ratifier = new PriceRatifierV1(address(midnight));
        BlueToMidnightRollingBundlesV1 bundles = new BlueToMidnightRollingBundlesV1(address(midnight), address(blue));
        ITestToken loan = deployToken("loan");
        ITestToken collateral = deployToken("collateral");
        address oracle = address(new Oracle());

        midnight.enableLltv(0.8e18);
        midnight.enableLiquidationCursor(0.25e18);
        Market memory market;
        market.midnight = address(midnight);
        market.chainId = block.chainid;
        market.loanToken = address(loan);
        market.maturity = block.timestamp + 30 days;
        market.collateralParams = new CollateralParams[](1);
        market.collateralParams[0] = CollateralParams(address(collateral), 0.8e18, 0.25e18, oracle);
        blue.enableIrm(address(0));
        blue.enableLltv(0.8e18);
        MarketParams memory blueMarket = MarketParams(address(loan), address(collateral), oracle, address(0), 0.8e18);
        blue.createMarket(blueMarket);

        // The lender funds Blue and posts a buy offer on Midnight.
        Offer memory offer;
        offer.market = market;
        offer.buy = true;
        offer.maker = lender;
        offer.maxUnits = 100e18;
        offer.tick = 4400;
        offer.expiry = market.maturity;
        offer.ratifier = address(ratifier);
        bytes32 root = HashLib.hashPriceRatifierV1Offer(offer, address(0));
        deal(address(loan), lender, 200e18);
        vm.startPrank(lender);
        safeApprove(loan, address(blue), 100e18);
        blue.supply(blueMarket, 100e18, 0, lender, "");
        safeApprove(loan, address(midnight), 100e18);
        midnight.setIsAuthorized(address(ratifier), true, lender);
        ratifier.setIsRootRatified(lender, root, true);
        vm.stopPrank();

        // The borrower opens on Blue, then rolls half the debt and 80 of 200 collateral to Midnight.
        deal(address(collateral), borrower, 200e18);
        vm.startPrank(borrower);
        safeApprove(collateral, address(blue), 200e18);
        blue.supplyCollateral(blueMarket, 200e18, borrower, "");
        blue.borrow(blueMarket, 100e18, 0, borrower, borrower);
        bytes memory proof = abi.encode(root, uint256(0), new bytes32[](0), address(0));
        OfferFill[] memory fills = new OfferFill[](1);
        fills[0] = OfferFill({offer: offer, ratifierData: proof, units: 100e18});
        midnight.setIsAuthorized(address(bundles), true, borrower);
        blue.setAuthorization(address(bundles), true);
        bundles.blueToMidnightRollingBundlesV1Roll({
            market: market,
            blueMarket: blueMarket,
            repayAssets: 50e18,
            repayShares: 0,
            maxUnits: 51e18,
            offerFills: fills,
            collateralIndex: 0,
            collateralAssets: 80e18,
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp
        });
        vm.stopPrank();
    }
}
