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
/// @dev Pass the exact positive amount of matching Midnight collateral to move.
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

    /// @dev Buys back exactly targetUnits (uint256.max for all debt), skipping failed takes and buyer prices above par including settlement fees.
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
        require(
            market.collateralParams[collateralIndex].token == blueMarket.collateralToken, InconsistentCollateralToken()
        );

        bytes32 id = IdLib.toId(market);
        uint256 debt = IMidnight(MIDNIGHT).debt(id, msg.sender);
        if (targetUnits == type(uint256).max) targetUnits = debt;
        require(targetUnits > 0 && targetUnits <= debt, InvalidUnits());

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
        TokenLib.forceApproveMax(blueMarket.collateralToken, BLUE);
        IMorpho(BLUE).supplyCollateral(blueMarket, collateralAssets, msg.sender, data);
    }

    /// @dev Blue credits collateral before calling the supplier and collects it when this callback returns.
    function onMorphoSupplyCollateral(uint256 collateralAssets, bytes calldata data) external {
        require(msg.sender == BLUE, UnauthorizedCallback());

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
        address loanToken = market.loanToken;
        TokenLib.forceApproveMax(loanToken, MIDNIGHT);

        uint256 filledUnits;
        uint256 filledBuyerAssets;
        for (uint256 i; i < offerFills.length && filledUnits < targetUnits; i++) {
            OfferFill memory fill = offerFills[i];
            require(!fill.offer.buy, InconsistentSide());
            require(IdLib.toId(fill.offer.market) == id, InconsistentMarket());
            if (fill.offer.tick <= MAX_TICK) {
                uint256 sellerPrice = TickLib.tickToPrice(fill.offer.tick);
                uint256 buyerPrice =
                    sellerPrice + IMidnight(MIDNIGHT).settlementFee(id, market.maturity.zeroFloorSub(block.timestamp));
                // A zero-price sale consumes no seller assets, regardless of its asset cap.
                uint256 unitsToTake = min(
                    targetUnits - filledUnits,
                    fill.units,
                    fill.offer.maxUnits == 0 && sellerPrice == 0
                        ? type(uint256).max
                        : ConsumableUnitsLib.consumableUnits(MIDNIGHT, id, fill.offer),
                    fill.offer.reduceOnly ? credit(market, id, fill.offer.maker) : type(uint256).max
                );
                require(unitsToTake <= IMidnight(MIDNIGHT).debt(id, user), InvalidUnits());

                // Enforce the budget even when the bundle holds donated tokens.
                uint256 nextCost = filledBuyerAssets + unitsToTake.mulDivUp(buyerPrice, WAD);
                uint256 nextFee = nextCost.mulDivDown(referralFeePct, WAD - referralFeePct);
                if (buyerPrice <= WAD && unitsToTake > 0 && nextCost + nextFee <= maxBorrowAssets) {
                    try IMidnight(MIDNIGHT)
                        .take(fill.offer, fill.ratifierData, unitsToTake, user, address(0), address(0), "") returns (
                        uint256 resBuyerAssets, uint256
                    ) {
                        filledUnits += unitsToTake;
                        filledBuyerAssets += resBuyerAssets;
                    } catch {}
                }
            }
        }
        if (repayEnabled) {
            uint256 repayUnits = UtilsLib.min(targetUnits - filledUnits, IMidnight(MIDNIGHT).debt(id, user));
            require(filledBuyerAssets + repayUnits <= maxBorrowAssets, BorrowAssetsTooHigh());
            if (repayUnits > 0) IMidnight(MIDNIGHT).repay(market, repayUnits, user, address(0), "");
            filledUnits += repayUnits;
            filledBuyerAssets += repayUnits;
        }

        require(filledUnits == targetUnits, OutOfOffers());

        IMidnight(MIDNIGHT).withdrawCollateral(market, collateralIndex, collateralAssets, user, address(this));

        uint256 referralFeeAssets = filledBuyerAssets.mulDivDown(referralFeePct, WAD - referralFeePct);
        require(filledBuyerAssets + referralFeeAssets <= maxBorrowAssets, BorrowAssetsTooHigh());
        if (referralFeeAssets > 0) SafeTransferLib.safeTransfer(loanToken, referralFeeRecipient, referralFeeAssets);

        uint256 remainder = maxBorrowAssets - filledBuyerAssets - referralFeeAssets;
        if (remainder > 0) {
            TokenLib.forceApproveMax(loanToken, BLUE);
            IMorpho(BLUE).repay(blueMarket, remainder, 0, user, "");
        }
    }

    function credit(Market memory market, bytes32 id, address user) internal view returns (uint256) {
        (uint128 userCredit,,) = IMidnight(MIDNIGHT).updatePositionView(market, id, user);
        return userCredit;
    }

    function min(uint256 x, uint256 y, uint256 z, uint256 w) internal pure returns (uint256) {
        return UtilsLib.min(UtilsLib.min(x, y), UtilsLib.min(z, w));
    }
}
