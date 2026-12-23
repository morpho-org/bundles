// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {IMidnight, Market, Offer, CollateralParams} from "../lib/midnight/src/interfaces/IMidnight.sol";
import {TickLib} from "../lib/midnight/src/libraries/TickLib.sol";
import {WAD, DEFAULT_TICK_SPACING} from "../lib/midnight/src/libraries/ConstantsLib.sol";
import {Oracle} from "../lib/midnight/test/helpers/Oracle.sol";
import {DummyRatifier} from "../lib/midnight/test/helpers/DummyRatifier.sol";
import {ITestToken, TokenTest} from "./helpers/TokenTest.sol";
import {BorrowRollPoC} from "./poc/BorrowRollPoC.sol";
import {WithdrawBuyCallbackPoC} from "./poc/WithdrawBuyCallbackPoC.sol";

/// @dev Shows that a "rolling offer" taken through the repay callback needs no flashLoan call, but needs Midnight to hold the loan tokens during the roll.
/// @dev The borrower owes DEBT to the lender on the source market, and rolls it to the destination market with the same lender.
contract RollingOfferPoCTest is TokenTest {
    uint256 internal constant DEBT = 100e18;
    uint256 internal constant COLLATERAL = 200e18;

    IMidnight internal midnight;
    BorrowRollPoC internal bundle;
    WithdrawBuyCallbackPoC internal callback;
    DummyRatifier internal dummyRatifier;
    ITestToken internal loanToken;
    ITestToken internal collateralToken;
    address internal borrower = makeAddr("borrower");
    address internal lender = makeAddr("lender");

    Market internal sourceMarket;
    Market internal destMarket;
    bytes32 internal sourceId;
    bytes32 internal destId;

    function setUp() public {
        midnight = IMidnight(deployCode("Midnight"));
        dummyRatifier = new DummyRatifier();
        bundle = new BorrowRollPoC(address(midnight));
        callback = new WithdrawBuyCallbackPoC(address(midnight));

        midnight.enableLltv(0.77e18);
        midnight.enableLiquidationCursor(0.25e18);

        loanToken = deployToken("loan");
        collateralToken = deployToken("collat");
        CollateralParams memory collateralParams = CollateralParams({
            token: address(collateralToken), lltv: 0.77e18, liquidationCursor: 0.25e18, oracle: address(new Oracle())
        });

        sourceMarket.loanToken = address(loanToken);
        sourceMarket.chainId = block.chainid;
        sourceMarket.midnight = address(midnight);
        sourceMarket.maturity = vm.getBlockTimestamp() + 30 days;
        sourceMarket.collateralParams.push(collateralParams);
        sourceId = midnight.touchMarket(sourceMarket);

        destMarket.loanToken = address(loanToken);
        destMarket.chainId = block.chainid;
        destMarket.midnight = address(midnight);
        destMarket.maturity = vm.getBlockTimestamp() + 120 days;
        destMarket.collateralParams.push(collateralParams);
        destId = midnight.touchMarket(destMarket);

        vm.startPrank(borrower);
        midnight.setIsAuthorized(address(bundle), true, borrower);
        safeApprove(collateralToken, address(midnight), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(lender);
        midnight.setIsAuthorized(address(dummyRatifier), true, lender);
        midnight.setIsAuthorized(address(callback), true, lender);
        safeApprove(loanToken, address(midnight), type(uint256).max);
        vm.stopPrank();

        // The borrower borrows DEBT from the lender on the source market.
        deal(address(collateralToken), borrower, COLLATERAL);
        deal(address(loanToken), lender, DEBT);
        Offer memory sourceOffer = makeBuyOffer(sourceMarket, WAD);
        vm.startPrank(borrower);
        midnight.supplyCollateral(sourceMarket, 0, COLLATERAL, borrower);
        midnight.take(sourceOffer, hex"", DEBT, borrower, borrower, address(0), hex"");
        vm.stopPrank();

        assertEq(midnight.debt(sourceId, borrower), DEBT, "source debt");
        assertEq(midnight.credit(sourceId, lender), DEBT, "source credit");
        assertEq(loanToken.balanceOf(lender), 0, "lender liquidity");
        assertEq(loanToken.balanceOf(address(midnight)), 0, "midnight liquidity");
    }

    /// @dev Buy offer of the lender, at the given price.
    function makeBuyOffer(Market memory market, uint256 price) internal view returns (Offer memory offer) {
        offer.market = market;
        offer.buy = true;
        offer.maker = lender;
        offer.expiry = vm.getBlockTimestamp() + 365 days;
        offer.tick = TickLib.priceToTick(price, DEFAULT_TICK_SPACING);
        offer.group = keccak256(abi.encode(market.maturity, price));
        offer.ratifier = address(dummyRatifier);
        offer.maxUnits = uint128(2 * DEBT);
        offer.continuousFeeCap = type(uint256).max;
    }

    /// @dev Buy offer of the lender on the destination market, funded by withdrawing its credit on the source market.
    function makeRollingOffer() internal view returns (Offer memory offer) {
        offer = makeBuyOffer(destMarket, 0.95e18);
        offer.callback = address(callback);
        offer.callbackData = abi.encode(sourceMarket);
    }

    function assertRolled() internal view {
        assertEq(midnight.debt(sourceId, borrower), 0, "source debt");
        assertGt(midnight.debt(destId, borrower), DEBT, "dest debt");
        assertEq(midnight.credit(destId, lender), midnight.debt(destId, borrower), "dest credit");
        assertEq(midnight.collateral(sourceId, borrower, 0), 0, "source collateral");
        assertEq(midnight.collateral(destId, borrower, 0), COLLATERAL, "dest collateral");
        assertEq(loanToken.balanceOf(borrower), DEBT, "borrower balance");
        assertEq(loanToken.balanceOf(address(bundle)), 0, "bundle balance");
    }

    /// @dev Baseline: the lender has the loan tokens to lend on the destination market.
    /// @dev The repayment is only deferred: Midnight holds no loan token, and sends none.
    function testRollWithLiquidLender() public {
        deal(address(loanToken), lender, DEBT);
        Offer memory destOffer = makeBuyOffer(destMarket, 0.95e18);

        vm.prank(borrower);
        bundle.rollBorrow(sourceMarket, destOffer);

        assertRolled();
        // The lender's loan tokens repaid the source market, where its credit is now withdrawable.
        assertEq(loanToken.balanceOf(lender), 0, "lender balance");
        assertEq(midnight.credit(sourceId, lender), DEBT, "source credit");
        assertEq(midnight.withdrawable(sourceId), DEBT, "source withdrawable");
        assertEq(loanToken.balanceOf(address(midnight)), DEBT, "midnight balance");
    }

    /// @dev Rolling offer: the lender has no loan token, and funds the destination offer with its credit on the source market.
    /// @dev No flashLoan call, but Midnight sends DEBT of loan tokens of other users to the lender's callback, before the repayment is pulled.
    function testRollingOfferUsesMidnightLiquidity() public {
        // Loan tokens of other users held by Midnight.
        deal(address(loanToken), address(midnight), DEBT);
        Offer memory destOffer = makeRollingOffer();

        // Midnight sends loan tokens to the lender's callback during the roll.
        vm.expectCall(address(loanToken), abi.encodeCall(ITestToken.transfer, (address(callback), DEBT)));
        vm.prank(borrower);
        bundle.rollBorrow(sourceMarket, destOffer);

        assertRolled();
        // The lender's credit moved from the source market to the destination market, without any loan token of its own.
        assertEq(loanToken.balanceOf(lender), 0, "lender balance");
        assertEq(midnight.credit(sourceId, lender), 0, "source credit");
        assertEq(midnight.withdrawable(sourceId), 0, "source withdrawable");
        assertEq(loanToken.balanceOf(address(callback)), 0, "callback balance");
        // The loan tokens of other users are back.
        assertEq(loanToken.balanceOf(address(midnight)), DEBT, "midnight balance");
    }

    /// @dev The same rolling offer cannot be taken if Midnight does not hold the loan tokens to send in the meantime.
    function testRollingOfferRevertsWithoutMidnightLiquidity() public {
        deal(address(loanToken), address(midnight), DEBT - 1);
        Offer memory destOffer = makeRollingOffer();

        vm.prank(borrower);
        vm.expectRevert();
        bundle.rollBorrow(sourceMarket, destOffer);
    }
}
