// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {Offer} from "../lib/vault-v2/lib/midnight/src/interfaces/IMidnight.sol";
import {CALLBACK_SUCCESS} from "../lib/vault-v2/lib/midnight/src/libraries/ConstantsLib.sol";
import {Log} from "../lib/vault-v2/lib/midnight/src/periphery/log/Log.sol";
import {HashLib} from "../lib/vault-v2/lib/midnight/src/ratifiers/libraries/HashLib.sol";
import {
    IMidnightAdapterPriceRatifierV1
} from "../lib/vault-v2/src/adapters/midnight/ratifiers/interfaces/IMidnightAdapterPriceRatifierV1.sol";
import {IVaultV2} from "../lib/vault-v2/src/interfaces/IVaultV2.sol";
import {
    IMidnightAdapterBundlesV1,
    GroupCancellation
} from "../src/midnight-adapter/interfaces/IMidnightAdapterBundlesV1.sol";
import {MidnightAdapterBundlesV1Setup} from "./MidnightAdapterBundlesV1Test.sol";

contract MidnightAdapterBundlesV1MakerTest is MidnightAdapterBundlesV1Setup {
    IMidnightAdapterPriceRatifierV1 internal priceRatifier;
    bytes32 internal constant ROOT = keccak256("root");

    function setUp() public override {
        super.setUp();
        priceRatifier = IMidnightAdapterPriceRatifierV1(deployCode("MidnightAdapterPriceRatifierV1"));
    }

    function testMakeCancelsMultipleGroups() public {
        GroupCancellation[] memory groups = new GroupCancellation[](2);
        groups[0] = GroupCancellation(bytes32("first"), 0);
        groups[1] = GroupCancellation(bytes32("second"), 10);

        vm.startPrank(allocator);
        adapter.setConsumed(groups[1].group, 10);
        bundle.midnightAdapterBundlesV1CancelAndMake(
            address(adapter), address(priceRatifier), ROOT, groups, "offers", vm.getBlockTimestamp()
        );
        vm.stopPrank();

        assertTrue(priceRatifier.isRootRatified(address(adapter), ROOT));
        assertEq(midnight.consumed(address(adapter), groups[0].group), type(uint128).max);
        assertEq(midnight.consumed(address(adapter), groups[1].group), type(uint128).max);
    }

    function testMakeRollsBackWhenConsumedAboveMax() public {
        GroupCancellation[] memory groups = new GroupCancellation[](2);
        groups[0] = GroupCancellation(bytes32("first"), type(uint128).max);
        groups[1] = GroupCancellation(bytes32("second"), 9);

        vm.startPrank(allocator);
        adapter.setConsumed(groups[1].group, 10);
        vm.expectRevert(IMidnightAdapterBundlesV1.ConsumedAboveMax.selector);
        bundle.midnightAdapterBundlesV1CancelAndMake(
            address(adapter), address(priceRatifier), ROOT, groups, "offers", vm.getBlockTimestamp()
        );
        vm.stopPrank();

        assertFalse(priceRatifier.isRootRatified(address(adapter), ROOT));
        assertEq(midnight.consumed(address(adapter), groups[0].group), 0);
        assertEq(midnight.consumed(address(adapter), groups[1].group), 10);
    }

    function testCancelSkipsRatificationAndPublication(address ignoredSubRatifier) public {
        GroupCancellation[] memory groups = new GroupCancellation[](1);
        groups[0] = GroupCancellation(bytes32("old"), 0);
        vm.mockCallRevert(address(offerLog), "ignored payload", abi.encodeWithSelector(Log.DataTooLong.selector));

        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1CancelAndMake(
            address(adapter), ignoredSubRatifier, bytes32(0), groups, "ignored payload", vm.getBlockTimestamp()
        );

        assertEq(midnight.consumed(address(adapter), groups[0].group), type(uint128).max);
        assertFalse(priceRatifier.isRootRatified(address(adapter), bytes32(0)));
    }

    function testMakeWithPriceRatifier() public {
        Offer memory offer = adapterBuyOffer();
        bytes32 root = HashLib.hashPriceRatifierV1Offer(offer, address(0));
        bytes memory data = abi.encode(root, uint256(0), new bytes32[](0), address(0));
        makeAndAssert(offer, priceRatifier, root, data);
    }

    function testMakeWithRateRatifier() public {
        IMidnightAdapterPriceRatifierV1 rateRatifier =
            IMidnightAdapterPriceRatifierV1(deployCode("MidnightAdapterRateRatifierV1"));
        Offer memory offer = adapterBuyOffer();
        uint256 rate = 0;
        bytes32 root = HashLib.hashRateRatifierV1Offer(offer, rate, address(0));
        bytes memory data = abi.encode(root, uint256(0), new bytes32[](0), rate, address(0));
        makeAndAssert(offer, rateRatifier, root, data);
    }

    function testMakeUnauthorizedSentinel() public {
        vm.prank(sentinel);
        vm.expectRevert(IMidnightAdapterBundlesV1.Unauthorized.selector);
        bundle.midnightAdapterBundlesV1CancelAndMake(
            address(adapter), address(priceRatifier), ROOT, new GroupCancellation[](0), "", vm.getBlockTimestamp()
        );
    }

    function testMakeRequiresBundleAllocatorRole() public {
        submitAndExec(vault, abi.encodeCall(IVaultV2.setIsAllocator, (address(bundle), false)));

        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterPriceRatifierV1.Unauthorized.selector);
        bundle.midnightAdapterBundlesV1CancelAndMake(
            address(adapter), address(priceRatifier), ROOT, new GroupCancellation[](0), "", vm.getBlockTimestamp()
        );
    }

    function testMakeExpired() public {
        vm.warp(2);
        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.DeadlinePassed.selector);
        bundle.midnightAdapterBundlesV1CancelAndMake(
            address(adapter), address(priceRatifier), ROOT, new GroupCancellation[](0), "", 1
        );
    }

    function testMakeRejectsInvalidRatifierResponse() public {
        vm.mockCall(
            address(priceRatifier),
            abi.encodeCall(priceRatifier.setIsRootRatified, (address(adapter), ROOT, true, address(bundle))),
            abi.encode(bytes32(0))
        );

        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.InvalidRatifierResponse.selector);
        bundle.midnightAdapterBundlesV1CancelAndMake(
            address(adapter), address(priceRatifier), ROOT, new GroupCancellation[](0), "", vm.getBlockTimestamp()
        );
    }

    function testMakeRollsBackCancellationAndRatificationWhenLogReverts() public {
        GroupCancellation[] memory groups = new GroupCancellation[](1);
        groups[0] = GroupCancellation(bytes32("old"), 0);
        bytes memory payload = "offers";
        vm.mockCallRevert(address(offerLog), payload, abi.encodeWithSelector(Log.DataTooLong.selector));

        vm.prank(allocator);
        vm.expectRevert(Log.DataTooLong.selector);
        bundle.midnightAdapterBundlesV1CancelAndMake(
            address(adapter), address(priceRatifier), ROOT, groups, payload, vm.getBlockTimestamp()
        );
        assertEq(midnight.consumed(address(adapter), groups[0].group), 0);
        assertFalse(priceRatifier.isRootRatified(address(adapter), ROOT));
    }

    function adapterBuyOffer() internal view returns (Offer memory offer) {
        offer = buyOffer(bytes32(0));
        offer.maker = address(adapter);
        offer.callback = address(adapter);
        offer.ratifier = address(adapter);
    }

    function makeAndAssert(
        Offer memory offer,
        IMidnightAdapterPriceRatifierV1 subRatifier,
        bytes32 root,
        bytes memory data
    ) internal {
        vm.startPrank(allocator);
        adapter.setIsSubRatifier(address(subRatifier), true);

        bytes memory ratifierData = abi.encode(address(subRatifier), data);
        bytes memory payload = abi.encode(offer, ratifierData);
        vm.expectEmit(address(subRatifier));
        emit IMidnightAdapterPriceRatifierV1.SetIsRootRatified(
            address(bundle), address(bundle), address(adapter), root, true
        );
        vm.expectEmit(address(offerLog));
        emit Log.Data(payload);
        bundle.midnightAdapterBundlesV1CancelAndMake(
            address(adapter), address(subRatifier), root, new GroupCancellation[](0), payload, vm.getBlockTimestamp()
        );
        vm.stopPrank();

        assertTrue(subRatifier.isRootRatified(address(adapter), root));
        assertEq(adapter.isRatified(offer, ratifierData, borrower), CALLBACK_SUCCESS);
    }
}
