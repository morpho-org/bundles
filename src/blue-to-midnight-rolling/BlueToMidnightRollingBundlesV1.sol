// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Morpho Association
pragma solidity 0.8.34;

import {IMidnight, Market, Offer} from "../../lib/midnight/src/interfaces/IMidnight.sol";
import {IBuyerAssetsBound} from "../../lib/midnight/src/interfaces/ICallbacks.sol";
import {IMorpho, MarketParams} from "../../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {IMorphoRepayCallback} from "../../lib/morpho-blue/src/interfaces/IMorphoCallbacks.sol";
import {MarketParamsLib} from "../../lib/morpho-blue/src/libraries/MarketParamsLib.sol";
import {TickLib} from "../../lib/midnight/src/libraries/TickLib.sol";
import {TakeAmountsLib} from "../../lib/midnight/src/periphery/libraries/TakeAmountsLib.sol";
import {UtilsLib} from "../../lib/midnight/src/libraries/UtilsLib.sol";
import {IdLib} from "../../lib/midnight/src/libraries/IdLib.sol";
import {SafeTransferLib} from "../../lib/midnight/src/libraries/SafeTransferLib.sol";
import {ConsumableUnitsLib} from "../../lib/midnight/src/periphery/libraries/ConsumableUnitsLib.sol";
import {WAD} from "../../lib/midnight/src/libraries/ConstantsLib.sol";
import {TokenLib} from "../libraries/TokenLib.sol";
import {OfferFill} from "../midnight/interfaces/IMidnightBundlesV2.sol";
import {IBlueToMidnightRollingBundlesV1} from "./interfaces/IBlueToMidnightRollingBundlesV1.sol";

