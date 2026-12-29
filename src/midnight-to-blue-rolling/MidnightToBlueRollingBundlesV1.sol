// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Morpho Association
pragma solidity 0.8.34;

import {IMidnight, Market} from "../../lib/midnight/src/interfaces/IMidnight.sol";
import {IMorpho} from "../../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {IMorphoFlashLoanCallback} from "../../lib/morpho-blue/src/interfaces/IMorphoCallbacks.sol";
import {UtilsLib} from "../../lib/midnight/src/libraries/UtilsLib.sol";
import {IdLib} from "../../lib/midnight/src/libraries/IdLib.sol";
import {SafeTransferLib} from "../../lib/midnight/src/libraries/SafeTransferLib.sol";
import {ConsumableUnitsLib} from "../../lib/midnight/src/periphery/libraries/ConsumableUnitsLib.sol";
import {WAD} from "../../lib/midnight/src/libraries/ConstantsLib.sol";
import {TokenLib} from "../libraries/TokenLib.sol";
import {OfferFill} from "../midnight/interfaces/IMidnightBundlesV2.sol";
import {IMidnightToBlueRollingBundlesV1, RollParams} from "./interfaces/IMidnightToBlueRollingBundlesV1.sol";

/// @dev The caller must authorize this bundle on both protocols. No wallet funds or token approvals are needed.
/// @dev Move exactly collateral.assets of the matching Midnight collateral, zero to skip or uint256.max for the full balance.
/// @dev Both protocols enforce health. Users should check both oracles, LLTVs and the variable rate on Blue.
/// @dev Inherits both protocols' token assumptions and requires support for approve(0) then approve(uint256.max).
/// @dev The referral fee is floor(repayment cost * referralFeePct / (WAD - referralFeePct)).
contract MidnightToBlueRollingBundlesV1 is IMidnightToBlueRollingBundlesV1, IMorphoFlashLoanCallback {
    using UtilsLib for uint256;

    address public immutable MIDNIGHT;
    address public immutable BLUE;

    constructor(address _midnight, address _blue) {
        MIDNIGHT = _midnight;
        BLUE = _blue;
    }

    /// @dev Buys back exactly targetUnits (uint256.max for all debt), skipping failed takes in input order.
    /// @dev Pass no offers and enable repayment for a primary roll at face value.
    /// @dev If repayEnabled, repays any shortfall at par. Only the caller's existing debt can be bought back.
    /// @dev Blue must hold the flash principal and the new borrow simultaneously. maxBorrowAssets caps the
    /// total borrow including the referral fee. The flash principal is capped at par.
    function midnightToBlueRollingBundlesV1Roll(
        Market memory market,
        RollParams memory roll,
        uint256 targetUnits,
        uint256 maxBorrowAssets,
        bool repayEnabled,
        OfferFill[] memory offerFills
    ) external {
        require(block.timestamp <= roll.deadline, DeadlinePassed());
        require(roll.referralFeePct < WAD, PctExceeded());
        require(market.loanToken == roll.blueMarket.loanToken, InconsistentLoanToken());
        if (roll.collateral.assets > 0) {
            require(
                market.collateralParams[roll.collateral.collateralIndex].token == roll.blueMarket.collateralToken,
                InconsistentCollateralToken()
            );
        }

        uint256 debt = IMidnight(MIDNIGHT).debt(IdLib.toId(market), msg.sender);
        if (targetUnits == type(uint256).max) targetUnits = debt;
        require(targetUnits > 0 && targetUnits <= debt, InvalidUnits());

        IMorpho(BLUE)
            .flashLoan(
                market.loanToken,
                targetUnits.min(maxBorrowAssets),
                abi.encode(msg.sender, market, roll, targetUnits, maxBorrowAssets, offerFills, repayEnabled)
            );
    }

    /// @dev Blue only calls the initiator of the flash loan.
    function onMorphoFlashLoan(uint256 assets, bytes calldata data) external {
        require(msg.sender == BLUE, UnauthorizedCallback());
        (
            address user,
            Market memory market,
            RollParams memory roll,
            uint256 remaining,
            uint256 maxBorrowAssets,
            OfferFill[] memory fills,
            bool repayEnabled
        ) = abi.decode(data, (address, Market, RollParams, uint256, uint256, OfferFill[], bool));
        bytes32 id = IdLib.toId(market);
        TokenLib.forceApproveMax(market.loanToken, MIDNIGHT);

        uint256 cost;
        for (uint256 i; i < fills.length && remaining > 0; i++) {
            OfferFill memory fill = fills[i];
            require(!fill.offer.buy, InconsistentSide());
            require(IdLib.toId(fill.offer.market) == id, InconsistentMarket());
            uint256 units = remaining.min(fill.units).min(ConsumableUnitsLib.consumableUnits(MIDNIGHT, id, fill.offer));
            if (fill.offer.reduceOnly) {
                (uint128 credit,,) = IMidnight(MIDNIGHT).updatePositionView(market, id, fill.offer.maker);
                units = units.min(credit);
            }
            if (units == 0) continue;
            require(units <= IMidnight(MIDNIGHT).debt(id, user), InvalidUnits());
            try IMidnight(MIDNIGHT)
                .take(fill.offer, fill.ratifierData, units, user, address(0), address(0), "") returns (
                uint256 buyerAssets, uint256
            ) {
                remaining -= units;
                cost += buyerAssets;
            } catch {}
        }
        if (remaining > 0) {
            require(repayEnabled, OutOfOffers());
            IMidnight(MIDNIGHT).repay(market, remaining, user, address(0), "");
            cost += remaining;
        }
        // Enforce the flash budget even when tokens were donated to this contract.
        require(cost <= assets, BorrowAssetsTooHigh());

        uint256 fee = cost.mulDivDown(roll.referralFeePct, WAD - roll.referralFeePct);
        require(cost + fee <= maxBorrowAssets, BorrowAssetsTooHigh());

        uint256 collateralAssets = roll.collateral.assets;
        uint256 index = roll.collateral.collateralIndex;
        if (collateralAssets == type(uint256).max) collateralAssets = IMidnight(MIDNIGHT).collateral(id, user, index);
        if (collateralAssets > 0) {
            IMidnight(MIDNIGHT).withdrawCollateral(market, index, collateralAssets, user, address(this));
            TokenLib.forceApproveMax(roll.blueMarket.collateralToken, BLUE);
            IMorpho(BLUE).supplyCollateral(roll.blueMarket, collateralAssets, user, "");
        }
        IMorpho(BLUE).borrow(roll.blueMarket, cost + fee, 0, user, address(this));
        if (fee > 0) SafeTransferLib.safeTransfer(market.loanToken, roll.referralFeeRecipient, fee);

        TokenLib.forceApproveMax(market.loanToken, BLUE);
    }
}
