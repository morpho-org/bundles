// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity >=0.8.0;

import {MarketParams} from "../../lib/morpho-blue/src/interfaces/IMorpho.sol";

/// @dev The part of BluePublicAllocator's surface that the bundles don't use: the setters it is configured through, and the errors it throws inside a reallocation, which bubble up through the bundler.
interface IBluePublicAllocatorConfig {
    error CannotPullFromMarket();
    error InactiveAdapter();
    error IncorrectPenalty();
    error ZeroAbsoluteCap();

    function setIsActiveAdapter(address vault, address adapter, bool newIsActiveAdapter) external;
    function setAbsoluteCap(address vault, address adapter, MarketParams calldata marketParams, uint256 newAbsoluteCap)
        external;
    function setCanPullFromMarket(
        address vault,
        address adapter,
        MarketParams calldata marketParams,
        bool newCanPullFromMarket
    ) external;
    function setCanPullFromIdle(address vault, bool newCanPullFromIdle) external;
    function setPenalty(address vault, uint64 newPenalty) external;
}
