// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {IMidnight, Market, Offer} from "../../lib/midnight/src/interfaces/IMidnight.sol";
import {IRepayCallback} from "../../lib/midnight/src/interfaces/ICallbacks.sol";
import {IdLib} from "../../lib/midnight/src/libraries/IdLib.sol";
import {TakeAmountsLib} from "../../lib/midnight/src/periphery/libraries/TakeAmountsLib.sol";
import {CALLBACK_SUCCESS} from "../../lib/midnight/src/libraries/ConstantsLib.sol";
import {TokenLib} from "../../src/libraries/TokenLib.sol";

/// @dev Proof of concept of a borrow roll through Midnight's repay callback, not meant for production.
/// @dev Rolls the whole debt and the whole collateral at index 0 of msg.sender, by taking a single buy offer on the destination market.
/// @dev No slippage bound, no referral fee, no deadline, and the callback is not restricted to the rolls started by this contract.
/// @dev msg.sender must authorize this contract on Midnight.
contract BorrowRollPoC is IRepayCallback {
    address public immutable MIDNIGHT;

    constructor(address midnight) {
        MIDNIGHT = midnight;
    }

    /// @dev Repays msg.sender's debt on sourceMarket at face value, and sells on destOffer's market exactly what the repayment costs.
    /// @dev No loan token is pulled from msg.sender: Midnight reduces the debt, calls onRepay, and only then pulls the repayment from this contract.
    function rollBorrow(Market memory sourceMarket, Offer memory destOffer) external {
        uint256 debt = IMidnight(MIDNIGHT).debt(IdLib.toId(sourceMarket), msg.sender);
        IMidnight(MIDNIGHT).repay(sourceMarket, debt, msg.sender, address(this), abi.encode(destOffer));
    }

    /// @dev At this point borrower's debt on the source market is reduced and repayUnits are withdrawable on it, but no loan token has been sent to Midnight yet.
    function onRepay(
        bytes32 sourceId,
        Market memory sourceMarket,
        uint256 repayUnits,
        address borrower,
        bytes memory data
    ) external returns (bytes32) {
        require(msg.sender == MIDNIGHT, "not Midnight");
        Offer memory destOffer = abi.decode(data, (Offer));
        Market memory destMarket = destOffer.market;
        // touchMarket to have the correct settlement fees.
        bytes32 destId = IMidnight(MIDNIGHT).touchMarket(destMarket);

        // 1. Move the collateral to the destination market.
        uint256 collateral = IMidnight(MIDNIGHT).collateral(sourceId, borrower, 0);
        IMidnight(MIDNIGHT).withdrawCollateral(sourceMarket, 0, collateral, borrower, address(this));
        TokenLib.forceApproveMax(destMarket.collateralParams[0].token, MIDNIGHT);
        IMidnight(MIDNIGHT).supplyCollateral(destMarket, 0, collateral, borrower);

        // 2. Sell on the destination market for borrower exactly repayUnits of loan assets, received by this contract.
        // The maker of destOffer pays here, and its callback, if any, is called just before.
        uint256 units = TakeAmountsLib.sellerAssetsToUnits(MIDNIGHT, destId, destOffer, repayUnits);
        IMidnight(MIDNIGHT).take(destOffer, hex"", units, borrower, address(this), address(0), hex"");

        // 3. Let Midnight pull the repayment once this callback returns.
        TokenLib.forceApproveMax(sourceMarket.loanToken, MIDNIGHT);
        return CALLBACK_SUCCESS;
    }
}
