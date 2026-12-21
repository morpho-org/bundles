// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity >=0.8.0;

import {Market, Offer} from "../../../lib/vault-v2/lib/midnight/src/interfaces/IMidnight.sol";

struct GroupCancellation {
    bytes32 group;
    uint128 maxConsumed;
}

struct OfferFill {
    Offer offer;
    bytes ratifierData;
    uint256 units;
}

interface IMidnightAdapterBundlesV1 {
    /// EVENTS ///
    event MarketOrder(address indexed adapter, address indexed allocator);

    /// ERRORS ///
    error BuyerPriceTooHigh();
    error ConsumedAboveMax();
    error ContinuousFeeAboveMax();
    error DeadlinePassed();
    error InconsistentLength();
    error InconsistentMarket();
    error InconsistentMidnight();
    error InconsistentSide();
    error InvalidRatifierResponse();
    error OutOfOffers();
    error Unauthorized();
    error SellerPriceTooLow();

    /// STORAGE GETTERS ///
    function MIDNIGHT() external view returns (address);
    function LOG() external view returns (address);

    /// FUNCTIONS ///
    function midnightAdapterBundlesV1CancelAndMake(
        address adapter,
        address subRatifier,
        bytes32 newRoot,
        GroupCancellation[] calldata groupsToCancel,
        bytes memory payload,
        uint256 deadline
    ) external;

    function midnightAdapterBundlesV1BuyWithUnitsTarget(
        address adapter,
        Market memory market,
        uint256 targetUnits,
        uint256 maxUnfilledUnits,
        uint256 maxBuyerPrice,
        OfferFill[] memory offerFills,
        bytes[] calldata takerCallbackData,
        uint256 maxContinuousFee,
        uint256 deadline
    ) external;

    function midnightAdapterBundlesV1SellWithUnitsTarget(
        address adapter,
        Market memory market,
        uint256 targetUnits,
        uint256 maxUnfilledUnits,
        uint256 minSellerPrice,
        OfferFill[] memory offerFills,
        uint256 deadline
    ) external;

    function midnightAdapterBundlesV1BuyWithAssetsTarget(
        address adapter,
        Market memory market,
        uint256 targetBuyerAssets,
        uint256 maxUnfilledBuyerAssets,
        uint256 maxBuyerPrice,
        OfferFill[] memory offerFills,
        bytes[] calldata takerCallbackData,
        uint256 maxContinuousFee,
        uint256 deadline
    ) external;

    function midnightAdapterBundlesV1SellWithAssetsTarget(
        address adapter,
        Market memory market,
        uint256 targetSellerAssets,
        uint256 maxUnfilledSellerAssets,
        uint256 minSellerPrice,
        OfferFill[] memory offerFills,
        uint256 deadline
    ) external;
}
