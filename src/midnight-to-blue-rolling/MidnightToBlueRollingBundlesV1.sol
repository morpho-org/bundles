// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Morpho Association
pragma solidity 0.8.34;

import {IMidnight, Market} from "../../lib/midnight/src/interfaces/IMidnight.sol";
import {IMorpho, MarketParams} from "../../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {IMorphoSupplyCollateralCallback} from "../../lib/morpho-blue/src/interfaces/IMorphoCallbacks.sol";
import {SafeTransferLib} from "../../lib/midnight/src/libraries/SafeTransferLib.sol";
import {TickLib, MAX_TICK} from "../../lib/midnight/src/libraries/TickLib.sol";
import {UtilsLib} from "../../lib/midnight/src/libraries/UtilsLib.sol";
import {IdLib} from "../../lib/midnight/src/libraries/IdLib.sol";
import {ConsumableUnitsLib} from "../../lib/midnight/src/periphery/libraries/ConsumableUnitsLib.sol";
import {WAD} from "../../lib/midnight/src/libraries/ConstantsLib.sol";
import {TokenLib} from "../libraries/TokenLib.sol";
import {OfferFill} from "../midnight/interfaces/IMidnightBundlesV2.sol";
import {IMidnightToBlueRollingBundlesV1} from "./interfaces/IMidnightToBlueRollingBundlesV1.sol";

/// @dev The caller must authorize this bundle on both protocols. No wallet funds or token approvals are needed.
/// @dev Move exactly collateralAssets of the matching Midnight collateral, zero to skip or uint256.max for the full balance.
/// @dev Both protocols enforce health. Users should check both oracles, LLTVs and the variable rate on Blue.
/// @dev Inherits both protocols' token assumptions and requires support for approve(0) then approve(uint256.max).
/// @dev The referral fee is floor(repayment cost * referralFeePct / (WAD - referralFeePct)).
contract MidnightToBlueRollingBundlesV1 is IMidnightToBlueRollingBundlesV1, IMorphoSupplyCollateralCallback {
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
    /// @dev Blue must support borrowing maxBorrowAssets up front (uint256.max for par plus referral fee).
    /// Unspent assets repay Blue. Borrow shares round up and repaid shares round down.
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
    ) external {
        require(block.timestamp <= deadline, DeadlinePassed());
        require(referralFeePct < WAD, PctExceeded());
        require(market.loanToken == blueMarket.loanToken, InconsistentLoanToken());
        if (collateralAssets > 0) {
            require(
                market.collateralParams[collateralIndex].token == blueMarket.collateralToken,
                InconsistentCollateralToken()
            );
        }

        bytes32 id = IdLib.toId(market);
        uint256 debt = IMidnight(MIDNIGHT).debt(id, msg.sender);
        if (targetUnits == type(uint256).max) targetUnits = debt;
        require(targetUnits > 0 && targetUnits <= debt, InvalidUnits());

        if (collateralAssets == type(uint256).max) {
            collateralAssets = IMidnight(MIDNIGHT).collateral(id, msg.sender, collateralIndex);
        }

        if (maxBorrowAssets == type(uint256).max) {
            maxBorrowAssets = targetUnits + targetUnits.mulDivDown(referralFeePct, WAD - referralFeePct);
        }
        bytes memory data = abi.encode(
            msg.sender,
            market,
            blueMarket,
            targetUnits,
            maxBorrowAssets,
            repayEnabled,
            offerFills,
            collateralIndex,
            referralFeePct,
            referralFeeRecipient
        );
        if (collateralAssets == 0) {
            settle(0, data);
        } else {
            TokenLib.forceApproveMax(blueMarket.collateralToken, BLUE);
            IMorpho(BLUE).supplyCollateral(blueMarket, collateralAssets, msg.sender, data);
        }
    }

    /// @dev Blue credits collateral before calling the supplier and collects it when this callback returns.
    function onMorphoSupplyCollateral(uint256 collateralAssets, bytes calldata data) external {
        require(msg.sender == BLUE, UnauthorizedCallback());
        settle(collateralAssets, data);
    }

    function settle(uint256 collateralAssets, bytes memory data) internal {
        (
            address user,
            Market memory market,
            MarketParams memory blueMarket,
            uint256 targetUnits,
            uint256 maxBorrowAssets,
            bool repayEnabled,
            OfferFill[] memory offerFills,
            uint256 collateralIndex,
            uint256 referralFeePct,
            address referralFeeRecipient
        ) = abi.decode(
            data, (address, Market, MarketParams, uint256, uint256, bool, OfferFill[], uint256, uint256, address)
        );

        if (maxBorrowAssets > 0) IMorpho(BLUE).borrow(blueMarket, maxBorrowAssets, 0, user, address(this));
        bytes32 id = IdLib.toId(market);
        TokenLib.forceApproveMax(market.loanToken, MIDNIGHT);
        uint256 filledUnits;
        uint256 cost;
        for (uint256 i; i < offerFills.length && filledUnits < targetUnits; i++) {
            OfferFill memory fill = offerFills[i];
            require(!fill.offer.buy, InconsistentSide());
            require(IdLib.toId(fill.offer.market) == id, InconsistentMarket());
            if (fill.offer.tick > MAX_TICK) continue;
            uint256 units = (targetUnits - filledUnits).min(fill.units);
            // A zero-price sale consumes no seller assets, regardless of its asset cap.
            uint256 sellerPrice = TickLib.tickToPrice(fill.offer.tick);
            if (fill.offer.maxUnits > 0 || sellerPrice > 0) {
                units = units.min(ConsumableUnitsLib.consumableUnits(MIDNIGHT, id, fill.offer));
            }
            if (fill.offer.reduceOnly) {
                (uint128 credit,,) = IMidnight(MIDNIGHT).updatePositionView(market, id, fill.offer.maker);
                units = units.min(credit);
            }
            if (units == 0) continue;
            require(units <= IMidnight(MIDNIGHT).debt(id, user), InvalidUnits());

            // Skip fills outside the budget even if the bundle holds donated tokens.
            uint256 price =
                sellerPrice + IMidnight(MIDNIGHT).settlementFee(id, market.maturity.zeroFloorSub(block.timestamp));
            uint256 nextCost = cost + units.mulDivUp(price, WAD);
            if (nextCost + nextCost.mulDivDown(referralFeePct, WAD - referralFeePct) > maxBorrowAssets) continue;
            try IMidnight(MIDNIGHT)
                .take(fill.offer, fill.ratifierData, units, user, address(0), address(0), "") returns (
                uint256 buyerAssets, uint256
            ) {
                filledUnits += units;
                cost += buyerAssets;
            } catch {}
        }

        uint256 remaining = targetUnits - filledUnits;
        require(remaining == 0 || repayEnabled, OutOfOffers());
        cost += remaining;
        uint256 fee = cost.mulDivDown(referralFeePct, WAD - referralFeePct);
        require(cost + fee <= maxBorrowAssets, BorrowAssetsTooHigh());
        if (remaining > 0) IMidnight(MIDNIGHT).repay(market, remaining, user, address(0), "");
        if (fee > 0) SafeTransferLib.safeTransfer(market.loanToken, referralFeeRecipient, fee);

        uint256 unused = maxBorrowAssets - cost - fee;
        if (unused > 0) {
            TokenLib.forceApproveMax(market.loanToken, BLUE);
            IMorpho(BLUE).repay(blueMarket, unused, 0, user, "");
        }
        if (collateralAssets > 0) {
            IMidnight(MIDNIGHT).withdrawCollateral(market, collateralIndex, collateralAssets, user, address(this));
        }
    }
}
