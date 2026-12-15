// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {stdError} from "../lib/forge-std/src/Test.sol";
import {IMidnight, Market, Offer, CollateralParams} from "../lib/midnight/src/interfaces/IMidnight.sol";
import {IBuyCallback, IBuyerAssetsBound} from "../lib/midnight/src/interfaces/ICallbacks.sol";
import {UtilsLib} from "../lib/midnight/src/libraries/UtilsLib.sol";
import {TickLib, MAX_TICK} from "../lib/midnight/src/libraries/TickLib.sol";
import {
    CALLBACK_SUCCESS,
    WAD,
    DEFAULT_TICK_SPACING,
    MAX_CONTINUOUS_FEE,
    maxSettlementFee
} from "../lib/midnight/src/libraries/ConstantsLib.sol";
import {IMorpho} from "../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {ITestToken, TokenTest} from "./helpers/TokenTest.sol";
import {Oracle} from "../lib/midnight/test/helpers/Oracle.sol";
import {DummyRatifier} from "../lib/midnight/test/helpers/DummyRatifier.sol";
import {MidnightTakeRollingBundlesV1, BorrowRoll} from "../src/midnight-rolling/MidnightTakeRollingBundlesV1.sol";
import {
    IMidnightTakeRollingBundlesV1,
    CollateralRoll,
    OfferFill
} from "../src/midnight-rolling/interfaces/IMidnightTakeRollingBundlesV1.sol";

/// @dev Buy callback funding a buy offer by withdrawing the maker's credit on another market.
/// @dev callbackData is the ABI-encoded market to withdraw from.
contract WithdrawBuyCallback is IBuyCallback, TokenTest {
    IMidnight internal immutable MIDNIGHT;

    constructor(IMidnight midnight) {
        MIDNIGHT = midnight;
    }

    function onBuy(
        bytes32,
        Market memory market,
        uint256 buyerAssets,
        uint256,
        uint256,
        address buyer,
        bytes memory data
    ) external returns (bytes32) {
        MIDNIGHT.withdraw(abi.decode(data, (Market)), buyerAssets, buyer, address(this));
        safeApprove(ITestToken(market.loanToken), address(MIDNIGHT), buyerAssets);
        return CALLBACK_SUCCESS;
    }
}

/// @dev Buy callback paying with its own balance, with a cap on the loan assets it accepts to pay in a take.
contract BoundedBuyCallback is IBuyCallback, IBuyerAssetsBound, TokenTest {
    IMidnight internal immutable MIDNIGHT;
    uint256 internal immutable ASSETS_BOUND;

    constructor(IMidnight midnight, uint256 assetsBound) {
        MIDNIGHT = midnight;
        ASSETS_BOUND = assetsBound;
    }

    function onBuy(bytes32, Market memory market, uint256 buyerAssets, uint256, uint256, address, bytes memory)
        external
        returns (bytes32)
    {
        safeApprove(ITestToken(market.loanToken), address(MIDNIGHT), buyerAssets);
        return CALLBACK_SUCCESS;
    }

    function buyerAssetsBound(bytes32, Market memory, address, bytes memory) external view returns (uint256) {
        return ASSETS_BOUND;
    }
}

/// @dev Buy callback paying with its own balance, after trying to make Midnight call the bundle's repay callback.
contract ReentrantBuyCallback is IBuyCallback, TokenTest {
    IMidnight internal immutable MIDNIGHT;
    address internal immutable BUNDLES;
    bytes public reentryError;

    constructor(IMidnight midnight, address bundles) {
        MIDNIGHT = midnight;
        BUNDLES = bundles;
    }

    function onBuy(bytes32, Market memory market, uint256 buyerAssets, uint256, uint256, address, bytes memory)
        external
        returns (bytes32)
    {
        try MIDNIGHT.repay(market, 0, address(this), BUNDLES, hex"") {}
        catch (bytes memory err) {
            reentryError = err;
        }
        safeApprove(ITestToken(market.loanToken), address(MIDNIGHT), buyerAssets);
        return CALLBACK_SUCCESS;
    }
}

