// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity >=0.8.0;

import {Market} from "../../../lib/midnight/src/interfaces/IMidnight.sol";
import {MarketParams} from "../../../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {CollateralTransfer, OfferFill} from "../../midnight/interfaces/IMidnightBundlesV2.sol";

struct RollParams {
    MarketParams blueMarket;
    CollateralTransfer collateral;
    uint256 referralFeePct;
    address referralFeeRecipient;
    uint256 deadline;
}

interface IBlueMidnightRollingBundlesV1 {
    error DeadlinePassed();
    error InconsistentLoanToken();
    error InconsistentCollateralToken();
    error InconsistentMarket();
    error InconsistentSide();
    error InvalidUnits();
    error PctExceeded();
    error UnauthorizedCallback();
    error OutOfOffers();
    error BorrowAssetsTooHigh();

    function MIDNIGHT() external view returns (address);
    function BLUE() external view returns (address);

    function blueMidnightRollingBundlesV1RollToBlueWithRepay(
        Market memory market,
        RollParams memory roll,
        uint256 repayUnits,
        uint256 maxBorrowAssets
    ) external;

    function blueMidnightRollingBundlesV1RollToBlueWithBuy(
        Market memory market,
        RollParams memory roll,
        uint256 targetUnits,
        uint256 maxBorrowAssets,
        OfferFill[] memory offerFills,
        bool repayEnabled
    ) external;
}
