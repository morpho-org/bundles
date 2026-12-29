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

interface IBlueToMidnightRollingBundlesV1 {
    error MarketMatured();
    error UnitsTooHigh();
    error ZeroSharesRepaid();
    error DeadlinePassed();
    error InconsistentLoanToken();
    error InconsistentCollateralToken();
    error InconsistentMarket();
    error InconsistentSide();
    error PctExceeded();
    error UnauthorizedCallback();
    error OutOfOffers();

    function MIDNIGHT() external view returns (address);
    function BLUE() external view returns (address);

    function blueToMidnightRollingBundlesV1Roll(
        Market memory market,
        RollParams memory roll,
        uint256 repayAssets,
        uint256 repayShares,
        uint256 maxUnits,
        OfferFill[] memory offerFills
    ) external;
}
