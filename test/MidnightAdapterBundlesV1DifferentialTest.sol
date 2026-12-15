// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {Market as V2Market} from "../lib/midnight/src/interfaces/IMidnight.sol";
import {Market} from "../lib/vault-v2/lib/midnight/src/interfaces/IMidnight.sol";
import {TickLib} from "../lib/vault-v2/lib/midnight/src/libraries/TickLib.sol";
import {DEFAULT_TICK_SPACING} from "../lib/vault-v2/lib/midnight/src/libraries/ConstantsLib.sol";
import {MidnightBundlesV2} from "../src/midnight/MidnightBundlesV2.sol";
import {OfferFill as V2OfferFill, CollateralTransfer} from "../src/midnight/interfaces/IMidnightBundlesV2.sol";
import {OfferFill} from "../src/midnight-adapter/interfaces/IMidnightAdapterBundlesV1.sol";
import {MidnightAdapterBundlesV1Setup} from "./MidnightAdapterBundlesV1Test.sol";

contract BlueBuyCallbackFactoryStubForDifferential {
    address public immutable MIDNIGHT;
    address public immutable BLUE;

    constructor(address _midnight, address _blue) {
        MIDNIGHT = _midnight;
        BLUE = _blue;
    }
}

/// @dev Same market, same offers, same target: a plain user through MidnightBundlesV2 and the vault through
/// MidnightAdapterBundlesV1, each from the same snapshot. Every take must have the same units, buyer assets and seller
/// assets.
/// @dev Where the two legitimately differ, the scenario is set up so that it does not apply:
/// - V2's sells first withdraw the taker's withdrawable credit. Nothing is ever repaid here, so nothing is withdrawable.
/// - V2's reduceOnly, repayment, collateral transfers, referral fee and native token handling are all turned off.
/// - The adapter's guardrails (caps, maxTtm, minNetBuyRate, maxNetSellRate, shortfallAllowance) are opened up, and
///   sales are priced at or above what the vault paid, so none of them rejects a take.
/// - V2's units target type(uint256).max means the user's debt (buys) or credit (sells), and this bundle's means the
///   adapter's credit (sells only): it is not used here.
/// - Takers differ (the user, the adapter); amounts in Midnight do not depend on the taker.
contract MidnightAdapterBundlesV1DifferentialTest is MidnightAdapterBundlesV1Setup {
    MidnightBundlesV2 internal bundleV2;
    address internal user = makeAddr("user");

    function setUp() public override {
        super.setUp();
        relaxSaleGuardrails();
        collateralize(borrower, 1e27);

        address blue = makeAddr("blue");
        bundleV2 = new MidnightBundlesV2(
            address(midnight),
            blue,
            address(new BlueBuyCallbackFactoryStubForDifferential(address(midnight), blue)),
            makeAddr("log")
        );
        deal(address(loanToken), user, 1e27);
        vm.startPrank(user);
        safeApprove(loanToken, address(bundleV2), type(uint256).max);
        midnight.setIsAuthorized(address(bundleV2), true, user);
        vm.stopPrank();
    }

    function toV2Market(Market memory m) internal pure returns (V2Market memory) {
        return abi.decode(abi.encode(m), (V2Market));
    }

    function toV2Fills(OfferFill[] memory offerFills) internal pure returns (V2OfferFill[] memory) {
        return abi.decode(abi.encode(offerFills), (V2OfferFill[]));
    }

    function fills(uint256 price, bool buyOffers) internal view returns (OfferFill[] memory offerFills) {
        offerFills = buyOffers ? twoBuyFills(10_000e18) : twoSellFills(10_000e18);
        uint256 tick = TickLib.priceToTick(price, DEFAULT_TICK_SPACING);
        offerFills[0].offer.tick = tick;
        offerFills[1].offer.tick = tick;
    }

    /// @dev Gives both takers 15k units of credit, from two separate offers so that the compared offers are untouched.
    function giveBothCredit() internal {
        OfferFill[] memory userFill = new OfferFill[](1);
        userFill[0] = OfferFill({offer: sellOffer(bytes32(uint256(91))), ratifierData: "", units: 15_000e18});
        userFill[0].offer.tick = TickLib.priceToTick(0.5e18, DEFAULT_TICK_SPACING);
        vm.prank(user);
        bundleV2.midnightBundlesV2BuyWithUnitsTargetAndWithdrawCollateral(
            toV2Market(market),
            15_000e18,
            1e26,
            false,
            false,
            toV2Fills(userFill),
            new CollateralTransfer[](0),
            address(0),
            0,
            address(0),
            type(uint256).max,
            vm.getBlockTimestamp(),
            address(0)
        );
        OfferFill[] memory vaultFill = new OfferFill[](1);
        vaultFill[0] = userFill[0];
        vaultFill[0].offer.group = bytes32(uint256(92));
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
            address(adapter),
            market,
            15_000e18,
            0,
            type(uint256).max,
            vaultFill,
            idleFunding(vaultFill.length),
            type(uint256).max,
            vm.getBlockTimestamp()
        );
        assertEq(creditOf(user), creditOf(address(adapter)), "same credit");
    }

    function assertSameTakes(TakeRecord[] memory a, TakeRecord[] memory b) internal pure {
        assertEq(a.length, b.length, "same number of takes");
        assertGt(a.length, 0, "some take");
        for (uint256 i; i < a.length; i++) {
            assertEq(a[i].group, b[i].group, "same offer");
            assertEq(a[i].units, b[i].units, "same units");
            assertEq(a[i].buyerAssets, b[i].buyerAssets, "same buyer assets");
            assertEq(a[i].sellerAssets, b[i].sellerAssets, "same seller assets");
        }
    }

    function testDifferentialBuyWithAssetsTarget(uint256 target, uint256 price) public {
        // Two offers of 10k units at 0.5 or more absorb at least 10k assets.
        target = bound(target, 1, 10_000e18);
        price = bound(price, 0.5e18, 0.99e18);
        OfferFill[] memory offerFills = fills(price, false);
        uint256 snapshot = vm.snapshotState();

        vm.recordLogs();
        vm.prank(user);
        bundleV2.midnightBundlesV2BuyWithAssetsTargetAndWithdrawCollateral(
            toV2Market(market),
            target,
            0,
            false,
            false,
            toV2Fills(offerFills),
            new CollateralTransfer[](0),
            address(0),
            0,
            address(0),
            type(uint256).max,
            vm.getBlockTimestamp(),
            address(0)
        );
        TakeRecord[] memory v2 = recordedTakes();

        vm.revertToState(snapshot);
        vm.recordLogs();
        buyWithAssets(allocator, target, 0, offerFills);
        assertSameTakes(v2, recordedTakes());
    }

    function testDifferentialBuyWithUnitsTarget(uint256 target, uint256 price) public {
        target = bound(target, 1, 20_000e18);
        price = bound(price, 0.5e18, 0.99e18);
        OfferFill[] memory offerFills = fills(price, false);
        uint256 snapshot = vm.snapshotState();

        vm.recordLogs();
        vm.prank(user);
        bundleV2.midnightBundlesV2BuyWithUnitsTargetAndWithdrawCollateral(
            toV2Market(market),
            target,
            // V2 pulls maxBuyerAssets up front and refunds the rest.
            1e26,
            false,
            false,
            toV2Fills(offerFills),
            new CollateralTransfer[](0),
            address(0),
            0,
            address(0),
            type(uint256).max,
            vm.getBlockTimestamp(),
            address(0)
        );
        TakeRecord[] memory v2 = recordedTakes();

        vm.revertToState(snapshot);
        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
            address(adapter),
            market,
            target,
            0,
            type(uint256).max,
            offerFills,
            idleFunding(offerFills.length),
            type(uint256).max,
            vm.getBlockTimestamp()
        );
        assertSameTakes(v2, recordedTakes());
    }

    function testDifferentialSellWithAssetsTarget(uint256 target, uint256 price) public {
        giveBothCredit();
        // Up to 7k assets: at most ~14k units at the lowest seller price, within the 15k units of credit.
        target = bound(target, 1, 7_000e18);
        price = bound(price, 0.51e18, 1e18);
        OfferFill[] memory offerFills = fills(price, true);
        uint256 snapshot = vm.snapshotState();

        vm.recordLogs();
        vm.prank(user);
        bundleV2.midnightBundlesV2SupplyCollateralAndSellWithAssetsTarget(
            toV2Market(market),
            target,
            type(uint256).max,
            false,
            user,
            new CollateralTransfer[](0),
            toV2Fills(offerFills),
            0,
            address(0),
            vm.getBlockTimestamp(),
            address(0)
        );
        TakeRecord[] memory v2 = recordedTakes();

        vm.revertToState(snapshot);
        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, target, 0, type(uint256).max, offerFills, vm.getBlockTimestamp()
        );
        assertSameTakes(v2, recordedTakes());
    }

    function testDifferentialSellWithUnitsTarget(uint256 target, uint256 price) public {
        giveBothCredit();
        // Every take of at least 2 units pays at least 1 wei at these prices. A take paying 0 is refused by the
        // adapter's sale rule (see the rounding test) and accepted through V2, so such targets are left out.
        target = bound(target, 2, 15_000e18);
        vm.assume(target <= 10_000e18 || target - 10_000e18 >= 2);
        price = bound(price, 0.51e18, 1e18);
        OfferFill[] memory offerFills = fills(price, true);
        uint256 snapshot = vm.snapshotState();

        vm.recordLogs();
        vm.prank(user);
        bundleV2.midnightBundlesV2SupplyCollateralAndSellWithUnitsTarget(
            toV2Market(market),
            target,
            0,
            false,
            user,
            new CollateralTransfer[](0),
            toV2Fills(offerFills),
            0,
            address(0),
            vm.getBlockTimestamp(),
            address(0)
        );
        TakeRecord[] memory v2 = recordedTakes();

        vm.revertToState(snapshot);
        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, target, 0, 0, offerFills, vm.getBlockTimestamp()
        );
        assertSameTakes(v2, recordedTakes());
    }

    /// WITHDRAW FIRST ///

    /// @dev The borrower repays `units`, which makes that much credit withdrawable in the market.
    function repay(uint256 units) internal {
        deal(address(loanToken), borrower, units);
        vm.startPrank(borrower);
        safeApprove(loanToken, address(midnight), units);
        midnight.repay(market, units, borrower, address(0), "");
        vm.stopPrank();
    }

    function assertSameTakesOrNone(TakeRecord[] memory a, TakeRecord[] memory b) internal pure {
        assertEq(a.length, b.length, "same number of takes");
        for (uint256 i; i < a.length; i++) {
            assertEq(a[i].group, b[i].group, "same offer");
            assertEq(a[i].units, b[i].units, "same units");
            assertEq(a[i].buyerAssets, b[i].buyerAssets, "same buyer assets");
            assertEq(a[i].sellerAssets, b[i].sellerAssets, "same seller assets");
        }
    }

    /// @dev With repaid credit in the market, an account through V2 and the vault through the bundle withdraw the
    /// same amount first, take the same offers after, and end with the same proceeds and credit.
    function testDifferentialSellWithUnitsTargetWithdrawFirst(uint256 target, uint256 price, uint256 repaid) public {
        giveBothCredit();
        repaid = bound(repaid, 1, 20_000e18);
        repay(repaid);
        target = bound(target, 2, 15_000e18);
        // Leave out targets whose sold part is 1 unit, or 1 unit past the first offer (see above).
        uint256 sold = target > repaid ? target - repaid : 0;
        vm.assume(sold != 1 && sold != 10_000e18 + 1);
        price = bound(price, 0.51e18, 1e18);
        OfferFill[] memory offerFills = fills(price, true);
        uint256 snapshot = vm.snapshotState();

        uint256 balanceBefore = loanToken.balanceOf(user);
        vm.recordLogs();
        vm.prank(user);
        bundleV2.midnightBundlesV2SupplyCollateralAndSellWithUnitsTarget(
            toV2Market(market),
            target,
            0,
            false,
            user,
            new CollateralTransfer[](0),
            toV2Fills(offerFills),
            0,
            address(0),
            vm.getBlockTimestamp(),
            address(0)
        );
        TakeRecord[] memory v2 = recordedTakes();
        uint256 v2Proceeds = loanToken.balanceOf(user) - balanceBefore;
        uint256 v2Credit = creditOf(user);
        uint256 v2Withdrawable = midnight.withdrawable(id);

        vm.revertToState(snapshot);
        balanceBefore = loanToken.balanceOf(address(vault));
        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, target, 0, 0, offerFills, vm.getBlockTimestamp()
        );
        assertSameTakesOrNone(v2, recordedTakes());
        assertEq(loanToken.balanceOf(address(vault)) - balanceBefore, v2Proceeds, "same proceeds");
        assertEq(creditOf(address(adapter)), v2Credit, "same credit left");
        assertEq(midnight.withdrawable(id), v2Withdrawable, "same amount withdrawn");
    }

    function testDifferentialSellWithAssetsTargetWithdrawFirst(uint256 target, uint256 price, uint256 repaid) public {
        giveBothCredit();
        repaid = bound(repaid, 1, 20_000e18);
        repay(repaid);
        // The sold part stays within 7k assets, as above; the withdrawn part is at par.
        target = bound(target, 1, 7_000e18);
        price = bound(price, 0.51e18, 1e18);
        OfferFill[] memory offerFills = fills(price, true);
        uint256 snapshot = vm.snapshotState();

        uint256 balanceBefore = loanToken.balanceOf(user);
        vm.recordLogs();
        vm.prank(user);
        bundleV2.midnightBundlesV2SupplyCollateralAndSellWithAssetsTarget(
            toV2Market(market),
            target,
            type(uint256).max,
            false,
            user,
            new CollateralTransfer[](0),
            toV2Fills(offerFills),
            0,
            address(0),
            vm.getBlockTimestamp(),
            address(0)
        );
        TakeRecord[] memory v2 = recordedTakes();
        uint256 v2Proceeds = loanToken.balanceOf(user) - balanceBefore;
        uint256 v2Credit = creditOf(user);
        uint256 v2Withdrawable = midnight.withdrawable(id);

        vm.revertToState(snapshot);
        balanceBefore = loanToken.balanceOf(address(vault));
        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, target, 0, type(uint256).max, offerFills, vm.getBlockTimestamp()
        );
        assertSameTakesOrNone(v2, recordedTakes());
        assertEq(v2Proceeds, target, "V2 hit the target");
        assertEq(loanToken.balanceOf(address(vault)) - balanceBefore, v2Proceeds, "same proceeds");
        assertEq(creditOf(address(adapter)), v2Credit, "same credit left");
        assertEq(midnight.withdrawable(id), v2Withdrawable, "same amount withdrawn");
    }
}
