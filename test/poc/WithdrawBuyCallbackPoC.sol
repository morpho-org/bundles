// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {IMidnight, Market} from "../../lib/midnight/src/interfaces/IMidnight.sol";
import {IBuyCallback} from "../../lib/midnight/src/interfaces/ICallbacks.sol";
import {CALLBACK_SUCCESS} from "../../lib/midnight/src/libraries/ConstantsLib.sol";
import {TokenLib} from "../../src/libraries/TokenLib.sol";

/// @dev Proof of concept of the maker side of a "rolling offer", not meant for production.
/// @dev Callback of a buy offer on a destination market, which pays for the take by withdrawing the maker's credit on a source market.
/// @dev The maker sets this contract as the callback of its offer, with the source market as callbackData, and authorizes it on Midnight.
/// @dev The maker thus needs no loan token: it lends on the destination market what it is repaid on the source market.
contract WithdrawBuyCallbackPoC is IBuyCallback {
    address public immutable MIDNIGHT;

    constructor(address midnight) {
        MIDNIGHT = midnight;
    }

    /// @dev Called by Midnight during the take, before buyerAssets are pulled from this contract.
    /// @dev The withdrawal requires buyerAssets to be withdrawable on the source market, and Midnight to hold them.
    /// @dev When the take is made from a repay callback, the repaid units are already withdrawable but the repayment is not pulled yet: Midnight sends loan tokens that belong to other users, until the repayment is pulled.
    function onBuy(
        bytes32,
        Market memory market,
        uint256 buyerAssets,
        uint256,
        uint256,
        address buyer,
        bytes memory data
    ) external returns (bytes32) {
        require(msg.sender == MIDNIGHT, "not Midnight");
        Market memory sourceMarket = abi.decode(data, (Market));
        IMidnight(MIDNIGHT).withdraw(sourceMarket, buyerAssets, buyer, address(this));
        TokenLib.forceApproveMax(market.loanToken, MIDNIGHT);
        return CALLBACK_SUCCESS;
    }
}
