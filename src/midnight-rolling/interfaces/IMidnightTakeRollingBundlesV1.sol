// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity >=0.8.0;

import {Offer, Market} from "../../../lib/midnight/src/interfaces/IMidnight.sol";

struct CollateralRoll {
    uint256 sourceCollateralIndex;
    uint256 destCollateralIndex;
    uint256 assets;
}

struct BorrowRoll {
    Market destMarket;
    uint256 maxNetRate;
    CollateralRoll[] collateralRolls;
    OfferFill[] destOfferFills;
    uint256 referralFeePct;
    address referralFeeRecipient;
}

struct OfferFill {
    Offer offer;
    bytes ratifierData;
    uint256 units;
}

interface IMidnightTakeRollingBundlesV1 {
    /// ERRORS ///
    error ContinuousFeeAboveMax();
    error DeadlinePassed();
    error DestMarketMatured();
    error InconsistentCollateralToken();
    error InconsistentLoanToken();
    error InconsistentMarket();
    error InconsistentSide();
    error NetRateTooHigh();
    error NetRateTooLow();
    error NotReduceOnly();
    error OutOfOffers();
    error PctExceeded();
    error SellerPriceTooLow();
    error UnauthorizedCallback();

    /// STORAGE GETTERS ///
    function MIDNIGHT() external view returns (address);
    function BLUE() external view returns (address);

    /// FUNCTIONS ///
    function midnightTakeRollingBundlesV1RollBorrowWithRepay(
        Market memory sourceMarket,
        Market memory destMarket,
        uint256 repayUnits,
        uint256 maxNetRate,
        CollateralRoll[] memory collateralRolls,
        OfferFill[] memory destOfferFills,
        uint256 referralFeePct,
        address referralFeeRecipient,
        uint256 deadline
    ) external;

    function midnightTakeRollingBundlesV1RollBorrowWithBuy(
        Market memory sourceMarket,
        Market memory destMarket,
        uint256 targetUnits,
        uint256 maxBuyerAssets,
        uint256 maxNetRate,
        bool repayEnabled,
        OfferFill[] memory sourceOfferFills,
        CollateralRoll[] memory collateralRolls,
        OfferFill[] memory destOfferFills,
        uint256 referralFeePct,
        address referralFeeRecipient,
        uint256 deadline
    ) external;

    function midnightTakeRollingBundlesV1RollLendWithSell(
        Market memory sourceMarket,
        Market memory destMarket,
        uint256 targetUnits,
        uint256 minSellerPrice,
        uint256 minNetRate,
        OfferFill[] memory sourceOfferFills,
        OfferFill[] memory destOfferFills,
        uint256 referralFeePct,
        address referralFeeRecipient,
        uint256 maxContinuousFee,
        uint256 deadline
    ) external;

    function midnightTakeRollingBundlesV1RollLendWithWithdraw(
        Market memory sourceMarket,
        Market memory destMarket,
        uint256 withdrawUnits,
        uint256 minNetRate,
        OfferFill[] memory destOfferFills,
        uint256 referralFeePct,
        address referralFeeRecipient,
        uint256 maxContinuousFee,
        uint256 deadline
    ) external;
}
