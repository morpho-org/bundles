// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {ITestToken, TokenTest} from "../helpers/TokenTest.sol";
import {WETHMock} from "../helpers/WETHMock.sol";
import {MidnightBundlesV2} from "../../src/midnight/MidnightBundlesV2.sol";
import {GroupCancellation, CollateralTransfer, OfferFill} from "../../src/midnight/interfaces/IMidnightBundlesV2.sol";
import {IMidnight, Market, Offer, CollateralParams} from "../../lib/midnight/src/interfaces/IMidnight.sol";
import {PriceRatifierV1} from "../../lib/midnight/src/ratifiers/PriceRatifierV1.sol";
import {HashLib} from "../../lib/midnight/src/ratifiers/libraries/HashLib.sol";
import {BlueBuyCallback} from "../../lib/midnight/src/periphery/blue-buy-callback/BlueBuyCallback.sol";
import {BlueBuyCallbackFactory} from "../../lib/midnight/src/periphery/blue-buy-callback/BlueBuyCallbackFactory.sol";
import {Log} from "../../lib/midnight/src/periphery/log/Log.sol";
import {Oracle} from "../../lib/midnight/test/helpers/Oracle.sol";
import {IMorpho, MarketParams} from "../../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {ORACLE_PRICE_SCALE} from "../../lib/morpho-blue/src/libraries/ConstantsLib.sol";
import {OracleMock} from "../../lib/morpho-blue/src/mocks/OracleMock.sol";

