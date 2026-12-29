// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Morpho Association
pragma solidity 0.8.34;

import {IMidnight, Market, Offer} from "../../lib/midnight/src/interfaces/IMidnight.sol";
import {IBuyerAssetsBound} from "../../lib/midnight/src/interfaces/ICallbacks.sol";
import {IMorpho} from "../../lib/morpho-blue/src/interfaces/IMorpho.sol";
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
import {IBlueToMidnightRollingBundlesV1, RollParams} from "./interfaces/IBlueToMidnightRollingBundlesV1.sol";

/// @dev The caller must authorize this bundle on both protocols. No wallet funds or token approvals are needed.
/// @dev Move exactly collateral.assets of the matching Midnight collateral, zero to skip or uint256.max for the full balance.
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
        RollParams memory roll,
        uint256 repayAssets,
        uint256 repayShares,
        uint256 maxUnits,
        OfferFill[] memory offerFills
    ) external {
        validate(market, roll);
        require(block.timestamp <= market.maturity, MarketMatured());
        if (repayShares == type(uint256).max) {
            repayShares = IMorpho(BLUE).position(MarketParamsLib.id(roll.blueMarket), msg.sender).borrowShares;
        }
        (, uint256 shares) = IMorpho(BLUE)
            .repay(
                roll.blueMarket,
                repayAssets,
                repayShares,
                msg.sender,
                abi.encode(msg.sender, market, roll, maxUnits, offerFills)
            );
        require(shares > 0, ZeroSharesRepaid());
    }

    /// @dev Blue calls only the initiator, after reducing debt and before pulling the actual repayment amount.
    function onMorphoRepay(uint256 assets, bytes calldata data) external {
        require(msg.sender == BLUE, UnauthorizedCallback());
        (address user, Market memory market, RollParams memory roll, uint256 maxUnits, OfferFill[] memory fills) =
            abi.decode(data, (address, Market, RollParams, uint256, OfferFill[]));
        bytes32 id = IMidnight(MIDNIGHT).touchMarket(market);

        uint256 collateralAssets = roll.collateral.assets;
        if (collateralAssets == type(uint256).max) {
            collateralAssets = IMorpho(BLUE).position(MarketParamsLib.id(roll.blueMarket), user).collateral;
        }
        if (collateralAssets > 0) {
            IMorpho(BLUE).withdrawCollateral(roll.blueMarket, collateralAssets, user, address(this));
            TokenLib.forceApproveMax(roll.blueMarket.collateralToken, MIDNIGHT);
            IMidnight(MIDNIGHT).supplyCollateral(market, roll.collateral.collateralIndex, collateralAssets, user);
        }

        uint256 fee = assets.mulDivDown(roll.referralFeePct, WAD - roll.referralFeePct);
        sell(id, user, fills, assets + fee, maxUnits);
        if (fee > 0) SafeTransferLib.safeTransfer(market.loanToken, roll.referralFeeRecipient, fee);
        TokenLib.forceApproveMax(market.loanToken, BLUE);
    }

    function sell(bytes32 id, address user, OfferFill[] memory fills, uint256 remaining, uint256 maxUnits) internal {
        uint256 sold;
        for (uint256 i; i < fills.length && remaining > 0; i++) {
            OfferFill memory fill = fills[i];
            Offer memory offer = fill.offer;
            require(offer.buy, InconsistentSide());
            require(IdLib.toId(offer.market) == id, InconsistentMarket());
            // Midnight rounds seller proceeds down. Skip offers that cannot fund any repayment.
            uint256 settlementFee = IMidnight(MIDNIGHT).settlementFee(id, offer.market.maturity - block.timestamp);
            uint256 price = TickLib.tickToPrice(offer.tick).zeroFloorSub(settlementFee);
            if (price == 0) continue;
            uint256 units = remaining.mulDivUp(WAD, price);
            units = units.min(fill.units).min(ConsumableUnitsLib.consumableUnits(MIDNIGHT, id, offer));
            if (offer.reduceOnly) units = units.min(IMidnight(MIDNIGHT).debt(id, offer.maker));
            if (offer.callback != address(0)) {
                // The optional bound may be absent even when the callback implements onBuy.
                (bool success, bytes memory result) = offer.callback
                    .staticcall(
                        abi.encodeCall(
                            IBuyerAssetsBound.buyerAssetsBound, (id, offer.market, offer.maker, offer.callbackData)
                        )
                    );
                if (success && result.length >= 32) {
                    uint256 bound = abi.decode(result, (uint256)).min(type(uint128).max);
                    units = units.min(TakeAmountsLib.buyerAssetsToUnits(MIDNIGHT, id, offer, bound));
                }
            }
            if (units.mulDivDown(price, WAD) == 0) continue;
            try IMidnight(MIDNIGHT).take(offer, fill.ratifierData, units, user, address(this), address(0), "") returns (
                uint256, uint256 sellerAssets
            ) {
                sold += units;
                remaining -= sellerAssets;
            } catch {}
        }
        require(remaining == 0, OutOfOffers());
        require(sold <= maxUnits, UnitsTooHigh());
    }

    function validate(Market memory market, RollParams memory roll) internal view {
        require(block.timestamp <= roll.deadline, DeadlinePassed());
        require(roll.referralFeePct < WAD, PctExceeded());
        require(market.loanToken == roll.blueMarket.loanToken, InconsistentLoanToken());
        if (roll.collateral.assets > 0) {
            require(
                market.collateralParams[roll.collateral.collateralIndex].token == roll.blueMarket.collateralToken,
                InconsistentCollateralToken()
            );
        }
    }
}