/// @dev The caller must authorize this bundle on Midnight and Blue. No token approvals are needed.
/// @dev Both protocols enforce health. Users should check both oracles, LLTVs and the variable rate on Blue.
/// @dev Inherits both protocols' token assumptions and requires support for approve(0) then approve(uint256.max).
/// @dev The referral fee is floor(repayment cost * referralFeePct / (WAD - referralFeePct)).
contract BlueToMidnightRollingBundlesV1 is IBlueToMidnightRollingBundlesV1, IMorphoRepayCallback {
    using UtilsLib for uint256;

    address public immutable MIDNIGHT;
    address public immutable BLUE;

    constructor(address _midnight, address _blue) {
        MIDNIGHT = _midnight;
        BLUE = _blue;
    }

    /// @dev Repay on Blue in either assets or shares. Set repayShares to uint256.max to close all debt after accrual.
    /// @dev Sell across buy offers in order, skipping failed takes. Existing Midnight credit is sold before creating debt.
    /// @dev maxUnits caps all units sold, including those covering settlement and referral fees.
    function blueToMidnightRollingBundlesV1Roll(
        Market memory market,
        MarketParams memory blueMarket,
        uint256 repayAssets,
        uint256 repayShares,
        uint256 maxUnits,
        OfferFill[] memory offerFills,
        uint256 collateralIndex,
        uint256 collateralAssets,
        uint256 referralFeePct,
        address referralFeeRecipient,
        uint256 deadline
    ) external {
        require(block.timestamp <= deadline, DeadlinePassed());
        require(block.timestamp <= market.maturity, MarketMatured());
        require(referralFeePct < WAD, PctExceeded());
        require(market.loanToken == blueMarket.loanToken, InconsistentLoanToken());
        require(
            market.collateralParams[collateralIndex].token == blueMarket.collateralToken, InconsistentCollateralToken()
        );

        if (repayShares == type(uint256).max) {
            repayShares = IMorpho(BLUE).position(MarketParamsLib.id(blueMarket), msg.sender).borrowShares;
        }
        bytes memory data = abi.encode(
            msg.sender,
            market,
            blueMarket,
            maxUnits,
            offerFills,
            collateralIndex,
            collateralAssets,
            referralFeePct,
            referralFeeRecipient
        );
        TokenLib.forceApproveMax(market.loanToken, BLUE);
        (, uint256 shares) = IMorpho(BLUE).repay(blueMarket, repayAssets, repayShares, msg.sender, data);
        require(shares > 0, ZeroSharesRepaid());
    }

    function onMorphoRepay(uint256 assets, bytes calldata data) external {
        require(msg.sender == BLUE, UnauthorizedCallback());

        (
            address user,
            Market memory market,
            MarketParams memory blueMarket,
            uint256 maxUnits,
            OfferFill[] memory offerFills,
            uint256 collateralIndex,
            uint256 collateralAssets,
            uint256 referralFeePct,
            address referralFeeRecipient
        ) = abi.decode(data, (address, Market, MarketParams, uint256, OfferFill[], uint256, uint256, uint256, address));

        bytes32 id = IMidnight(MIDNIGHT).touchMarket(market);
        IMorpho(BLUE).withdrawCollateral(blueMarket, collateralAssets, user, address(this));
        TokenLib.forceApproveMax(blueMarket.collateralToken, MIDNIGHT);
        IMidnight(MIDNIGHT).supplyCollateral(market, collateralIndex, collateralAssets, user);

        uint256 referralFeeAssets = assets.mulDivDown(referralFeePct, WAD - referralFeePct);
        uint256 targetFilledSellerAssets = assets + referralFeeAssets;
        uint256 filledUnits;
        uint256 filledSellerAssets;
        for (uint256 i; i < offerFills.length && filledSellerAssets < targetFilledSellerAssets; i++) {
            OfferFill memory fill = offerFills[i];
            require(fill.offer.buy, InconsistentSide());
            require(IdLib.toId(fill.offer.market) == id, InconsistentMarket());

            // Midnight rounds seller proceeds down. Skip offers that cannot fund any repayment.
            uint256 settlementFee = IMidnight(MIDNIGHT).settlementFee(id, market.maturity - block.timestamp);
            uint256 sellerPrice = TickLib.tickToPrice(fill.offer.tick).zeroFloorSub(settlementFee);
            if (sellerPrice > 0) {
                uint256 unitsToTake = min(
                    TakeAmountsLib.sellerAssetsToUnits(
                        MIDNIGHT, id, fill.offer, targetFilledSellerAssets - filledSellerAssets
                    ),
                    fill.units,
                    ConsumableUnitsLib.consumableUnits(MIDNIGHT, id, fill.offer),
                    fill.offer.reduceOnly ? IMidnight(MIDNIGHT).debt(id, fill.offer.maker) : type(uint256).max,
                    TakeAmountsLib.buyerAssetsToUnits(MIDNIGHT, id, fill.offer, buyerAssetsBound(id, fill.offer))
                );
                if (unitsToTake.mulDivDown(sellerPrice, WAD) > 0) {
                    try IMidnight(MIDNIGHT)
                        .take(fill.offer, fill.ratifierData, unitsToTake, user, address(this), address(0), "") returns (
                        uint256, uint256 resSellerAssets
                    ) {
                        filledUnits += unitsToTake;
                        filledSellerAssets += resSellerAssets;
                    } catch {}
                }
            }
        }
        require(filledSellerAssets == targetFilledSellerAssets, OutOfOffers());
        require(filledUnits <= maxUnits, UnitsTooHigh());
        if (referralFeeAssets > 0) {
            SafeTransferLib.safeTransfer(market.loanToken, referralFeeRecipient, referralFeeAssets);
        }
    }

    function buyerAssetsBound(bytes32 id, Offer memory offer) internal view returns (uint256) {
        if (offer.callback == address(0)) return type(uint128).max;
        // The optional bound may be absent even when the callback implements onBuy.
        (bool success, bytes memory result) = offer.callback
            .staticcall(
                abi.encodeCall(IBuyerAssetsBound.buyerAssetsBound, (id, offer.market, offer.maker, offer.callbackData))
            );
        if (!success || result.length < 32) return type(uint128).max;
        return abi.decode(result, (uint256)).min(type(uint128).max);
    }

    function min(uint256 x, uint256 y, uint256 z, uint256 w, uint256 v) internal pure returns (uint256) {
        return x.min(y).min(z).min(w.min(v));
    }
}
