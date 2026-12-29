// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Morpho Association
pragma solidity 0.8.34;

import {IMidnight, Market} from "../../lib/midnight/src/interfaces/IMidnight.sol";
import {IMorpho, MarketParams} from "../../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {IBuyCallback, IRepayCallback} from "../../lib/midnight/src/interfaces/ICallbacks.sol";
import {TickLib, MAX_TICK} from "../../lib/midnight/src/libraries/TickLib.sol";
import {UtilsLib} from "../../lib/midnight/src/libraries/UtilsLib.sol";
import {IdLib} from "../../lib/midnight/src/libraries/IdLib.sol";
import {ConsumableUnitsLib} from "../../lib/midnight/src/periphery/libraries/ConsumableUnitsLib.sol";
import {WAD, CALLBACK_SUCCESS} from "../../lib/midnight/src/libraries/ConstantsLib.sol";
import {TokenLib} from "../libraries/TokenLib.sol";
import {OfferFill} from "../midnight/interfaces/IMidnightBundlesV2.sol";
import {IMidnightToBlueRollingBundlesV1} from "./interfaces/IMidnightToBlueRollingBundlesV1.sol";

/// @dev The caller must authorize this bundle on both protocols. No wallet funds or token approvals are needed.
/// @dev Move exactly collateralAssets of the matching Midnight collateral, zero to skip or uint256.max for the full balance.
/// @dev Both protocols enforce health. Users should check both oracles, LLTVs and the variable rate on Blue.
/// @dev Inherits both protocols' token assumptions and requires support for approve(0) then approve(uint256.max).
/// @dev The referral fee is floor(repayment cost * referralFeePct / (WAD - referralFeePct)).
contract MidnightToBlueRollingBundlesV1 is IMidnightToBlueRollingBundlesV1, IBuyCallback, IRepayCallback {
    using UtilsLib for uint256;

    address public immutable MIDNIGHT;
    address public immutable BLUE;

    bool internal transient expectingCallback;

    constructor(address _midnight, address _blue) {
        MIDNIGHT = _midnight;
        BLUE = _blue;
    }

    /// @dev Buys back exactly targetUnits (uint256.max for all debt), skipping failed takes in input order.
    /// @dev Pass no offers and enable repayment for a primary roll at face value.
    /// @dev If repayEnabled, repays any shortfall at par. Only the caller's existing debt can be bought back.
    /// @dev Each callback moves collateral pro rata and borrows its cost. Both positions must stay healthy
    /// after each fill. maxBorrowAssets includes the referral fee. Blue rounds borrow shares up per borrow.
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
        TokenLib.forceApproveMax(market.loanToken, MIDNIGHT);
        uint256 filledUnits;
        uint256 moved;
        uint256 cost;
        for (uint256 i; i < offerFills.length && filledUnits < targetUnits; i++) {
            OfferFill memory fill = offerFills[i];
            require(!fill.offer.buy, InconsistentSide());
            require(IdLib.toId(fill.offer.market) == id, InconsistentMarket());
            if (fill.offer.tick > MAX_TICK) continue;
            uint256 units = (targetUnits - filledUnits).min(fill.units);
            // A zero-price sale consumes no seller assets, regardless of its asset cap.
            if (fill.offer.maxUnits > 0 || TickLib.tickToPrice(fill.offer.tick) > 0) {
                units = units.min(ConsumableUnitsLib.consumableUnits(MIDNIGHT, id, fill.offer));
            }
            if (fill.offer.reduceOnly) {
                (uint128 credit,,) = IMidnight(MIDNIGHT).updatePositionView(market, id, fill.offer.maker);
                units = units.min(credit);
            }
            if (units == 0) continue;
            require(units <= IMidnight(MIDNIGHT).debt(id, msg.sender), InvalidUnits());

            // Round cumulative amounts so the last fill moves the exact remainder.
            uint256 nextMoved = collateralAssets.mulDivDown(filledUnits + units, targetUnits);
            expectingCallback = true;
            try IMidnight(MIDNIGHT)
                .take(
                    fill.offer,
                    fill.ratifierData,
                    units,
                    msg.sender,
                    address(0),
                    address(this),
                    abi.encode(blueMarket, collateralIndex, nextMoved - moved)
                ) returns (
                uint256 buyerAssets, uint256
            ) {
                filledUnits += units;
                moved = nextMoved;
                cost += buyerAssets;
            } catch {
                expectingCallback = false;
            }
        }
        if (filledUnits < targetUnits) {
            require(repayEnabled, OutOfOffers());
            expectingCallback = true;
            IMidnight(MIDNIGHT)
                .repay(
                    market,
                    targetUnits - filledUnits,
                    msg.sender,
                    address(this),
                    abi.encode(blueMarket, collateralIndex, collateralAssets - moved)
                );
            cost += targetUnits - filledUnits;
        }
        uint256 fee = cost.mulDivDown(referralFeePct, WAD - referralFeePct);
        require(cost + fee <= maxBorrowAssets, BorrowAssetsTooHigh());
        if (fee > 0) IMorpho(BLUE).borrow(blueMarket, fee, 0, msg.sender, referralFeeRecipient);
    }

    function onBuy(
        bytes32 id,
        Market memory market,
        uint256 buyerAssets,
        uint256,
        uint256,
        address buyer,
        bytes memory data
    ) external returns (bytes32) {
        return onRepay(id, market, buyerAssets, buyer, data);
    }

    /// @dev Midnight lets third parties name a callback. Consume the flag before any external call.
    function onRepay(bytes32, Market memory market, uint256 assets, address user, bytes memory data)
        public
        returns (bytes32)
    {
        require(msg.sender == MIDNIGHT && expectingCallback, UnauthorizedCallback());
        expectingCallback = false;
        (MarketParams memory blueMarket, uint256 collateralIndex, uint256 collateralAssets) =
            abi.decode(data, (MarketParams, uint256, uint256));
        if (collateralAssets > 0) {
            IMidnight(MIDNIGHT).withdrawCollateral(market, collateralIndex, collateralAssets, user, address(this));
            TokenLib.forceApproveMax(blueMarket.collateralToken, BLUE);
            IMorpho(BLUE).supplyCollateral(blueMarket, collateralAssets, user, "");
        }
        if (assets > 0) IMorpho(BLUE).borrow(blueMarket, assets, 0, user, address(this));
        return CALLBACK_SUCCESS;
    }
}