contract MidnightTakeRollingBundlesV1Test is TokenTest {
    using UtilsLib for uint256;

    uint256 internal constant DEBT = 100e18;
    uint256 internal constant COLLATERAL = 200e18;
    /// @dev The collateral is at different indexes in the source and destination markets.
    uint256 internal constant SOURCE_COLLATERAL_INDEX = 1;
    uint256 internal constant DEST_COLLATERAL_INDEX = 0;

    IMidnight internal midnight;
    IMorpho internal blue;
    MidnightTakeRollingBundlesV1 internal bundles;
    DummyRatifier internal dummyRatifier;
    ITestToken internal loanToken;
    ITestToken internal collateralToken;
    address internal borrower = makeAddr("borrower");
    address internal borrower2 = makeAddr("borrower2");
    address internal lender = makeAddr("lender");
    address internal lender2 = makeAddr("lender2");
    address internal referralFeeRecipient = makeAddr("referralFeeRecipient");

    Market internal sourceMarket;
    Market internal destMarket;
    bytes32 internal sourceId;
    bytes32 internal destId;
    uint256 internal lastGroup;

    function setUp() public {
        midnight = IMidnight(deployCode("Midnight"));
        dummyRatifier = new DummyRatifier();
        blue = IMorpho(deployCode("Morpho.sol:Morpho", abi.encode(address(this))));
        bundles = new MidnightTakeRollingBundlesV1(address(midnight), address(blue));
        assertEq(bundles.MIDNIGHT(), address(midnight));
        assertEq(bundles.BLUE(), address(blue));

        midnight.setFeeSetter(address(this));
        midnight.enableLltv(0.77e18);
        midnight.enableLiquidationCursor(0.25e18);

        loanToken = deployToken("loan");
        ITestToken tokenA = deployToken("collatA");
        ITestToken tokenB = deployToken("collatB");
        (ITestToken otherToken, ITestToken _collateralToken) =
            address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);
        collateralToken = _collateralToken;
        address oracle = address(new Oracle());

        // Set settlement fees to max for all breakpoints.
        for (uint256 i; i <= 6; i++) {
            midnight.setDefaultSettlementFee(address(loanToken), i, maxSettlementFee(i));
        }

        sourceMarket.loanToken = address(loanToken);
        sourceMarket.chainId = block.chainid;
        sourceMarket.midnight = address(midnight);
        sourceMarket.maturity = vm.getBlockTimestamp() + 30 days;
        sourceMarket.collateralParams
            .push(
                CollateralParams({
                    token: address(otherToken), lltv: 0.77e18, liquidationCursor: 0.25e18, oracle: oracle
                })
            );
        sourceMarket.collateralParams
                .push(
                CollateralParams({
                    token: address(collateralToken), lltv: 0.77e18, liquidationCursor: 0.25e18, oracle: oracle
                })
            );
        sourceId = midnight.touchMarket(sourceMarket);

        destMarket.loanToken = address(loanToken);
        destMarket.chainId = block.chainid;
        destMarket.midnight = address(midnight);
        destMarket.maturity = vm.getBlockTimestamp() + 120 days;
        destMarket.collateralParams
            .push(
                CollateralParams({
                    token: address(collateralToken), lltv: 0.77e18, liquidationCursor: 0.25e18, oracle: oracle
                })
            );
        destId = midnight.touchMarket(destMarket);

        address[4] memory users = [borrower, borrower2, lender, lender2];
        for (uint256 i; i < users.length; i++) {
            vm.startPrank(users[i]);
            midnight.setIsAuthorized(address(dummyRatifier), true, users[i]);
            midnight.setIsAuthorized(address(bundles), true, users[i]);
            safeApprove(loanToken, address(midnight), type(uint256).max);
            safeApprove(collateralToken, address(midnight), type(uint256).max);
            vm.stopPrank();
        }
        deal(address(loanToken), lender2, 1000 * DEBT);
    }

    /// HELPERS ///

    function makeOffer(Market memory market, bool buy, address maker, uint256 price, uint256 maxUnits)
        internal
        returns (Offer memory offer)
    {
        offer.market = market;
        offer.buy = buy;
        offer.maker = maker;
        offer.expiry = vm.getBlockTimestamp() + 365 days;
        offer.tick = TickLib.priceToTick(price, DEFAULT_TICK_SPACING);
        offer.group = bytes32(++lastGroup);
        offer.ratifier = address(dummyRatifier);
        offer.maxUnits = maxUnits.toUint128();
        offer.continuousFeeCap = type(uint256).max;
        if (!buy) offer.receiverIfMakerIsSeller = maker;
    }

    function toFills(Offer memory offer) internal pure returns (OfferFill[] memory fills) {
        fills = new OfferFill[](1);
        fills[0] = OfferFill({offer: offer, ratifierData: hex"", units: type(uint256).max});
    }

    function toFills(Offer memory offer0, Offer memory offer1) internal pure returns (OfferFill[] memory fills) {
        fills = new OfferFill[](2);
        fills[0] = OfferFill({offer: offer0, ratifierData: hex"", units: type(uint256).max});
        fills[1] = OfferFill({offer: offer1, ratifierData: hex"", units: type(uint256).max});
    }

    function collateralRolls(uint256 assets) internal pure returns (CollateralRoll[] memory rolls) {
        rolls = new CollateralRoll[](1);
        rolls[0] = CollateralRoll({
            sourceCollateralIndex: SOURCE_COLLATERAL_INDEX, destCollateralIndex: DEST_COLLATERAL_INDEX, assets: assets
        });
    }

    function settlementFee(Market memory market, bytes32 id) internal view returns (uint256) {
        return midnight.settlementFee(id, market.maturity - vm.getBlockTimestamp());
    }

    /// @dev Price received by the seller when the offer is taken.
    function sellerPrice(Offer memory offer, bytes32 id) internal view returns (uint256) {
        uint256 offerPrice = TickLib.tickToPrice(offer.tick);
        return offer.buy ? offerPrice - settlementFee(offer.market, id) : offerPrice;
    }

    /// @dev Price paid by the buyer when the offer is taken.
    function buyerPrice(Offer memory offer, bytes32 id) internal view returns (uint256) {
        return sellerPrice(offer, id) + settlementFee(offer.market, id);
    }

    /// @dev Makes _borrower borrow units from _lender on market, with collateral supplied at collateralIndex.
    function openLoan(
        Market memory market,
        address _lender,
        address _borrower,
        uint256 units,
        uint256 collateralIndex,
        uint256 collateral
    ) internal {
        deal(address(collateralToken), _borrower, collateral);
        deal(address(loanToken), _lender, units);
        Offer memory offer = makeOffer(market, true, _lender, WAD, units);
        vm.startPrank(_borrower);
        midnight.supplyCollateral(market, collateralIndex, collateral, _borrower);
        midnight.take(offer, hex"", units, _borrower, _borrower, address(0), hex"");
        vm.stopPrank();
    }

    function openSourceLoan() internal {
        openLoan(sourceMarket, lender, borrower, DEBT, SOURCE_COLLATERAL_INDEX, COLLATERAL);
    }

    /// @dev Lowest maxNetRate accepting a roll of units that sells destUnits on the destination market.
    function netRate(uint256 units, uint256 destUnits) internal view returns (uint256) {
        return ((destUnits - units) * WAD).mulDivUp(1, units * (destMarket.maturity - vm.getBlockTimestamp()));
    }

    /// @dev Makes borrower2 a seller on the destination market, with enough collateral.
    function makeDestSellOffer() internal returns (Offer memory) {
        deal(address(collateralToken), borrower2, COLLATERAL);
        vm.prank(borrower2);
        midnight.supplyCollateral(destMarket, DEST_COLLATERAL_INDEX, COLLATERAL, borrower2);
        return makeOffer(destMarket, false, borrower2, 0.95e18, 2 * DEBT);
    }

    /// @dev Makes borrower2 a seller on the source market, with enough collateral.
    function makeSourceSellOffer() internal returns (Offer memory) {
        deal(address(collateralToken), borrower2, COLLATERAL);
        vm.prank(borrower2);
        midnight.supplyCollateral(sourceMarket, SOURCE_COLLATERAL_INDEX, COLLATERAL, borrower2);
        return makeOffer(sourceMarket, false, borrower2, 0.95e18, 2 * DEBT);
    }

    /// @dev Highest minNetRate accepting a lend roll of assets that buys destUnits on the destination market.
    function lendNetRateFromNow(uint256 assets, uint256 destUnits) internal view returns (uint256) {
        return ((destUnits - assets) * WAD) / (assets * (destMarket.maturity - vm.getBlockTimestamp()));
    }

    /// @dev Makes the borrower repay units on the source market at face value.
    function repaySource(uint256 units) internal {
        deal(address(loanToken), borrower, units);
        vm.prank(borrower);
        midnight.repay(sourceMarket, units, borrower, address(0), hex"");
    }

    function assertNoResidue() internal view {
        assertEq(loanToken.balanceOf(address(bundles)), 0, "loan token residue");
        assertEq(collateralToken.balanceOf(address(bundles)), 0, "collateral token residue");
    }

    /// ROLL BORROW WITH REPAY ///

    function testRollBorrowWithRepay(uint256 units, uint256 collateral, uint256 referralFeePct) public {
        units = bound(units, 1, DEBT);
        collateral = bound(collateral, 0, COLLATERAL / 4);
        referralFeePct = bound(referralFeePct, 0, 0.1e18);
        openSourceLoan();
        // The destination position is collateralized beforehand so that any amount of collateral can be moved.
        deal(address(collateralToken), borrower, COLLATERAL);
        vm.prank(borrower);
        midnight.supplyCollateral(destMarket, DEST_COLLATERAL_INDEX, COLLATERAL, borrower);
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);

        uint256 referralFeeAssets = units.mulDivDown(referralFeePct, WAD - referralFeePct);
        uint256 destUnits = (units + referralFeeAssets).mulDivUp(WAD, sellerPrice(destOffer, destId));
        uint256 borrowerBalance = loanToken.balanceOf(borrower);

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            units,
            netRate(units, destUnits),
            collateralRolls(collateral),
            toFills(destOffer),
            referralFeePct,
            referralFeeRecipient,
            vm.getBlockTimestamp()
        );

        assertEq(midnight.debt(sourceId, borrower), DEBT - units, "source debt");
        assertEq(midnight.withdrawable(sourceId), units, "source withdrawable");
        assertEq(midnight.debt(destId, borrower), destUnits, "dest debt");
        assertEq(midnight.credit(destId, lender2), destUnits, "dest credit");
        assertEq(
            midnight.collateral(sourceId, borrower, SOURCE_COLLATERAL_INDEX), COLLATERAL - collateral, "source collat"
        );
        assertEq(midnight.collateral(destId, borrower, DEST_COLLATERAL_INDEX), COLLATERAL + collateral, "dest collat");
        assertEq(loanToken.balanceOf(borrower), borrowerBalance, "borrower balance");
        assertEq(loanToken.balanceOf(referralFeeRecipient), referralFeeAssets, "referral fee");
        assertNoResidue();
    }

    function testRollBorrowWithRepayFullPosition() public {
        openSourceLoan();
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);
        uint256 destUnits = DEBT.mulDivUp(WAD, sellerPrice(destOffer, destId));

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            type(uint256).max,
            netRate(DEBT, destUnits),
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        assertEq(midnight.debt(sourceId, borrower), 0, "source debt");
        assertEq(midnight.collateralBitmap(sourceId, borrower), 0, "source collat bitmap");
        assertEq(midnight.debt(destId, borrower), destUnits, "dest debt");
        assertEq(midnight.collateral(destId, borrower, DEST_COLLATERAL_INDEX), COLLATERAL, "dest collat");
        assertNoResidue();
    }

    function testRollBorrowWithRepayAfterSourceMaturity() public {
        openSourceLoan();
        vm.warp(sourceMarket.maturity + 1);
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);
        uint256 destUnits = DEBT.mulDivUp(WAD, sellerPrice(destOffer, destId));

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            type(uint256).max,
            netRate(DEBT, destUnits),
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        assertEq(midnight.debt(sourceId, borrower), 0, "source debt");
        assertEq(midnight.debt(destId, borrower), destUnits, "dest debt");
        assertNoResidue();
    }

    function testRollBorrowWithRepayAfterDestMaturity() public {
        openSourceLoan();
        vm.warp(destMarket.maturity + 1);
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);

        vm.prank(borrower);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.DestMarketMatured.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            type(uint256).max,
            type(uint64).max,
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
    }

    function testRollBorrowWithRepaySkipsRevertingOffer() public {
        openSourceLoan();
        Offer memory expiredOffer = makeOffer(destMarket, true, lender2, 0.97e18, 2 * DEBT);
        expiredOffer.expiry = vm.getBlockTimestamp() - 1;
        Offer memory partialOffer = makeOffer(destMarket, true, lender2, 0.96e18, DEBT / 2);
        Offer memory lastOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);

        OfferFill[] memory fills = new OfferFill[](3);
        fills[0] = OfferFill({offer: expiredOffer, ratifierData: hex"", units: type(uint256).max});
        fills[1] = OfferFill({offer: partialOffer, ratifierData: hex"", units: type(uint256).max});
        fills[2] = OfferFill({offer: lastOffer, ratifierData: hex"", units: type(uint256).max});

        uint256 partialAssets = (DEBT / 2).mulDivDown(sellerPrice(partialOffer, destId), WAD);
        uint256 destUnits = DEBT / 2 + (DEBT - partialAssets).mulDivUp(WAD, sellerPrice(lastOffer, destId));

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            type(uint256).max,
            netRate(DEBT, destUnits),
            collateralRolls(type(uint256).max),
            fills,
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        assertEq(midnight.debt(sourceId, borrower), 0, "source debt");
        assertEq(midnight.debt(destId, borrower), destUnits, "dest debt");
        assertEq(midnight.consumed(lender2, expiredOffer.group), 0, "expired offer");
        assertNoResidue();
    }

    function testRollBorrowWithRepayNetRateTooHigh() public {
        openSourceLoan();
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);
        uint256 destUnits = DEBT.mulDivUp(WAD, sellerPrice(destOffer, destId));

        vm.prank(borrower);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.NetRateTooHigh.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            type(uint256).max,
            netRate(DEBT, destUnits) - 1,
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
    }

    function testRollBorrowWithRepayOutOfOffers() public {
        openSourceLoan();
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, DEBT / 2);

        vm.prank(borrower);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.OutOfOffers.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            type(uint256).max,
            type(uint64).max,
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
    }

    /// @dev Without collateral on the destination market the takes are skipped because the borrower would be unhealthy.
    function testRollBorrowWithRepayWithoutCollateral() public {
        openSourceLoan();
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);

        vm.prank(borrower);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.OutOfOffers.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            type(uint256).max,
            type(uint64).max,
            new CollateralRoll[](0),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
    }

    /// @dev Moving more collateral than what the remaining source debt allows reverts.
    function testRollBorrowWithRepayUnhealthySource() public {
        openSourceLoan();
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);

        vm.prank(borrower);
        vm.expectRevert(IMidnight.UnhealthyBorrower.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            DEBT / 10,
            type(uint64).max,
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
    }

    function testRollBorrowWithRepayInconsistentCollateralToken() public {
        openSourceLoan();
        CollateralRoll[] memory rolls = collateralRolls(type(uint256).max);
        rolls[0].sourceCollateralIndex = 0;

        vm.prank(borrower);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.InconsistentCollateralToken.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket, destMarket, 0, 0, rolls, new OfferFill[](0), 0, address(0), vm.getBlockTimestamp()
        );
    }

    function testRollBorrowWithRepayInconsistentSideAndMarket() public {
        openSourceLoan();

        vm.startPrank(borrower);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.InconsistentSide.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            DEBT,
            type(uint64).max,
            collateralRolls(type(uint256).max),
            toFills(makeOffer(destMarket, false, lender2, 0.95e18, DEBT)),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
        vm.expectRevert(IMidnightTakeRollingBundlesV1.InconsistentMarket.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            DEBT,
            type(uint64).max,
            collateralRolls(type(uint256).max),
            toFills(makeOffer(sourceMarket, true, lender2, 0.95e18, DEBT)),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
        vm.stopPrank();
    }

    /// @dev A lender without liquidity can fund the destination offer with its credit on the source market, because the repaid units are withdrawable during the callback.
    function testRollBorrowWithRepayFundedBySourceCredit() public {
        for (uint256 i; i <= 6; i++) {
            midnight.setMarketSettlementFee(sourceId, i, 0);
            midnight.setMarketSettlementFee(destId, i, 0);
        }
        openSourceLoan();
        // The loan tokens of other users held by Midnight are used during the roll.
        deal(address(loanToken), address(midnight), DEBT);
        WithdrawBuyCallback callback = new WithdrawBuyCallback(midnight);
        vm.prank(lender);
        midnight.setIsAuthorized(address(callback), true, lender);
        Offer memory destOffer = makeOffer(destMarket, true, lender, 0.95e18, 2 * DEBT);
        destOffer.callback = address(callback);
        destOffer.callbackData = abi.encode(sourceMarket);
        uint256 destUnits = DEBT.mulDivUp(WAD, sellerPrice(destOffer, destId));

        assertEq(loanToken.balanceOf(lender), 0, "lender liquidity");
        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            type(uint256).max,
            netRate(DEBT, destUnits),
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        assertEq(midnight.debt(sourceId, borrower), 0, "source debt");
        assertEq(midnight.credit(sourceId, lender), 0, "source credit");
        assertEq(midnight.withdrawable(sourceId), 0, "source withdrawable");
        assertEq(midnight.debt(destId, borrower), destUnits, "dest debt");
        assertEq(midnight.credit(destId, lender), destUnits, "dest credit");
        assertEq(loanToken.balanceOf(address(midnight)), DEBT, "midnight balance");
        assertNoResidue();
    }

    /// @dev A reduce-only buy offer is taken up to the debt of its maker.
    function testRollBorrowWithRepayReduceOnlyOffer() public {
        openSourceLoan();
        openLoan(destMarket, lender2, borrower2, DEBT / 4, DEST_COLLATERAL_INDEX, COLLATERAL);
        deal(address(loanToken), lender2, 1000 * DEBT);
        deal(address(loanToken), borrower2, DEBT);
        Offer memory reduceOnlyOffer = makeOffer(destMarket, true, borrower2, 0.96e18, 2 * DEBT);
        reduceOnlyOffer.reduceOnly = true;
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            type(uint256).max,
            type(uint64).max,
            collateralRolls(type(uint256).max),
            toFills(reduceOnlyOffer, destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        assertEq(midnight.debt(destId, borrower2), 0, "maker debt");
        assertEq(midnight.credit(destId, borrower2), 0, "maker credit");
        assertEq(midnight.debt(sourceId, borrower), 0, "source debt");
        assertGt(midnight.debt(destId, borrower), DEBT, "dest debt");
        assertNoResidue();
    }

    /// @dev A buy offer with a callback is taken up to what the callback accepts to pay.
    function testRollBorrowWithRepayBuyerAssetsBound() public {
        openSourceLoan();
        uint256 assetsBound = DEBT / 4;
        BoundedBuyCallback callback = new BoundedBuyCallback(midnight, assetsBound);
        deal(address(loanToken), address(callback), DEBT);
        Offer memory boundedOffer = makeOffer(destMarket, true, lender2, 0.96e18, 2 * DEBT);
        boundedOffer.callback = address(callback);
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            type(uint256).max,
            type(uint64).max,
            collateralRolls(type(uint256).max),
            toFills(boundedOffer, destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        assertApproxEqAbs(DEBT - loanToken.balanceOf(address(callback)), assetsBound, 1e9, "callback payment");
        assertLe(DEBT - loanToken.balanceOf(address(callback)), assetsBound, "callback bound");
        assertEq(midnight.debt(sourceId, borrower), 0, "source debt");
        assertNoResidue();
    }

    /// @dev The roll reverts if the callback of a touched buy offer has no code.
    function testRollBorrowWithRepayCallbackWithoutCode() public {
        openSourceLoan();
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);
        destOffer.callback = makeAddr("callbackWithoutCode");

        vm.prank(borrower);
        vm.expectRevert();
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            type(uint256).max,
            type(uint64).max,
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
    }

    /// @dev A maker's callback cannot make Midnight call the repay callback during a roll.
    function testRollBorrowWithRepayReentrancy() public {
        openSourceLoan();
        ReentrantBuyCallback callback = new ReentrantBuyCallback(midnight, address(bundles));
        deal(address(loanToken), address(callback), 2 * DEBT);
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);
        destOffer.callback = address(callback);
        uint256 destUnits = DEBT.mulDivUp(WAD, sellerPrice(destOffer, destId));

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            type(uint256).max,
            netRate(DEBT, destUnits),
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        assertEq(
            callback.reentryError(),
            abi.encodeWithSelector(IMidnightTakeRollingBundlesV1.UnauthorizedCallback.selector),
            "reentry error"
        );
        assertEq(midnight.debt(sourceId, borrower), 0, "source debt");
        assertEq(midnight.debt(destId, borrower), destUnits, "dest debt");
        assertEq(midnight.collateral(destId, borrower, DEST_COLLATERAL_INDEX), COLLATERAL, "dest collat");
        assertNoResidue();
    }

    function testRollBorrowWithRepaySeveralCollaterals() public {
        Market memory otherDestMarket = sourceMarket;
        otherDestMarket.maturity = destMarket.maturity + 30 days;
        bytes32 otherDestId = midnight.touchMarket(otherDestMarket);
        ITestToken otherToken = ITestToken(sourceMarket.collateralParams[0].token);

        openSourceLoan();
        deal(address(otherToken), borrower, COLLATERAL);
        vm.startPrank(borrower);
        safeApprove(otherToken, address(midnight), type(uint256).max);
        midnight.supplyCollateral(sourceMarket, 0, COLLATERAL, borrower);
        vm.stopPrank();
        Offer memory destOffer = makeOffer(otherDestMarket, true, lender2, 0.95e18, 2 * DEBT);

        CollateralRoll[] memory rolls = new CollateralRoll[](2);
        rolls[0] = CollateralRoll({sourceCollateralIndex: 0, destCollateralIndex: 0, assets: type(uint256).max});
        rolls[1] = CollateralRoll({sourceCollateralIndex: 1, destCollateralIndex: 1, assets: COLLATERAL / 2});

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            otherDestMarket,
            type(uint256).max,
            type(uint64).max,
            rolls,
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        assertEq(midnight.collateral(sourceId, borrower, 0), 0, "source collat 0");
        assertEq(midnight.collateral(sourceId, borrower, 1), COLLATERAL / 2, "source collat 1");
        assertEq(midnight.collateral(otherDestId, borrower, 0), COLLATERAL, "dest collat 0");
        assertEq(midnight.collateral(otherDestId, borrower, 1), COLLATERAL / 2, "dest collat 1");
        assertEq(midnight.debt(sourceId, borrower), 0, "source debt");
        assertEq(otherToken.balanceOf(address(bundles)), 0, "other collateral token residue");
        assertNoResidue();
    }

    /// @dev Nothing requires the destination market to be different from the source market.
    function testRollBorrowWithRepaySameMarket() public {
        openSourceLoan();
        Offer memory offer = makeOffer(sourceMarket, true, lender2, 0.95e18, 2 * DEBT);
        uint256 newUnits = DEBT.mulDivUp(WAD, sellerPrice(offer, sourceId));

        CollateralRoll[] memory rolls = new CollateralRoll[](1);
        rolls[0] = CollateralRoll({
            sourceCollateralIndex: SOURCE_COLLATERAL_INDEX,
            destCollateralIndex: SOURCE_COLLATERAL_INDEX,
            assets: type(uint256).max
        });

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            sourceMarket,
            type(uint256).max,
            type(uint64).max,
            rolls,
            toFills(offer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        assertEq(midnight.debt(sourceId, borrower), newUnits, "debt");
        assertEq(midnight.collateral(sourceId, borrower, SOURCE_COLLATERAL_INDEX), COLLATERAL, "collat");
        assertEq(midnight.withdrawable(sourceId), DEBT, "withdrawable");
        assertNoResidue();
    }

    /// ROLL BORROW WITH BUY ///

    /// @dev Gives Blue the loan assets that the borrow roll with buy flash loans.
    function fundFlashLoan() internal {
        deal(address(loanToken), address(blue), DEBT);
    }

    function testRollBorrowWithBuy(uint256 units, uint256 referralFeePct) public {
        units = bound(units, 1e9, DEBT);
        referralFeePct = bound(referralFeePct, 0, 0.01e18);
        openSourceLoan();
        fundFlashLoan();
        // The destination position is collateralized beforehand so that any amount of collateral can be moved.
        deal(address(collateralToken), borrower, COLLATERAL);
        vm.prank(borrower);
        midnight.supplyCollateral(destMarket, DEST_COLLATERAL_INDEX, COLLATERAL, borrower);
        // The lender exits the source market with two offers.
        Offer memory sourceOffer0 = makeOffer(sourceMarket, false, lender, 0.98e18, DEBT / 4);
        Offer memory sourceOffer1 = makeOffer(sourceMarket, false, lender, 0.99e18, DEBT);
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);

        uint256 units0 = UtilsLib.min(units, DEBT / 4);
        uint256 buyerAssets = units0.mulDivUp(buyerPrice(sourceOffer0, sourceId), WAD)
            + (units - units0).mulDivUp(buyerPrice(sourceOffer1, sourceId), WAD);
        uint256 lenderAssets = units0.mulDivUp(sellerPrice(sourceOffer0, sourceId), WAD)
            + (units - units0).mulDivUp(sellerPrice(sourceOffer1, sourceId), WAD);
        uint256 referralFeeAssets = buyerAssets.mulDivDown(referralFeePct, WAD - referralFeePct);
        uint256 destUnits = (buyerAssets + referralFeeAssets).mulDivUp(WAD, sellerPrice(destOffer, destId));
        uint256 borrowerBalance = loanToken.balanceOf(borrower);
        uint256 lenderBalance = loanToken.balanceOf(lender);

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            units,
            buyerAssets,
            netRate(buyerAssets, destUnits),
            false,
            toFills(sourceOffer0, sourceOffer1),
            collateralRolls(0),
            toFills(destOffer),
            referralFeePct,
            referralFeeRecipient,
            vm.getBlockTimestamp()
        );

        assertEq(midnight.debt(sourceId, borrower), DEBT - units, "source debt");
        assertEq(midnight.credit(sourceId, lender), DEBT - units, "source credit");
        assertEq(midnight.withdrawable(sourceId), 0, "source withdrawable");
        assertEq(midnight.debt(destId, borrower), destUnits, "dest debt");
        assertEq(loanToken.balanceOf(borrower), borrowerBalance, "borrower balance");
        assertEq(loanToken.balanceOf(lender), lenderBalance + lenderAssets, "lender balance");
        assertEq(loanToken.balanceOf(referralFeeRecipient), referralFeeAssets, "referral fee");
        assertEq(loanToken.balanceOf(address(blue)), DEBT, "flash loan repaid");
        assertNoResidue();
    }

    /// @dev Source offers that cannot be taken are skipped, whether they have no takeable units or their take reverts.
    function testRollBorrowWithBuyFullPositionSkipsOffers() public {
        openSourceLoan();
        fundFlashLoan();
        Offer memory cancelledOffer = makeOffer(sourceMarket, false, lender, 0.98e18, DEBT);
        vm.prank(lender);
        midnight.setConsumed(cancelledOffer.group, type(uint128).max, lender);
        Offer memory expiredOffer = makeOffer(sourceMarket, false, lender, 0.98e18, DEBT);
        expiredOffer.expiry = vm.getBlockTimestamp() - 1;
        Offer memory sourceOffer = makeOffer(sourceMarket, false, lender, 0.99e18, DEBT);
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);

        uint256 buyerAssets = DEBT.mulDivUp(buyerPrice(sourceOffer, sourceId), WAD);
        uint256 destUnits = buyerAssets.mulDivUp(WAD, sellerPrice(destOffer, destId));

        OfferFill[] memory sourceFills = new OfferFill[](3);
        sourceFills[0] = toFills(cancelledOffer)[0];
        sourceFills[1] = toFills(expiredOffer)[0];
        sourceFills[2] = toFills(sourceOffer)[0];

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            type(uint256).max,
            buyerAssets,
            netRate(buyerAssets, destUnits),
            false,
            sourceFills,
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        assertEq(midnight.debt(sourceId, borrower), 0, "source debt");
        assertEq(midnight.credit(sourceId, lender), 0, "source credit");
        assertEq(midnight.collateralBitmap(sourceId, borrower), 0, "source collat bitmap");
        assertEq(midnight.debt(destId, borrower), destUnits, "dest debt");
        assertEq(midnight.collateral(destId, borrower, DEST_COLLATERAL_INDEX), COLLATERAL, "dest collat");
        assertEq(loanToken.balanceOf(address(blue)), DEBT, "flash loan repaid");
        assertNoResidue();
    }

    /// @dev The lender exiting the source market can lend on the destination market with the proceeds.
    function testRollBorrowWithBuyFundedBySourceProceeds() public {
        openSourceLoan();
        fundFlashLoan();
        Offer memory sourceOffer = makeOffer(sourceMarket, false, lender, 0.99e18, DEBT);
        Offer memory destOffer = makeOffer(destMarket, true, lender, 0.95e18, 2 * DEBT);
        // The lender only has to bring the settlement fees.
        deal(address(loanToken), lender, DEBT / 50);

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            type(uint256).max,
            DEBT,
            type(uint64).max,
            false,
            toFills(sourceOffer),
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        assertEq(midnight.debt(sourceId, borrower), 0, "source debt");
        assertEq(midnight.credit(sourceId, lender), 0, "source credit");
        assertEq(midnight.credit(destId, lender), midnight.debt(destId, borrower), "dest credit");
        assertLt(loanToken.balanceOf(lender), DEBT / 50, "lender balance");
        assertNoResidue();
    }

    /// @dev The debt cannot be bought back for more than maxBuyerAssets, as the flash loan would not cover it.
    function testRollBorrowWithBuyMaxBuyerAssets() public {
        openSourceLoan();
        fundFlashLoan();
        Offer memory sourceOffer = makeOffer(sourceMarket, false, lender, 0.99e18, DEBT);
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);
        uint256 buyerAssets = DEBT.mulDivUp(buyerPrice(sourceOffer, sourceId), WAD);

        vm.prank(borrower);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.OutOfOffers.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            type(uint256).max,
            buyerAssets - 1,
            type(uint64).max,
            false,
            toFills(sourceOffer),
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            type(uint256).max,
            buyerAssets,
            type(uint64).max,
            false,
            toFills(sourceOffer),
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        assertEq(midnight.debt(sourceId, borrower), 0, "source debt");
        assertNoResidue();
    }

    function testRollBorrowWithBuyNetRateTooHigh() public {
        openSourceLoan();
        fundFlashLoan();
        Offer memory sourceOffer = makeOffer(sourceMarket, false, lender, 0.99e18, DEBT);
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);
        uint256 buyerAssets = DEBT.mulDivUp(buyerPrice(sourceOffer, sourceId), WAD);
        uint256 destUnits = buyerAssets.mulDivUp(WAD, sellerPrice(destOffer, destId));

        vm.prank(borrower);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.NetRateTooHigh.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            type(uint256).max,
            DEBT,
            netRate(buyerAssets, destUnits) - 1,
            false,
            toFills(sourceOffer),
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
    }

    /// @dev The roll reverts if Blue does not hold the loan assets to flash loan.
    function testRollBorrowWithBuyNoFlashLoanLiquidity() public {
        openSourceLoan();
        deal(address(loanToken), address(blue), DEBT - 1);
        Offer memory sourceOffer = makeOffer(sourceMarket, false, lender, 0.99e18, DEBT);
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);

        vm.prank(borrower);
        vm.expectRevert();
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            type(uint256).max,
            DEBT,
            type(uint64).max,
            false,
            toFills(sourceOffer),
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
    }

    function testRollBorrowWithBuyOutOfSourceOffers() public {
        openSourceLoan();
        fundFlashLoan();
        Offer memory sourceOffer = makeOffer(sourceMarket, false, lender, 0.99e18, DEBT / 2);
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);

        vm.prank(borrower);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.OutOfOffers.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            type(uint256).max,
            DEBT,
            type(uint64).max,
            false,
            toFills(sourceOffer),
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
    }

    /// @dev With repayEnabled, what the source offers do not fill is repaid at face value with the flash loan.
    function testRollBorrowWithBuyRepaysRemaining(uint256 offerUnits) public {
        offerUnits = bound(offerUnits, 0, DEBT);
        openSourceLoan();
        fundFlashLoan();
        Offer memory sourceOffer = makeOffer(sourceMarket, false, lender, 0.99e18, offerUnits);
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);

        uint256 buyerAssets = offerUnits.mulDivUp(buyerPrice(sourceOffer, sourceId), WAD) + (DEBT - offerUnits);
        uint256 destUnits = buyerAssets.mulDivUp(WAD, sellerPrice(destOffer, destId));
        uint256 borrowerBalance = loanToken.balanceOf(borrower);

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            type(uint256).max,
            DEBT,
            netRate(buyerAssets, destUnits),
            true,
            toFills(sourceOffer),
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        assertEq(midnight.debt(sourceId, borrower), 0, "source debt");
        assertEq(midnight.credit(sourceId, lender), DEBT - offerUnits, "source credit");
        assertEq(midnight.withdrawable(sourceId), DEBT - offerUnits, "source withdrawable");
        assertEq(midnight.debt(destId, borrower), destUnits, "dest debt");
        assertEq(loanToken.balanceOf(borrower), borrowerBalance, "borrower balance");
        assertEq(loanToken.balanceOf(address(blue)), DEBT, "flash loan repaid");
        assertNoResidue();
    }

    /// @dev The repayment is paid with the flash loan, so maxBuyerAssets must cover it.
    function testRollBorrowWithBuyRepayAboveMaxBuyerAssets() public {
        openSourceLoan();
        fundFlashLoan();
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);
        OfferFill[] memory noFills = new OfferFill[](0);

        vm.prank(borrower);
        vm.expectRevert();
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            type(uint256).max,
            DEBT - 1,
            type(uint64).max,
            true,
            noFills,
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
    }

    /// @dev Nothing requires the destination market to be different from the source market.
    function testRollBorrowWithBuySameMarket() public {
        openSourceLoan();
        fundFlashLoan();
        Offer memory sellOffer = makeOffer(sourceMarket, false, lender, 0.99e18, DEBT);
        Offer memory buyOffer = makeOffer(sourceMarket, true, lender2, 0.95e18, 2 * DEBT);
        uint256 buyerAssets = DEBT.mulDivUp(buyerPrice(sellOffer, sourceId), WAD);
        uint256 newUnits = buyerAssets.mulDivUp(WAD, sellerPrice(buyOffer, sourceId));

        CollateralRoll[] memory rolls = new CollateralRoll[](1);
        rolls[0] = CollateralRoll({
            sourceCollateralIndex: SOURCE_COLLATERAL_INDEX,
            destCollateralIndex: SOURCE_COLLATERAL_INDEX,
            assets: type(uint256).max
        });

        vm.prank(borrower);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            sourceMarket,
            type(uint256).max,
            DEBT,
            type(uint64).max,
            false,
            toFills(sellOffer),
            rolls,
            toFills(buyOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );

        assertEq(midnight.debt(sourceId, borrower), newUnits, "debt");
        assertEq(midnight.credit(sourceId, lender), 0, "seller credit");
        assertEq(midnight.credit(sourceId, lender2), newUnits, "buyer credit");
        assertEq(midnight.collateral(sourceId, borrower, SOURCE_COLLATERAL_INDEX), COLLATERAL, "collat");
        assertEq(loanToken.balanceOf(address(blue)), DEBT, "flash loan repaid");
        assertNoResidue();
    }

    function testRollBorrowWithBuyOutOfDestOffers() public {
        openSourceLoan();
        fundFlashLoan();
        Offer memory sourceOffer = makeOffer(sourceMarket, false, lender, 0.99e18, DEBT);
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, DEBT / 2);

        vm.prank(borrower);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.OutOfOffers.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            type(uint256).max,
            DEBT,
            type(uint64).max,
            false,
            toFills(sourceOffer),
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
    }

    /// @dev Only debt can be bought back: the roll never gives credit on the source market.
    function testRollBorrowWithBuyNotReduceOnly() public {
        openSourceLoan();
        fundFlashLoan();
        Offer memory sourceOffer = makeOffer(sourceMarket, false, lender, 0.99e18, 2 * DEBT);

        vm.prank(borrower);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.NotReduceOnly.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            DEBT + 1,
            DEBT,
            type(uint64).max,
            false,
            toFills(sourceOffer),
            collateralRolls(type(uint256).max),
            new OfferFill[](0),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
    }

    function testRollBorrowWithBuyInconsistentSideAndMarket() public {
        openSourceLoan();
        fundFlashLoan();

        vm.startPrank(borrower);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.InconsistentSide.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            DEBT,
            DEBT,
            type(uint64).max,
            false,
            toFills(makeOffer(sourceMarket, true, lender2, 0.99e18, DEBT)),
            collateralRolls(type(uint256).max),
            new OfferFill[](0),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
        vm.expectRevert(IMidnightTakeRollingBundlesV1.InconsistentMarket.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            DEBT,
            DEBT,
            type(uint64).max,
            false,
            toFills(makeOffer(destMarket, false, lender, 0.99e18, DEBT)),
            collateralRolls(type(uint256).max),
            new OfferFill[](0),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
        vm.stopPrank();
    }

    function testRollBorrowWithBuyCommonChecks() public {
        OfferFill[] memory noFills = new OfferFill[](0);
        CollateralRoll[] memory noRolls = new CollateralRoll[](0);
        Market memory otherMarket = destMarket;
        otherMarket.loanToken = address(collateralToken);

        vm.expectRevert(IMidnightTakeRollingBundlesV1.DeadlinePassed.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket,
            destMarket,
            0,
            0,
            0,
            false,
            noFills,
            noRolls,
            noFills,
            0,
            address(0),
            vm.getBlockTimestamp() - 1
        );
        vm.expectRevert(IMidnightTakeRollingBundlesV1.PctExceeded.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket, destMarket, 0, 0, 0, false, noFills, noRolls, noFills, WAD, address(0), vm.getBlockTimestamp()
        );
        vm.expectRevert(IMidnightTakeRollingBundlesV1.InconsistentLoanToken.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket, otherMarket, 0, 0, 0, false, noFills, noRolls, noFills, 0, address(0), vm.getBlockTimestamp()
        );
        vm.warp(destMarket.maturity + 1);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.DestMarketMatured.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithBuy(
            sourceMarket, destMarket, 0, 0, 0, false, noFills, noRolls, noFills, 0, address(0), vm.getBlockTimestamp()
        );
    }

    /// @dev The flash loan callback is only callable by Blue, which only calls it for the flash loans taken by the bundle.
    function testFlashLoanCallbackNotCallable(address caller, uint256 assets, bytes memory data) public {
        vm.assume(caller != address(blue));
        vm.prank(caller);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.UnauthorizedCallback.selector);
        bundles.onMorphoFlashLoan(assets, data);
    }

    /// ROLL LEND WITH SELL ///

    function testRollLendWithSell(uint256 units, uint256 referralFeePct) public {
        units = bound(units, 1e9, DEBT);
        referralFeePct = bound(referralFeePct, 0, 0.01e18);
        openSourceLoan();
        Offer memory sourceOffer0 = makeOffer(sourceMarket, true, lender2, 0.99e18, DEBT / 4);
        Offer memory sourceOffer1 = makeOffer(sourceMarket, true, lender2, 0.98e18, DEBT);
        Offer memory destOffer = makeDestSellOffer();

        uint256 units0 = UtilsLib.min(units, DEBT / 4);
        uint256 sellerAssets = units0.mulDivDown(sellerPrice(sourceOffer0, sourceId), WAD)
            + (units - units0).mulDivDown(sellerPrice(sourceOffer1, sourceId), WAD);
        uint256 referralFeeAssets = sellerAssets.mulDivDown(referralFeePct, WAD);
        uint256 destUnits = (sellerAssets - referralFeeAssets).mulDivDown(WAD, buyerPrice(destOffer, destId));

        vm.prank(lender);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket,
            destMarket,
            units,
            sellerAssets * WAD / units,
            lendNetRateFromNow(sellerAssets, destUnits),
            toFills(sourceOffer0, sourceOffer1),
            toFills(destOffer),
            referralFeePct,
            referralFeeRecipient,
            0,
            vm.getBlockTimestamp()
        );

        assertEq(midnight.credit(sourceId, lender), DEBT - units, "source credit");
        assertEq(midnight.credit(sourceId, lender2), units, "source buyer credit");
        assertEq(midnight.debt(sourceId, lender), 0, "source debt");
        assertEq(midnight.credit(destId, lender), destUnits, "dest credit");
        assertEq(midnight.debt(destId, borrower2), destUnits, "dest debt");
        assertEq(loanToken.balanceOf(lender), 0, "lender balance");
        assertEq(loanToken.balanceOf(referralFeeRecipient), referralFeeAssets, "referral fee");
        assertNoResidue();
    }

    /// @dev What is withdrawable on the source market is withdrawn at face value first, and only the rest is sold.
    function testRollLendWithSellWithdrawsFirst(uint256 units, uint256 repaidUnits) public {
        units = bound(units, 1e9, DEBT);
        repaidUnits = bound(repaidUnits, 1, DEBT);
        openSourceLoan();
        repaySource(repaidUnits);
        Offer memory sourceOffer = makeOffer(sourceMarket, true, lender2, 0.98e18, DEBT);
        Offer memory destOffer = makeDestSellOffer();

        uint256 withdrawUnits = UtilsLib.min(units, repaidUnits);
        uint256 sellerAssets =
            withdrawUnits + (units - withdrawUnits).mulDivDown(sellerPrice(sourceOffer, sourceId), WAD);
        uint256 destUnits = sellerAssets.mulDivDown(WAD, buyerPrice(destOffer, destId));

        vm.prank(lender);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket,
            destMarket,
            units,
            sellerAssets * WAD / units,
            lendNetRateFromNow(sellerAssets, destUnits),
            toFills(sourceOffer),
            toFills(destOffer),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );

        assertEq(midnight.credit(sourceId, lender), DEBT - units, "source credit");
        assertEq(midnight.withdrawable(sourceId), repaidUnits - withdrawUnits, "source withdrawable");
        assertEq(midnight.credit(sourceId, lender2), units - withdrawUnits, "source buyer credit");
        assertEq(midnight.credit(destId, lender), destUnits, "dest credit");
        assertEq(loanToken.balanceOf(lender), 0, "lender balance");
        assertNoResidue();
    }

    /// @dev Nothing requires the destination market to be different from the source market.
    function testRollLendWithSellSameMarket() public {
        openSourceLoan();
        Offer memory buyOffer = makeOffer(sourceMarket, true, lender2, 0.98e18, DEBT);
        Offer memory sellOffer = makeSourceSellOffer();
        uint256 sellerAssets = DEBT.mulDivDown(sellerPrice(buyOffer, sourceId), WAD);
        uint256 newUnits = sellerAssets.mulDivDown(WAD, buyerPrice(sellOffer, sourceId));

        vm.prank(lender);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket,
            sourceMarket,
            type(uint256).max,
            sellerAssets * WAD / DEBT,
            0,
            toFills(buyOffer),
            toFills(sellOffer),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );

        assertEq(midnight.credit(sourceId, lender), newUnits, "credit");
        assertEq(midnight.credit(sourceId, lender2), DEBT, "buyer credit");
        assertEq(midnight.debt(sourceId, borrower2), newUnits, "seller debt");
        assertEq(loanToken.balanceOf(lender), 0, "lender balance");
        assertNoResidue();
    }

    function testRollLendWithSellFullPositionSkipsRevertingOffer() public {
        openSourceLoan();
        Offer memory expiredOffer = makeOffer(sourceMarket, true, lender2, 0.99e18, DEBT);
        expiredOffer.expiry = vm.getBlockTimestamp() - 1;
        Offer memory sourceOffer = makeOffer(sourceMarket, true, lender2, 0.98e18, DEBT);
        Offer memory destOffer = makeDestSellOffer();

        uint256 sellerAssets = DEBT.mulDivDown(sellerPrice(sourceOffer, sourceId), WAD);
        uint256 destUnits = sellerAssets.mulDivDown(WAD, buyerPrice(destOffer, destId));

        vm.prank(lender);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket,
            destMarket,
            type(uint256).max,
            sellerAssets * WAD / DEBT,
            lendNetRateFromNow(sellerAssets, destUnits),
            toFills(expiredOffer, sourceOffer),
            toFills(destOffer),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );

        assertEq(midnight.credit(sourceId, lender), 0, "source credit");
        assertEq(midnight.credit(destId, lender), destUnits, "dest credit");
        assertEq(midnight.consumed(lender2, expiredOffer.group), 0, "expired offer");
        assertNoResidue();
    }

    function testRollLendWithSellNetRateTooLow() public {
        openSourceLoan();
        Offer memory sourceOffer = makeOffer(sourceMarket, true, lender2, 0.98e18, DEBT);
        Offer memory destOffer = makeDestSellOffer();
        uint256 sellerAssets = DEBT.mulDivDown(sellerPrice(sourceOffer, sourceId), WAD);
        uint256 destUnits = sellerAssets.mulDivDown(WAD, buyerPrice(destOffer, destId));

        vm.prank(lender);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.NetRateTooLow.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket,
            destMarket,
            DEBT,
            0,
            lendNetRateFromNow(sellerAssets, destUnits) + 1,
            toFills(sourceOffer),
            toFills(destOffer),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );
    }

    function testRollLendWithSellSellerPriceTooLow() public {
        openSourceLoan();
        Offer memory sourceOffer = makeOffer(sourceMarket, true, lender2, 0.98e18, DEBT);
        Offer memory destOffer = makeDestSellOffer();
        uint256 sellerAssets = DEBT.mulDivDown(sellerPrice(sourceOffer, sourceId), WAD);

        vm.prank(lender);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.SellerPriceTooLow.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket,
            destMarket,
            DEBT,
            sellerAssets * WAD / DEBT + 1,
            0,
            toFills(sourceOffer),
            toFills(destOffer),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );
    }

    /// @dev Only credit can be sold: the roll never opens debt on the source market.
    function testRollLendWithSellNotReduceOnly() public {
        openSourceLoan();
        Offer memory sourceOffer = makeOffer(sourceMarket, true, lender2, 0.98e18, 2 * DEBT);

        vm.prank(lender);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.NotReduceOnly.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket,
            destMarket,
            DEBT + 1,
            0,
            0,
            toFills(sourceOffer),
            new OfferFill[](0),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );
    }

    function testRollLendWithSellOutOfSourceOffers() public {
        openSourceLoan();
        Offer memory sourceOffer = makeOffer(sourceMarket, true, lender2, 0.98e18, DEBT / 2);

        vm.prank(lender);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.OutOfOffers.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket,
            destMarket,
            DEBT,
            0,
            0,
            toFills(sourceOffer),
            new OfferFill[](0),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );
    }

    function testRollLendWithSellOutOfDestOffers() public {
        openSourceLoan();
        Offer memory sourceOffer = makeOffer(sourceMarket, true, lender2, 0.98e18, DEBT);

        vm.prank(lender);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.OutOfOffers.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket,
            destMarket,
            DEBT,
            0,
            0,
            toFills(sourceOffer),
            new OfferFill[](0),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );
    }

    function testRollLendWithSellContinuousFeeAboveMax() public {
        openSourceLoan();
        midnight.setMarketContinuousFee(destId, MAX_CONTINUOUS_FEE);
        Offer memory sourceOffer = makeOffer(sourceMarket, true, lender2, 0.98e18, DEBT);
        Offer memory destOffer = makeDestSellOffer();

        vm.prank(lender);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.ContinuousFeeAboveMax.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket,
            destMarket,
            DEBT,
            0,
            0,
            toFills(sourceOffer),
            toFills(destOffer),
            0,
            address(0),
            MAX_CONTINUOUS_FEE - 1,
            vm.getBlockTimestamp()
        );
    }

    function testRollLendWithSellInconsistentSideAndMarket() public {
        openSourceLoan();
        Offer memory sourceOffer = makeOffer(sourceMarket, true, lender2, 0.98e18, DEBT);

        vm.startPrank(lender);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.InconsistentSide.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket,
            destMarket,
            DEBT,
            0,
            0,
            toFills(makeOffer(sourceMarket, false, lender2, 0.98e18, DEBT)),
            new OfferFill[](0),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );
        vm.expectRevert(IMidnightTakeRollingBundlesV1.InconsistentMarket.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket,
            destMarket,
            DEBT,
            0,
            0,
            toFills(sourceOffer),
            toFills(makeOffer(sourceMarket, false, borrower2, 0.95e18, DEBT)),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );
        vm.stopPrank();
    }

    function testRollLendWithSellAfterDestMaturity() public {
        vm.warp(destMarket.maturity + 1);

        vm.prank(lender);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.DestMarketMatured.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket,
            destMarket,
            0,
            0,
            0,
            new OfferFill[](0),
            new OfferFill[](0),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );
    }

    /// @dev Nothing requires the destination market to mature later than the source market.
    function testRollLendWithSellEarlierDestMaturity() public {
        openLoan(destMarket, lender, borrower, DEBT, DEST_COLLATERAL_INDEX, COLLATERAL);
        Offer memory sourceOffer = makeOffer(destMarket, true, lender2, 0.95e18, DEBT);
        deal(address(collateralToken), borrower2, COLLATERAL);
        vm.prank(borrower2);
        midnight.supplyCollateral(sourceMarket, SOURCE_COLLATERAL_INDEX, COLLATERAL, borrower2);
        Offer memory destOffer = makeOffer(sourceMarket, false, borrower2, 0.98e18, 2 * DEBT);

        uint256 sellerAssets = DEBT.mulDivDown(sellerPrice(sourceOffer, destId), WAD);
        uint256 destUnits = sellerAssets.mulDivDown(WAD, buyerPrice(destOffer, sourceId));
        assertLt(destUnits, DEBT, "fewer units");

        vm.prank(lender);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            destMarket,
            sourceMarket,
            DEBT,
            sellerAssets * WAD / DEBT,
            0,
            toFills(sourceOffer),
            toFills(destOffer),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );

        assertEq(midnight.credit(destId, lender), 0, "later market credit");
        assertEq(midnight.credit(sourceId, lender), destUnits, "earlier market credit");
        assertNoResidue();
    }

    function testRollLendWithSellCommonChecks() public {
        OfferFill[] memory noFills = new OfferFill[](0);
        Market memory otherMarket = destMarket;
        otherMarket.loanToken = address(collateralToken);

        vm.expectRevert(IMidnightTakeRollingBundlesV1.DeadlinePassed.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket, destMarket, 0, 0, 0, noFills, noFills, 0, address(0), 0, vm.getBlockTimestamp() - 1
        );
        vm.expectRevert(IMidnightTakeRollingBundlesV1.PctExceeded.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket, destMarket, 0, 0, 0, noFills, noFills, WAD, address(0), 0, vm.getBlockTimestamp()
        );
        vm.expectRevert(IMidnightTakeRollingBundlesV1.InconsistentLoanToken.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithSell(
            sourceMarket, otherMarket, 0, 0, 0, noFills, noFills, 0, address(0), 0, vm.getBlockTimestamp()
        );
    }

    /// ROLL LEND WITH WITHDRAW ///

    function testRollLendWithWithdraw(uint256 repaidUnits, uint256 units, uint256 referralFeePct) public {
        repaidUnits = bound(repaidUnits, 1e9, DEBT);
        units = bound(units, 1e9, repaidUnits);
        referralFeePct = bound(referralFeePct, 0, 0.01e18);
        openSourceLoan();
        repaySource(repaidUnits);
        Offer memory destOffer = makeDestSellOffer();

        uint256 referralFeeAssets = units.mulDivDown(referralFeePct, WAD);
        uint256 destUnits = (units - referralFeeAssets).mulDivDown(WAD, buyerPrice(destOffer, destId));

        vm.prank(lender);
        bundles.midnightTakeRollingBundlesV1RollLendWithWithdraw(
            sourceMarket,
            destMarket,
            units,
            lendNetRateFromNow(units, destUnits),
            toFills(destOffer),
            referralFeePct,
            referralFeeRecipient,
            0,
            vm.getBlockTimestamp()
        );

        assertEq(midnight.credit(sourceId, lender), DEBT - units, "source credit");
        assertEq(midnight.withdrawable(sourceId), repaidUnits - units, "source withdrawable");
        assertEq(midnight.credit(destId, lender), destUnits, "dest credit");
        assertEq(midnight.debt(destId, borrower2), destUnits, "dest debt");
        assertEq(loanToken.balanceOf(lender), 0, "lender balance");
        assertEq(loanToken.balanceOf(referralFeeRecipient), referralFeeAssets, "referral fee");
        assertNoResidue();
    }

    /// @dev Rolling the max is capped by what was repaid on the source market.
    function testRollLendWithWithdrawMax(uint256 repaidUnits) public {
        repaidUnits = bound(repaidUnits, 0, DEBT);
        openSourceLoan();
        repaySource(repaidUnits);
        Offer memory destOffer = makeDestSellOffer();

        vm.prank(lender);
        bundles.midnightTakeRollingBundlesV1RollLendWithWithdraw(
            sourceMarket, destMarket, type(uint256).max, 0, toFills(destOffer), 0, address(0), 0, vm.getBlockTimestamp()
        );

        assertEq(midnight.credit(sourceId, lender), DEBT - repaidUnits, "source credit");
        assertEq(midnight.withdrawable(sourceId), 0, "source withdrawable");
        assertEq(
            midnight.credit(destId, lender), repaidUnits.mulDivDown(WAD, buyerPrice(destOffer, destId)), "dest credit"
        );
        assertNoResidue();
    }

    function testRollLendWithWithdrawAfterSourceMaturity() public {
        openSourceLoan();
        vm.warp(sourceMarket.maturity + 1);
        repaySource(DEBT);
        Offer memory destOffer = makeDestSellOffer();
        uint256 destUnits = DEBT.mulDivDown(WAD, buyerPrice(destOffer, destId));

        vm.prank(lender);
        bundles.midnightTakeRollingBundlesV1RollLendWithWithdraw(
            sourceMarket,
            destMarket,
            type(uint256).max,
            lendNetRateFromNow(DEBT, destUnits),
            toFills(destOffer),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );

        assertEq(midnight.credit(sourceId, lender), 0, "source credit");
        assertEq(midnight.credit(destId, lender), destUnits, "dest credit");
        assertNoResidue();
    }

    function testRollLendWithWithdrawNetRateTooLow() public {
        openSourceLoan();
        repaySource(DEBT);
        Offer memory destOffer = makeDestSellOffer();
        uint256 destUnits = DEBT.mulDivDown(WAD, buyerPrice(destOffer, destId));

        vm.prank(lender);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.NetRateTooLow.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithWithdraw(
            sourceMarket,
            destMarket,
            DEBT,
            lendNetRateFromNow(DEBT, destUnits) + 1,
            toFills(destOffer),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );
    }

    /// @dev Only what was repaid on the source market can be withdrawn.
    /// @dev Nothing requires the destination market to be different from the source market.
    function testRollLendWithWithdrawSameMarket() public {
        openSourceLoan();
        repaySource(DEBT);
        Offer memory sellOffer = makeSourceSellOffer();
        uint256 newUnits = DEBT.mulDivDown(WAD, buyerPrice(sellOffer, sourceId));

        vm.prank(lender);
        bundles.midnightTakeRollingBundlesV1RollLendWithWithdraw(
            sourceMarket,
            sourceMarket,
            type(uint256).max,
            0,
            toFills(sellOffer),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );

        assertEq(midnight.credit(sourceId, lender), newUnits, "credit");
        assertEq(midnight.withdrawable(sourceId), 0, "withdrawable");
        assertEq(midnight.debt(sourceId, borrower2), newUnits, "seller debt");
        assertEq(loanToken.balanceOf(lender), 0, "lender balance");
        assertNoResidue();
    }

    function testRollLendWithWithdrawNotWithdrawable() public {
        openSourceLoan();

        vm.prank(lender);
        vm.expectRevert(stdError.arithmeticError);
        bundles.midnightTakeRollingBundlesV1RollLendWithWithdraw(
            sourceMarket, destMarket, DEBT, 0, new OfferFill[](0), 0, address(0), 0, vm.getBlockTimestamp()
        );
    }

    function testRollLendWithWithdrawOutOfOffers() public {
        openSourceLoan();
        repaySource(DEBT);

        vm.prank(lender);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.OutOfOffers.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithWithdraw(
            sourceMarket, destMarket, DEBT, 0, new OfferFill[](0), 0, address(0), 0, vm.getBlockTimestamp()
        );
    }

    function testRollLendWithWithdrawContinuousFeeAboveMax() public {
        openSourceLoan();
        repaySource(DEBT);
        midnight.setMarketContinuousFee(destId, MAX_CONTINUOUS_FEE);
        Offer memory destOffer = makeDestSellOffer();

        vm.prank(lender);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.ContinuousFeeAboveMax.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithWithdraw(
            sourceMarket,
            destMarket,
            DEBT,
            0,
            toFills(destOffer),
            0,
            address(0),
            MAX_CONTINUOUS_FEE - 1,
            vm.getBlockTimestamp()
        );
    }

    /// @dev A reduce-only sell offer is taken up to the credit of its maker.
    function testRollLendWithWithdrawReduceOnlyOffer() public {
        openSourceLoan();
        repaySource(DEBT);
        openLoan(destMarket, lender2, borrower2, DEBT / 4, DEST_COLLATERAL_INDEX, COLLATERAL);
        Offer memory reduceOnlyOffer = makeOffer(destMarket, false, lender2, 0.94e18, 2 * DEBT);
        reduceOnlyOffer.reduceOnly = true;
        Offer memory destOffer = makeDestSellOffer();

        vm.prank(lender);
        bundles.midnightTakeRollingBundlesV1RollLendWithWithdraw(
            sourceMarket,
            destMarket,
            DEBT,
            0,
            toFills(reduceOnlyOffer, destOffer),
            0,
            address(0),
            0,
            vm.getBlockTimestamp()
        );

        assertEq(midnight.credit(destId, lender2), 0, "maker credit");
        assertEq(midnight.debt(destId, lender2), 0, "maker debt");
        assertEq(midnight.credit(sourceId, lender), 0, "source credit");
        assertGt(midnight.credit(destId, lender), DEBT, "dest credit");
        assertNoResidue();
    }

    function testRollLendWithWithdrawAfterDestMaturity() public {
        vm.warp(destMarket.maturity + 1);

        vm.prank(lender);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.DestMarketMatured.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithWithdraw(
            sourceMarket, destMarket, 0, 0, new OfferFill[](0), 0, address(0), 0, vm.getBlockTimestamp()
        );
    }

    function testRollLendWithWithdrawCommonChecks() public {
        OfferFill[] memory noFills = new OfferFill[](0);
        Market memory otherMarket = destMarket;
        otherMarket.loanToken = address(collateralToken);

        vm.expectRevert(IMidnightTakeRollingBundlesV1.DeadlinePassed.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithWithdraw(
            sourceMarket, destMarket, 0, 0, noFills, 0, address(0), 0, vm.getBlockTimestamp() - 1
        );
        vm.expectRevert(IMidnightTakeRollingBundlesV1.PctExceeded.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithWithdraw(
            sourceMarket, destMarket, 0, 0, noFills, WAD, address(0), 0, vm.getBlockTimestamp()
        );
        vm.expectRevert(IMidnightTakeRollingBundlesV1.InconsistentLoanToken.selector);
        bundles.midnightTakeRollingBundlesV1RollLendWithWithdraw(
            sourceMarket, otherMarket, 0, 0, noFills, 0, address(0), 0, vm.getBlockTimestamp()
        );
    }

    /// COMMON CHECKS ///

    function testDeadlinePassed() public {
        uint256 deadline = vm.getBlockTimestamp() - 1;
        OfferFill[] memory noFills = new OfferFill[](0);
        CollateralRoll[] memory noRolls = new CollateralRoll[](0);

        vm.expectRevert(IMidnightTakeRollingBundlesV1.DeadlinePassed.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket, destMarket, 0, 0, noRolls, noFills, 0, address(0), deadline
        );
    }

    function testPctExceeded() public {
        uint256 deadline = vm.getBlockTimestamp();
        OfferFill[] memory noFills = new OfferFill[](0);
        CollateralRoll[] memory noRolls = new CollateralRoll[](0);

        vm.expectRevert(IMidnightTakeRollingBundlesV1.PctExceeded.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket, destMarket, 0, 0, noRolls, noFills, WAD, address(0), deadline
        );
    }

    function testInconsistentLoanToken() public {
        uint256 deadline = vm.getBlockTimestamp();
        OfferFill[] memory noFills = new OfferFill[](0);
        CollateralRoll[] memory noRolls = new CollateralRoll[](0);
        Market memory otherMarket = destMarket;
        otherMarket.loanToken = address(collateralToken);

        vm.prank(borrower);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.InconsistentLoanToken.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket, otherMarket, 0, 0, noRolls, noFills, 0, address(0), deadline
        );
    }

    function testRequiresBundleAuthorization() public {
        openSourceLoan();
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);
        vm.startPrank(borrower);
        midnight.setIsAuthorized(address(bundles), false, borrower);

        vm.expectRevert(IMidnight.Unauthorized.selector);
        bundles.midnightTakeRollingBundlesV1RollBorrowWithRepay(
            sourceMarket,
            destMarket,
            type(uint256).max,
            type(uint64).max,
            collateralRolls(type(uint256).max),
            toFills(destOffer),
            0,
            address(0),
            vm.getBlockTimestamp()
        );
        vm.stopPrank();
    }

    /// CALLBACKS ///

    function testCallbackNotCallableDirectly(address caller, bytes memory data) public {
        vm.assume(caller != address(midnight));
        vm.prank(caller);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.UnauthorizedCallback.selector);
        bundles.onRepay(sourceId, sourceMarket, 0, caller, data);
    }

    /// @dev Midnight lets the borrower, and the accounts it authorized, choose this contract as repay callback, but only the callback started by the entrypoint is accepted.
    function testCallbackNotCallableThroughMidnight() public {
        openSourceLoan();
        Offer memory destOffer = makeOffer(destMarket, true, lender2, 0.95e18, 2 * DEBT);
        BorrowRoll memory roll;
        roll.destMarket = destMarket;
        roll.maxNetRate = type(uint64).max;
        roll.collateralRolls = collateralRolls(type(uint256).max);
        roll.destOfferFills = toFills(destOffer);
        bytes memory data = abi.encode(roll);
        address authorized = makeAddr("authorized");
        vm.prank(borrower);
        midnight.setIsAuthorized(authorized, true, borrower);

        vm.prank(borrower);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.UnauthorizedCallback.selector);
        midnight.repay(sourceMarket, DEBT, borrower, address(bundles), data);

        vm.prank(authorized);
        vm.expectRevert(IMidnightTakeRollingBundlesV1.UnauthorizedCallback.selector);
        midnight.repay(sourceMarket, 1, borrower, address(bundles), data);
    }

    /// @dev Repaying on behalf of an account requires its authorization on Midnight, so its position cannot be rolled by others.
    function testCallbackThroughMidnightUnauthorized(address caller) public {
        vm.assume(caller != borrower && !midnight.isAuthorized(borrower, caller));
        openSourceLoan();
        BorrowRoll memory roll;
        roll.destMarket = destMarket;

        vm.prank(caller);
        vm.expectRevert(IMidnight.Unauthorized.selector);
        midnight.repay(sourceMarket, DEBT, borrower, address(bundles), abi.encode(roll));
    }
}