/// @dev Spec tests: full production flows of MidnightBundlesV2, which only check that nothing reverts. Changes to this file require a human review.
contract MidnightBundlesV2IntegrationTest is TokenTest {
    /// @dev Price of about 0.994 assets per unit.
    uint256 internal constant TICK = 4400;
    uint128 internal constant LEND_ASSETS = 1000e18;
    uint128 internal constant UNITS = 100e18;
    address internal owner = makeAddr("owner");
    address internal lender = makeAddr("lender");
    address internal borrower = makeAddr("borrower");

    IMidnight internal midnight;
    IMorpho internal morpho;
    address internal priceRatifier;
    BlueBuyCallbackFactory internal blueBuyCallbackFactory;
    MidnightBundlesV2 internal bundles;
    ITestToken internal loanToken;
    ITestToken internal collateralToken;
    Market internal market;
    MarketParams internal noBlueMarket;

    function setUp() public {
        vm.startPrank(owner);
        midnight = IMidnight(deployCode("Midnight"));
        midnight.enableLltv(0.8e18);
        midnight.enableLiquidationCursor(0.25e18);
        vm.stopPrank();
        morpho = IMorpho(deployCode("Morpho.sol:Morpho", abi.encode(owner)));
        priceRatifier = address(new PriceRatifierV1(address(midnight)));
        blueBuyCallbackFactory = new BlueBuyCallbackFactory(address(midnight), address(morpho));
        bundles = new MidnightBundlesV2(
            address(midnight), address(morpho), address(blueBuyCallbackFactory), address(new Log())
        );

        loanToken = deployToken("loan");
        collateralToken = deployToken("collateral");
        market.chainId = block.chainid;
        market.midnight = address(midnight);
        market.loanToken = address(loanToken);
        market.maturity = block.timestamp + 100 days;
        market.collateralParams
            .push(
                CollateralParams({
                    token: address(collateralToken),
                    lltv: 0.8e18,
                    liquidationCursor: 0.25e18,
                    oracle: address(new Oracle())
                })
            );
    }

    /// @dev The lender makes a buy offer funded by its own balance.
    function testMakeLend() public {
        Offer memory offer = _lendOffer();
        vm.startPrank(lender);
        deal(address(loanToken), lender, LEND_ASSETS);
        safeApprove(loanToken, address(midnight), LEND_ASSETS);
        midnight.setIsAuthorized(address(bundles), true, lender);
        bundles.midnightBundlesV2CancelAndMake({
            blueMarket: noBlueMarket,
            assetsToPark: 0,
            callbackSalt: bytes32(0),
            market: market,
            collateralSupplies: new CollateralTransfer[](0),
            ratifier: priceRatifier,
            newRoot: HashLib.hashPriceRatifierV1Offer(offer, address(0)),
            signatureHeight: 0,
            signatureNonce: 0,
            signatureDeadline: 0,
            v: 0,
            r: bytes32(0),
            s: bytes32(0),
            groupsToCancel: new GroupCancellation[](0),
            payload: abi.encode(offer, address(0)),
            deadline: block.timestamp,
            wrappedNative: address(0)
        });
        vm.stopPrank();
    }

    /// @dev The lender parks assets on Blue and makes a buy offer funded by them.
    /// @dev The only test of this file that parks assets: it is there to test the BlueBuyCallback path.
    function testMakeLendWithParkedAssets() public {
        OracleMock blueOracle = new OracleMock();
        blueOracle.setPrice(ORACLE_PRICE_SCALE);
        vm.startPrank(owner);
        morpho.enableIrm(address(0));
        morpho.enableLltv(0.8e18);
        vm.stopPrank();
        MarketParams memory blueMarket = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: address(blueOracle),
            irm: address(0),
            lltv: 0.8e18
        });
        morpho.createMarket(blueMarket);

        bytes32 callbackSalt = keccak256("callback salt");
        Offer memory offer = _lendOffer();
        // The address at which the bundle deploys the lender's BlueBuyCallback.
        offer.callback = vm.computeCreate2Address(
            callbackSalt,
            keccak256(
                bytes.concat(type(BlueBuyCallback).creationCode, abi.encode(lender, address(midnight), address(morpho)))
            ),
            address(blueBuyCallbackFactory)
        );
        offer.callbackData = abi.encode(blueMarket);
        vm.startPrank(lender);
        deal(address(loanToken), lender, LEND_ASSETS);
        safeApprove(loanToken, address(bundles), LEND_ASSETS);
        midnight.setIsAuthorized(address(bundles), true, lender);
        bundles.midnightBundlesV2CancelAndMake({
            blueMarket: blueMarket,
            assetsToPark: LEND_ASSETS,
            callbackSalt: callbackSalt,
            market: market,
            collateralSupplies: new CollateralTransfer[](0),
            ratifier: priceRatifier,
            newRoot: HashLib.hashPriceRatifierV1Offer(offer, address(0)),
            signatureHeight: 0,
            signatureNonce: 0,
            signatureDeadline: 0,
            v: 0,
            r: bytes32(0),
            s: bytes32(0),
            groupsToCancel: new GroupCancellation[](0),
            payload: abi.encode(offer, address(0)),
            deadline: block.timestamp,
            wrappedNative: address(0)
        });
        vm.stopPrank();
    }

    /// @dev The borrower supplies collateral and makes a sell offer.
    function testMakeBorrow() public {
        Offer memory offer = _borrowOffer();
        CollateralTransfer[] memory collateralSupplies = new CollateralTransfer[](1);
        collateralSupplies[0] = CollateralTransfer({collateralIndex: 0, assets: 2 * UNITS});
        vm.startPrank(borrower);
        deal(address(collateralToken), borrower, 2 * UNITS);
        safeApprove(collateralToken, address(bundles), 2 * UNITS);
        midnight.setIsAuthorized(address(bundles), true, borrower);
        bundles.midnightBundlesV2CancelAndMake({
            blueMarket: noBlueMarket,
            assetsToPark: 0,
            callbackSalt: bytes32(0),
            market: market,
            collateralSupplies: collateralSupplies,
            ratifier: priceRatifier,
            newRoot: HashLib.hashPriceRatifierV1Offer(offer, address(0)),
            signatureHeight: 0,
            signatureNonce: 0,
            signatureDeadline: 0,
            v: 0,
            r: bytes32(0),
            s: bytes32(0),
            groupsToCancel: new GroupCancellation[](0),
            payload: abi.encode(offer, address(0)),
            deadline: block.timestamp,
            wrappedNative: address(0)
        });
        vm.stopPrank();
    }

    /// @dev Same as testMakeBorrow, with the collateral sent as native tokens.
    /// @dev The only test of this file that sends native tokens: it is there to test the wrapping path.
    function testMakeBorrowNative() public {
        WETHMock wrappedNative = new WETHMock();
        Market memory nativeMarket = market;
        nativeMarket.collateralParams = new CollateralParams[](1);
        nativeMarket.collateralParams[0] = CollateralParams({
            token: address(wrappedNative), lltv: 0.8e18, liquidationCursor: 0.25e18, oracle: address(new Oracle())
        });
        vm.startPrank(borrower);
        vm.deal(borrower, 2 * UNITS);
        wrappedNative.approve(address(bundles), 2 * UNITS);
        midnight.setIsAuthorized(address(bundles), true, borrower);

        Offer memory offer = _borrowOffer();
        offer.market = nativeMarket;
        CollateralTransfer[] memory collateralSupplies = new CollateralTransfer[](1);
        collateralSupplies[0] = CollateralTransfer({collateralIndex: 0, assets: 2 * UNITS});
        bundles.midnightBundlesV2CancelAndMake{value: 2 * UNITS}({
            blueMarket: noBlueMarket,
            assetsToPark: 0,
            callbackSalt: bytes32(0),
            market: nativeMarket,
            collateralSupplies: collateralSupplies,
            ratifier: priceRatifier,
            newRoot: HashLib.hashPriceRatifierV1Offer(offer, address(0)),
            signatureHeight: 0,
            signatureNonce: 0,
            signatureDeadline: 0,
            v: 0,
            r: bytes32(0),
            s: bytes32(0),
            groupsToCancel: new GroupCancellation[](0),
            payload: abi.encode(offer, address(0)),
            deadline: block.timestamp,
            wrappedNative: address(wrappedNative)
        });
        vm.stopPrank();
    }

    /// @dev The lender cancels its offer and makes it again.
    function testCancelAndMake() public {
        testMakeLend();
        Offer memory offer = _lendOffer();
        GroupCancellation[] memory groupsToCancel = new GroupCancellation[](1);
        groupsToCancel[0] = GroupCancellation({group: offer.group, maxConsumed: 0});
        offer.group = keccak256("lend again");
        vm.prank(lender);
        bundles.midnightBundlesV2CancelAndMake({
            blueMarket: noBlueMarket,
            assetsToPark: 0,
            callbackSalt: bytes32(0),
            market: market,
            collateralSupplies: new CollateralTransfer[](0),
            ratifier: priceRatifier,
            newRoot: HashLib.hashPriceRatifierV1Offer(offer, address(0)),
            signatureHeight: 0,
            signatureNonce: 0,
            signatureDeadline: 0,
            v: 0,
            r: bytes32(0),
            s: bytes32(0),
            groupsToCancel: groupsToCancel,
            payload: abi.encode(offer, address(0)),
            deadline: block.timestamp,
            wrappedNative: address(0)
        });
    }

    /// @dev The borrower supplies collateral and takes the lender's offer.
    function testSupplyCollateralAndSellWithUnitsTarget() public {
        testMakeLend(); // The lender has already approved Midnight to spend the loan token.
        CollateralTransfer[] memory collateralSupplies = new CollateralTransfer[](1);
        collateralSupplies[0] = CollateralTransfer({collateralIndex: 0, assets: 2 * UNITS});
        OfferFill[] memory offerFills = _fills(_lendOffer());
        vm.startPrank(borrower);
        deal(address(collateralToken), borrower, 2 * UNITS);
        safeApprove(collateralToken, address(bundles), 2 * UNITS);
        midnight.setIsAuthorized(address(bundles), true, borrower);
        bundles.midnightBundlesV2SupplyCollateralAndSellWithUnitsTarget({
            market: market,
            targetUnits: UNITS,
            minSellerAssets: 0,
            reduceOnly: false,
            receiver: borrower,
            collateralSupplies: collateralSupplies,
            offerFills: offerFills,
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp,
            wrappedNative: address(0)
        });
        vm.stopPrank();
    }

    /// @dev Same as testSupplyCollateralAndSellWithUnitsTarget, but the borrower chooses the assets it receives.
    function testSupplyCollateralAndSellWithAssetsTarget() public {
        testMakeLend(); // The lender has already approved Midnight to spend the loan token.
        CollateralTransfer[] memory collateralSupplies = new CollateralTransfer[](1);
        collateralSupplies[0] = CollateralTransfer({collateralIndex: 0, assets: 2 * UNITS});
        OfferFill[] memory offerFills = _fills(_lendOffer());
        vm.startPrank(borrower);
        deal(address(collateralToken), borrower, 2 * UNITS);
        safeApprove(collateralToken, address(bundles), 2 * UNITS);
        midnight.setIsAuthorized(address(bundles), true, borrower);
        bundles.midnightBundlesV2SupplyCollateralAndSellWithAssetsTarget({
            market: market,
            targetSellerAssets: UNITS / 2,
            maxUnits: UNITS,
            reduceOnly: false,
            receiver: borrower,
            collateralSupplies: collateralSupplies,
            offerFills: offerFills,
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp,
            wrappedNative: address(0)
        });
        vm.stopPrank();
    }

    /// @dev The lender takes the borrower's offer.
    function testBuyWithUnitsTarget() public {
        testMakeBorrow();
        OfferFill[] memory offerFills = _fills(_borrowOffer());
        vm.startPrank(lender);
        deal(address(loanToken), lender, UNITS);
        safeApprove(loanToken, address(bundles), UNITS);
        midnight.setIsAuthorized(address(bundles), true, lender);
        bundles.midnightBundlesV2BuyWithUnitsTargetAndWithdrawCollateral({
            market: market,
            targetUnits: UNITS,
            maxBuyerAssets: UNITS,
            reduceOnly: false,
            repayEnabled: false,
            offerFills: offerFills,
            collateralWithdrawals: new CollateralTransfer[](0),
            collateralReceiver: address(0),
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            maxContinuousFee: type(uint256).max,
            deadline: block.timestamp,
            wrappedNative: address(0)
        });
        vm.stopPrank();
    }

    /// @dev Same as testBuyWithUnitsTarget, but the lender chooses the assets it pays.
    function testBuyWithAssetsTarget() public {
        testMakeBorrow();
        OfferFill[] memory offerFills = _fills(_borrowOffer());
        vm.startPrank(lender);
        deal(address(loanToken), lender, UNITS / 2);
        safeApprove(loanToken, address(bundles), UNITS / 2);
        midnight.setIsAuthorized(address(bundles), true, lender);
        bundles.midnightBundlesV2BuyWithAssetsTargetAndWithdrawCollateral({
            market: market,
            targetBuyerAssets: UNITS / 2,
            minUnits: 0,
            reduceOnly: false,
            repayEnabled: false,
            offerFills: offerFills,
            collateralWithdrawals: new CollateralTransfer[](0),
            collateralReceiver: address(0),
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            maxContinuousFee: type(uint256).max,
            deadline: block.timestamp,
            wrappedNative: address(0)
        });
        vm.stopPrank();
    }

    /// @dev The borrower repays all its debt and withdraws all its collateral.
    function testRepayAndWithdrawCollateral() public {
        testSupplyCollateralAndSellWithUnitsTarget();
        CollateralTransfer[] memory collateralWithdrawals = new CollateralTransfer[](1);
        collateralWithdrawals[0] = CollateralTransfer({collateralIndex: 0, assets: type(uint256).max});
        deal(address(loanToken), borrower, UNITS);
        vm.startPrank(borrower);
        safeApprove(loanToken, address(bundles), UNITS);
        bundles.midnightBundlesV2BuyWithUnitsTargetAndWithdrawCollateral({
            market: market,
            targetUnits: type(uint256).max,
            maxBuyerAssets: UNITS,
            reduceOnly: false,
            repayEnabled: true,
            offerFills: new OfferFill[](0),
            collateralWithdrawals: collateralWithdrawals,
            collateralReceiver: borrower,
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            maxContinuousFee: type(uint256).max,
            deadline: block.timestamp,
            wrappedNative: address(0)
        });
        vm.stopPrank();
    }

    /// @dev The lender sells all its credit to another lender before maturity.
    function testSellCredit() public {
        testSupplyCollateralAndSellWithUnitsTarget();
        Offer memory offer = _lendOffer();
        offer.maker = makeAddr("newLender");
        deal(address(loanToken), offer.maker, LEND_ASSETS);
        vm.startPrank(offer.maker);
        safeApprove(loanToken, address(midnight), LEND_ASSETS);
        midnight.setIsAuthorized(priceRatifier, true, offer.maker);
        PriceRatifierV1(priceRatifier)
            .setIsRootRatified(offer.maker, HashLib.hashPriceRatifierV1Offer(offer, address(0)), true);
        vm.stopPrank();

        vm.prank(lender);
        bundles.midnightBundlesV2SupplyCollateralAndSellWithUnitsTarget({
            market: market,
            targetUnits: type(uint256).max,
            minSellerAssets: 0,
            reduceOnly: true,
            receiver: lender,
            collateralSupplies: new CollateralTransfer[](0),
            offerFills: _fills(offer),
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp,
            wrappedNative: address(0)
        });
    }

    /// @dev The borrower buys back its debt from the lender and withdraws all collateral.
    function testBuyBackDebtAndWithdrawCollateral() public {
        testSupplyCollateralAndSellWithUnitsTarget();
        Offer memory offer = _borrowOffer();
        offer.maker = lender;
        offer.receiverIfMakerIsSeller = lender;
        offer.reduceOnly = true;
        vm.prank(lender);
        PriceRatifierV1(priceRatifier)
            .setIsRootRatified(lender, HashLib.hashPriceRatifierV1Offer(offer, address(0)), true);

        CollateralTransfer[] memory collateralWithdrawals = new CollateralTransfer[](1);
        collateralWithdrawals[0] = CollateralTransfer({collateralIndex: 0, assets: type(uint256).max});
        deal(address(loanToken), borrower, UNITS);
        vm.startPrank(borrower);
        safeApprove(loanToken, address(bundles), UNITS);
        bundles.midnightBundlesV2BuyWithUnitsTargetAndWithdrawCollateral({
            market: market,
            targetUnits: type(uint256).max,
            maxBuyerAssets: UNITS,
            reduceOnly: true,
            repayEnabled: false,
            offerFills: _fills(offer),
            collateralWithdrawals: collateralWithdrawals,
            collateralReceiver: borrower,
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            maxContinuousFee: type(uint256).max,
            deadline: block.timestamp,
            wrappedNative: address(0)
        });
        vm.stopPrank();
    }

    /// @dev The lender withdraws all its credit, once the borrower has repaid.
    function testWithdrawCredit() public {
        testRepayAndWithdrawCollateral();
        vm.prank(lender);
        bundles.midnightBundlesV2SupplyCollateralAndSellWithUnitsTarget({
            market: market,
            targetUnits: type(uint256).max,
            minSellerAssets: 0,
            reduceOnly: true,
            receiver: lender,
            collateralSupplies: new CollateralTransfer[](0),
            offerFills: new OfferFill[](0),
            referralFeePct: 0,
            referralFeeRecipient: address(0),
            deadline: block.timestamp,
            wrappedNative: address(0)
        });
    }

    function _lendOffer() internal view returns (Offer memory offer) {
        offer.market = market;
        offer.buy = true;
        offer.maker = lender;
        offer.start = block.timestamp;
        offer.expiry = block.timestamp + 1 days;
        offer.tick = TICK;
        offer.group = keccak256("lend");
        offer.ratifier = priceRatifier;
        offer.maxAssets = LEND_ASSETS;
        offer.continuousFeeCap = type(uint256).max;
    }

    function _borrowOffer() internal view returns (Offer memory offer) {
        offer.market = market;
        offer.buy = false;
        offer.maker = borrower;
        offer.start = block.timestamp;
        offer.expiry = block.timestamp + 1 days;
        offer.tick = TICK;
        offer.group = keccak256("borrow");
        offer.receiverIfMakerIsSeller = borrower;
        offer.ratifier = priceRatifier;
        offer.maxUnits = UNITS;
        offer.continuousFeeCap = type(uint256).max;
    }

    /// @dev A fill of at most UNITS of an offer that is the only leaf of its PriceRatifierV1 root.
    function _fills(Offer memory offer) internal pure returns (OfferFill[] memory offerFills) {
        offerFills = new OfferFill[](1);
        offerFills[0] = OfferFill({
            offer: offer,
            ratifierData: abi.encode(
                HashLib.hashPriceRatifierV1Offer(offer, address(0)), uint256(0), new bytes32[](0), address(0)
            ),
            units: UNITS
        });
    }
}
