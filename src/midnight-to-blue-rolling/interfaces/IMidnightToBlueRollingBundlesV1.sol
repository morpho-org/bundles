// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity >=0.8.0;

import {Market} from "../../../lib/midnight/src/interfaces/IMidnight.sol";
import {MarketParams} from "../../../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {OfferFill} from "../../midnight/interfaces/IMidnightBundlesV2.sol";

interface IMidnightToBlueRollingBundlesV1 {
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

    function midnightToBlueRollingBundlesV1Roll(
        Market memory market,
        MarketParams memory blueMarket,
        uint256 targetUnits,
        uint256 maxBorrowAssets,
        bool repayEnabled,
        OfferFill[] memory offerFills,
        uint256 collateralIndex,
        uint256 collateralAssets,
        uint256 referralFeePct,
        address referralFeeRecipient,
        uint256 deadline
    ) external;
}
