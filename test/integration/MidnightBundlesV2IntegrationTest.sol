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
    uint128 internal constant PARKED_ASSETS = 1000e18;
    uint128 internal constant UNITS = 100e18;
    bytes32 internal constant CALLBACK_SALT = keccak256("callback salt");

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
    /// @dev Same as market, with the wrapped-native token as collateral.
    Market internal nativeMarket;
    WETHMock internal wrappedNative;
    /// @dev The Blue market where the lender's assets are parked.
    MarketParams internal blueMarket;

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

        wrappedNative = new WETHMock();
        nativeMarket.chainId = block.chainid;
        nativeMarket.midnight = address(midnight);
        nativeMarket.loanToken = address(loanToken);
        nativeMarket.maturity = block.timestamp + 100 days;
        nativeMarket.collateralParams
            .push(
                CollateralParams({
                    token: address(wrappedNative),
                    lltv: 0.8e18,
                    liquidationCursor: 0.25e18,
                    oracle: address(new Oracle())
                })
            );

        OracleMock blueOracle = new OracleMock();
        blueOracle.setPrice(ORACLE_PRICE_SCALE);
        vm.startPrank(owner);
        morpho.enableIrm(address(0));
        morpho.enableLltv(0.8e18);
        vm.stopPrank();
        blueMarket = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: address(blueOracle),
            irm: address(0),
            lltv: 0.8e18
        });
        morpho.createMarket(blueMarket);

        deal(address(loanToken), lender, 2 * PARKED_ASSETS);
        vm.startPrank(lender);
        safeApprove(loanToken, address(bundles), 2 * PARKED_ASSETS);
        midnight.setIsAuthorized(address(bundles), true, lender);
        vm.stopPrank();

        deal(address(collateralToken), borrower, 2 * UNITS);
        vm.deal(borrower, 2 * UNITS);
        vm.startPrank(borrower);
        safeApprove(collateralToken, address(bundles), 2 * UNITS);
        wrappedNative.approve(address(bundles), 2 * UNITS);
        midnight.setIsAuthorized(address(bundles), true, borrower);
        vm.stopPrank();
    }

    /// @dev The lender parks assets on Blue and makes a buy offer funded by them.
    function testMakeLend() public {
        Offer memory offer = _lendOffer();
        vm.prank(lender);
        bundles.midnightBundlesV2CancelAndMake(
            blueMarket,
            PARKED_ASSETS,
            CALLBACK_SALT,
            market,
            new CollateralTransfer[](0),
            priceRatifier,
            HashLib.hashPriceRatifierV1Offer(offer, address(0)),
            0,
            0,
            0,
            0,
            bytes32(0),
            bytes32(0),
            new GroupCancellation[](0),
            abi.encode(offer, address(0)),
            block.timestamp,
            address(0)
        );
    }

    /// @dev The borrower supplies collateral and makes a sell offer.
    function testMakeBorrow() public {
        Offer memory offer = _borrowOffer();
        CollateralTransfer[] memory collateralSupplies = new CollateralTransfer[](1);
        collateralSupplies[0] = CollateralTransfer({collateralIndex: 0, assets: 2 * UNITS});
        vm.prank(borrower);
        bundles.midnightBundlesV2CancelAndMake(
            blueMarket,
            0,
            bytes32(0),
            market,
            collateralSupplies,
            priceRatifier,
            HashLib.hashPriceRatifierV1Offer(offer, address(0)),
            0,
            0,
            0,
            0,
            bytes32(0),
            bytes32(0),
            new GroupCancellation[](0),
            abi.encode(offer, address(0)),
            block.timestamp,
            address(0)
        );
    }

    /// @dev Same as testMakeBorrow, with the collateral sent as native tokens.
    function testMakeBorrowNative() public {
        Offer memory offer = _borrowOffer();
        offer.market = nativeMarket;
        CollateralTransfer[] memory collateralSupplies = new CollateralTransfer[](1);
        collateralSupplies[0] = CollateralTransfer({collateralIndex: 0, assets: 2 * UNITS});
        vm.prank(borrower);
        bundles.midnightBundlesV2CancelAndMake{value: 2 * UNITS}(
            blueMarket,
            0,
            bytes32(0),
            nativeMarket,
            collateralSupplies,
            priceRatifier,
            HashLib.hashPriceRatifierV1Offer(offer, address(0)),
            0,
            0,
            0,
            0,
            bytes32(0),
            bytes32(0),
            new GroupCancellation[](0),
            abi.encode(offer, address(0)),
            block.timestamp,
            address(wrappedNative)
        );
    }

    /// @dev The lender cancels its offer and makes it again.
    function testCancelAndMake() public {
        testMakeLend();
        Offer memory offer = _lendOffer();
        GroupCancellation[] memory groupsToCancel = new GroupCancellation[](1);
        groupsToCancel[0] = GroupCancellation({group: offer.group, maxConsumed: 0});
        offer.group = keccak256("lend again");
        vm.prank(lender);
        bundles.midnightBundlesV2CancelAndMake(
            blueMarket,
            0,
            bytes32(0),
            market,
            new CollateralTransfer[](0),
            priceRatifier,
            HashLib.hashPriceRatifierV1Offer(offer, address(0)),
            0,
            0,
            0,
            0,
            bytes32(0),
            bytes32(0),
            groupsToCancel,
            abi.encode(offer, address(0)),
            block.timestamp,
            address(0)
        );
    }

    /// @dev The borrower supplies collateral and takes the lender's offer.
    function testSupplyCollateralAndSellWithUnitsTarget() public {
        testMakeLend();
        CollateralTransfer[] memory collateralSupplies = new CollateralTransfer[](1);
        collateralSupplies[0] = CollateralTransfer({collateralIndex: 0, assets: 2 * UNITS});
        OfferFill[] memory offerFills = _fills(_lendOffer());
        vm.prank(borrower);
        bundles.midnightBundlesV2SupplyCollateralAndSellWithUnitsTarget(
            market,
            UNITS,
            0,
            false,
            borrower,
            collateralSupplies,
            offerFills,
            0,
            address(0),
            block.timestamp,
            address(0)
        );
    }

    /// @dev Same as testSupplyCollateralAndSellWithUnitsTarget, with the collateral sent as native tokens.
    function testSupplyNativeCollateralAndSell() public {
        Offer memory offer = _lendOffer();
        offer.market = nativeMarket;
        vm.prank(lender);
        bundles.midnightBundlesV2CancelAndMake(
            blueMarket,
            PARKED_ASSETS,
            CALLBACK_SALT,
            nativeMarket,
            new CollateralTransfer[](0),
            priceRatifier,
            HashLib.hashPriceRatifierV1Offer(offer, address(0)),
            0,
            0,
            0,
            0,
            bytes32(0),
            bytes32(0),
            new GroupCancellation[](0),
            abi.encode(offer, address(0)),
            block.timestamp,
            address(0)
        );

        CollateralTransfer[] memory collateralSupplies = new CollateralTransfer[](1);
        collateralSupplies[0] = CollateralTransfer({collateralIndex: 0, assets: 2 * UNITS});
        OfferFill[] memory offerFills = _fills(offer);
        vm.prank(borrower);
        bundles.midnightBundlesV2SupplyCollateralAndSellWithUnitsTarget{value: 2 * UNITS}(
            nativeMarket,
            UNITS,
            0,
            false,
            borrower,
            collateralSupplies,
            offerFills,
            0,
            address(0),
            block.timestamp,
            address(wrappedNative)
        );
    }

    /// @dev Same as testSupplyCollateralAndSellWithUnitsTarget, but the borrower chooses the assets it receives.
    function testSupplyCollateralAndSellWithAssetsTarget() public {
        testMakeLend();
        CollateralTransfer[] memory collateralSupplies = new CollateralTransfer[](1);
        collateralSupplies[0] = CollateralTransfer({collateralIndex: 0, assets: 2 * UNITS});
        OfferFill[] memory offerFills = _fills(_lendOffer());
        vm.prank(borrower);
        bundles.midnightBundlesV2SupplyCollateralAndSellWithAssetsTarget(
            market,
            UNITS / 2,
            UNITS,
            false,
            borrower,
            collateralSupplies,
            offerFills,
            0,
            address(0),
            block.timestamp,
            address(0)
        );
    }

    /// @dev The lender takes the borrower's offer.
    function testBuyWithUnitsTarget() public {
        testMakeBorrow();
        OfferFill[] memory offerFills = _fills(_borrowOffer());
        vm.prank(lender);
        bundles.midnightBundlesV2BuyWithUnitsTargetAndWithdrawCollateral(
            market,
            UNITS,
            UNITS,
            false,
            false,
            offerFills,
            new CollateralTransfer[](0),
            address(0),
            0,
            address(0),
            type(uint256).max,
            block.timestamp,
            address(0)
        );
    }

    /// @dev Same as testBuyWithUnitsTarget, but the lender chooses the assets it pays.
    function testBuyWithAssetsTarget() public {
        testMakeBorrow();
        OfferFill[] memory offerFills = _fills(_borrowOffer());
        vm.prank(lender);
        bundles.midnightBundlesV2BuyWithAssetsTargetAndWithdrawCollateral(
            market,
            UNITS / 2,
            0,
            false,
            false,
            offerFills,
            new CollateralTransfer[](0),
            address(0),
            0,
            address(0),
            type(uint256).max,
            block.timestamp,
            address(0)
        );
    }

    /// @dev The borrower repays all its debt and withdraws all its collateral.
    function testRepayAndWithdrawCollateral() public {
        testSupplyCollateralAndSellWithUnitsTarget();
        CollateralTransfer[] memory collateralWithdrawals = new CollateralTransfer[](1);
        collateralWithdrawals[0] = CollateralTransfer({collateralIndex: 0, assets: type(uint256).max});
        deal(address(loanToken), borrower, UNITS);
        vm.startPrank(borrower);
        safeApprove(loanToken, address(bundles), UNITS);
        bundles.midnightBundlesV2BuyWithUnitsTargetAndWithdrawCollateral(
            market,
            type(uint256).max,
            UNITS,
            false,
            true,
            new OfferFill[](0),
            collateralWithdrawals,
            borrower,
            0,
            address(0),
            type(uint256).max,
            block.timestamp,
            address(0)
        );
        vm.stopPrank();
    }

    /// @dev The lender withdraws all its credit, once the borrower has repaid.
    function testWithdrawCredit() public {
        testRepayAndWithdrawCollateral();
        vm.prank(lender);
        bundles.midnightBundlesV2SupplyCollateralAndSellWithUnitsTarget(
            market,
            type(uint256).max,
            0,
            true,
            lender,
            new CollateralTransfer[](0),
            new OfferFill[](0),
            0,
            address(0),
            block.timestamp,
            address(0)
        );
    }

    function _lendOffer() internal view returns (Offer memory offer) {
        offer.market = market;
        offer.buy = true;
        offer.maker = lender;
        offer.start = block.timestamp;
        offer.expiry = block.timestamp + 1 days;
        offer.tick = TICK;
        offer.group = keccak256("lend");
        // The address at which the bundle deploys the lender's BlueBuyCallback.
        offer.callback = vm.computeCreate2Address(
            CALLBACK_SALT,
            keccak256(
                bytes.concat(type(BlueBuyCallback).creationCode, abi.encode(lender, address(midnight), address(morpho)))
            ),
            address(blueBuyCallbackFactory)
        );
        offer.callbackData = abi.encode(blueMarket);
        offer.ratifier = priceRatifier;
        offer.maxAssets = PARKED_ASSETS;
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
