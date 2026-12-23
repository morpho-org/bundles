// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Morpho Association
pragma solidity 0.8.34;

import {WAD} from "../../lib/vault-v2/lib/midnight/src/libraries/ConstantsLib.sol";
import {IMidnight, Market, Offer} from "../../lib/vault-v2/lib/midnight/src/interfaces/IMidnight.sol";
import {IBuyerAssetsBound} from "../../lib/vault-v2/lib/midnight/src/interfaces/ICallbacks.sol";
import {
    SET_IS_ROOT_RATIFIED_SUCCESS
} from "../../lib/vault-v2/lib/midnight/src/ratifiers/interfaces/IRatifiersV1Common.sol";
import {UtilsLib} from "../../lib/vault-v2/lib/midnight/src/libraries/UtilsLib.sol";
import {IdLib} from "../../lib/vault-v2/lib/midnight/src/libraries/IdLib.sol";
import {TakeAmountsLib} from "../../lib/vault-v2/lib/midnight/src/periphery/libraries/TakeAmountsLib.sol";
import {ConsumableUnitsLib} from "../../lib/vault-v2/lib/midnight/src/periphery/libraries/ConsumableUnitsLib.sol";
import {IVaultV2} from "../../lib/vault-v2/src/interfaces/IVaultV2.sol";
import {IMidnightAdapter} from "../../lib/vault-v2/src/adapters/midnight/interfaces/IMidnightAdapter.sol";
import {
    IMidnightAdapterPriceRatifierV1
} from "../../lib/vault-v2/src/adapters/midnight/ratifiers/interfaces/IMidnightAdapterPriceRatifierV1.sol";
import {IMidnightAdapterBundlesV1, GroupCancellation, OfferFill} from "./interfaces/IMidnightAdapterBundlesV1.sol";

/// @dev This contract enables Midnight offer creation, cancellation and batch-takes for a Vault V2 through its MidnightAdapter, including the withdrawal of repaid credit at face value.
/// @dev Inherits the token safety requirements of Midnight.
/// @dev msg.sender must be an allocator of the adapter's parent vault.
/// @dev Buy and sell functions check msg.sender's allocator role only at entry, so fills can continue if the vault revokes it mid-batch.
/// @dev This contract must be an allocator of the vault beforehand.
/// @dev Curators must only grant this bundle allocator rights if every adapter that relies on the vault's allocator list for take() or setConsumed() always returns that vault from parentVault(), otherwise the bundle could authorize a caller using another vault's allocator list.
/// @dev The adapter must be a MidnightAdapter whose take returns the buyer and seller assets.
contract MidnightAdapterBundlesV1 is IMidnightAdapterBundlesV1 {
    address public immutable MIDNIGHT;
    address public immutable LOG;

    constructor(address _midnight, address _log) {
        MIDNIGHT = _midnight;
        LOG = _log;
    }

    /// MAKE-SIDE EXTERNAL FUNCTIONS ///

    /// @dev Cancels groupsToCancel for the adapter before activating the new root. Pass an empty array to skip cancellation.
    /// @dev Use consumption limits to avoid reposting oversized offers if additional fills occur before cancellation.
    /// @dev Each group's maxConsumed is the maximum acceptable Midnight consumption before cancellation, in the group's units or assets.
    /// @dev Set a group's maxConsumed to type(uint128).max to disable the limit for that group.
    /// @dev If newRoot is non-zero, activates newRoot on the sub-ratifier for the adapter and publishes payload.
    /// @dev If newRoot is zero, subRatifier and payload are ignored and ratifications are unchanged.
    /// @dev Supports MidnightAdapterPriceRatifierV1 and MidnightAdapterRateRatifierV1.
    /// @dev The adapter must enable the sub-ratifier before the offers can be taken.
    /// @dev This bundle notably does not check that:
    /// - Offers in newRoot or payload match the selected sub-ratifier and the adapter's constraints.
    /// - newRoot corresponds to the offers described by payload. The payload posted to LOG is not validated against any on-chain state or bundle inputs.
    /// - Prior offers are cancelled when reposting. Include their group IDs in groupsToCancel and use fresh group IDs for the new offers, otherwise both old and new offers remain takeable.
    function midnightAdapterBundlesV1CancelAndMake(
        address adapter,
        address subRatifier,
        bytes32 newRoot,
        GroupCancellation[] calldata groupsToCancel,
        bytes memory payload,
        uint256 deadline
    ) external {
        require(block.timestamp <= deadline, DeadlinePassed());
        require(IVaultV2(IMidnightAdapter(adapter).parentVault()).isAllocator(msg.sender), Unauthorized());
        require(IMidnightAdapter(adapter).midnight() == MIDNIGHT, InconsistentMidnight());

        for (uint256 i; i < groupsToCancel.length; i++) {
            GroupCancellation calldata cancellation = groupsToCancel[i];
            require(
                IMidnight(MIDNIGHT).consumed(adapter, cancellation.group) <= cancellation.maxConsumed,
                ConsumedAboveMax()
            );
            IMidnightAdapter(adapter).setConsumed(cancellation.group, type(uint128).max);
        }

        if (newRoot != bytes32(0)) {
            require(
                IMidnightAdapterPriceRatifierV1(subRatifier).setIsRootRatified(adapter, newRoot, true, address(this))
                    == SET_IS_ROOT_RATIFIED_SUCCESS,
                InvalidRatifierResponse()
            );

            log(payload);
        }
    }

    /// TAKE-SIDE EXTERNAL FUNCTIONS ///

    // Each order attempts the full target. Set the maximum shortfall to zero for fill-or-kill.
    // Any shortfall counts, including offers that disappeared or small takes rejected by adapter rate checks.
    // Only touched offers are checked to point to the given market.
    // The buy/sell functions below skip the offer if the take reverted. This avoids reverting the whole call when other offers passed as argument still have liquidity.
    // The vault is always the tokens payer (for buy) and the tokens receiver (for sell and withdraw), through the adapter.
    // Offers are taken in the order they are passed. One sensible strategy is to sort them by price (increasing to buy, decreasing to sell).
    // offerFills[i].units should prevent taking more than what is takeable w.r.t. the callback / the balances / the health.
    // For the buy functions below, the current market continuous fee must be at most maxContinuousFee when taking offers.
    // On buys, takerCallbackData[i] selects the funding source for offerFills[i].
    // Use abi.encode(address(0), "", address(0)) for the vault's idle assets.

    /// @dev The average buyer price in assets per unit (WAD) must be at most maxBuyerPrice. Set maxBuyerPrice to type(uint128).max to disable this limit.
    /// @dev The adapter may leave up to maxUnfilledUnits of targetUnits unfilled.
    function midnightAdapterBundlesV1BuyWithUnitsTarget(
        address adapter,
        Market memory market,
        uint256 targetUnits,
        uint256 maxUnfilledUnits,
        uint256 maxBuyerPrice,
        OfferFill[] memory offerFills,
        bytes[] calldata takerCallbackData,
        uint256 maxContinuousFee,
        uint256 deadline
    ) external {
        require(block.timestamp <= deadline, DeadlinePassed());
        require(takerCallbackData.length == offerFills.length, InconsistentLength());
        require(IVaultV2(IMidnightAdapter(adapter).parentVault()).isAllocator(msg.sender), Unauthorized());
        require(IMidnightAdapter(adapter).midnight() == MIDNIGHT, InconsistentMidnight());
        emit MarketOrder(adapter, msg.sender);
        // touchMarket to have the correct settlement fees.
        bytes32 id = IMidnight(MIDNIGHT).touchMarket(market);

        uint256 filledUnits;
        uint256 filledBuyerAssets;
        for (uint256 i; i < offerFills.length && filledUnits < targetUnits; i++) {
            OfferFill memory fill = offerFills[i];
            require(!fill.offer.buy, InconsistentSide());
            require(IdLib.toId(fill.offer.market) == id, InconsistentMarket());
            require(IMidnight(MIDNIGHT).continuousFee(id) <= maxContinuousFee, ContinuousFeeAboveMax());
            uint256 unitsToTake = min(
                targetUnits - filledUnits,
                fill.units,
                ConsumableUnitsLib.consumableUnits(MIDNIGHT, id, fill.offer),
                fill.offer.reduceOnly ? credit(market, id, fill.offer.maker) : type(uint256).max
            );
            try IMidnightAdapter(adapter)
                .take(fill.offer, fill.ratifierData, unitsToTake, takerCallbackData[i]) returns (
                uint256 resBuyerAssets, uint256
            ) {
                filledUnits += unitsToTake;
                filledBuyerAssets += resBuyerAssets;
            } catch {}
        }

        require(targetUnits - filledUnits <= maxUnfilledUnits, OutOfOffers());
        require(filledBuyerAssets <= UtilsLib.mulDivDown(maxBuyerPrice, filledUnits, WAD), BuyerPriceTooHigh());
    }

    /// @dev The average seller price in assets per unit (WAD) must be at least minSellerPrice.
    /// @dev If the adapter has credit, as much credit as possible is withdrawn to the vault before the take loop.
    /// @dev During a Midnight callback, this withdrawal can revert if it exceeds Midnight's loan token balance.
    /// @dev targetUnits = type(uint256).max targets the adapter's credit before withdrawing and taking offers.
    /// @dev Up to maxUnfilledUnits of the target may remain unfilled. Even when selling all credit, residual credit may keep the market in the adapter's marketIds and prevent entry into another market at the maxMarkets limit.
    function midnightAdapterBundlesV1SellWithUnitsTarget(
        address adapter,
        Market memory market,
        uint256 targetUnits,
        uint256 maxUnfilledUnits,
        uint256 minSellerPrice,
        OfferFill[] memory offerFills,
        uint256 deadline
    ) external {
        require(block.timestamp <= deadline, DeadlinePassed());
        address vault = IMidnightAdapter(adapter).parentVault();
        require(IVaultV2(vault).isAllocator(msg.sender), Unauthorized());
        require(IMidnightAdapter(adapter).midnight() == MIDNIGHT, InconsistentMidnight());
        emit MarketOrder(adapter, msg.sender);
        // touchMarket to have the correct settlement fees.
        bytes32 id = IMidnight(MIDNIGHT).touchMarket(market);

        uint256 currentCredit = credit(market, id, adapter);
        if (targetUnits == type(uint256).max) targetUnits = currentCredit;

        uint256 withdrawUnits = min(targetUnits, currentCredit, IMidnight(MIDNIGHT).withdrawable(id));
        if (withdrawUnits > 0) IVaultV2(vault).deallocate(adapter, abi.encode(market), withdrawUnits);
        uint256 filledUnits = withdrawUnits;
        uint256 filledSellerAssets = withdrawUnits;
        for (uint256 i; i < offerFills.length && filledUnits < targetUnits; i++) {
            OfferFill memory fill = offerFills[i];
            require(fill.offer.buy, InconsistentSide());
            require(IdLib.toId(fill.offer.market) == id, InconsistentMarket());
            uint256 unitsToTake = min(
                targetUnits - filledUnits,
                fill.units,
                ConsumableUnitsLib.consumableUnits(MIDNIGHT, id, fill.offer),
                fill.offer.reduceOnly ? debt(id, fill.offer.maker) : type(uint256).max,
                TakeAmountsLib.buyerAssetsToUnits(MIDNIGHT, id, fill.offer, buyerAssetsBound(id, fill.offer))
            );
            try IMidnightAdapter(adapter).take(fill.offer, fill.ratifierData, unitsToTake, "") returns (
                uint256, uint256 resSellerAssets
            ) {
                filledUnits += unitsToTake;
                filledSellerAssets += resSellerAssets;
            } catch {}
        }

        require(targetUnits - filledUnits <= maxUnfilledUnits, OutOfOffers());
        require(filledSellerAssets >= UtilsLib.mulDivUp(minSellerPrice, filledUnits, WAD), SellerPriceTooLow());
    }

    /// @dev The vault may pay up to maxUnfilledBuyerAssets less than targetBuyerAssets.
    /// @dev The average buyer price in assets per unit (WAD) must be at most maxBuyerPrice. Set maxBuyerPrice to type(uint128).max to disable this limit.
    function midnightAdapterBundlesV1BuyWithAssetsTarget(
        address adapter,
        Market memory market,
        uint256 targetBuyerAssets,
        uint256 maxUnfilledBuyerAssets,
        uint256 maxBuyerPrice,
        OfferFill[] memory offerFills,
        bytes[] calldata takerCallbackData,
        uint256 maxContinuousFee,
        uint256 deadline
    ) external {
        require(block.timestamp <= deadline, DeadlinePassed());
        require(takerCallbackData.length == offerFills.length, InconsistentLength());
        require(IVaultV2(IMidnightAdapter(adapter).parentVault()).isAllocator(msg.sender), Unauthorized());
        require(IMidnightAdapter(adapter).midnight() == MIDNIGHT, InconsistentMidnight());
        emit MarketOrder(adapter, msg.sender);
        // touchMarket to have the correct settlement fees.
        bytes32 id = IMidnight(MIDNIGHT).touchMarket(market);

        uint256 targetFilledBuyerAssets = targetBuyerAssets;

        uint256 filledUnits;
        uint256 filledBuyerAssets;
        for (uint256 i; i < offerFills.length && filledBuyerAssets < targetFilledBuyerAssets; i++) {
            OfferFill memory fill = offerFills[i];
            require(!fill.offer.buy, InconsistentSide());
            require(IdLib.toId(fill.offer.market) == id, InconsistentMarket());
            require(IMidnight(MIDNIGHT).continuousFee(id) <= maxContinuousFee, ContinuousFeeAboveMax());
            uint256 unitsToTake = min(
                TakeAmountsLib.buyerAssetsToUnits(
                    MIDNIGHT, id, fill.offer, targetFilledBuyerAssets - filledBuyerAssets
                ),
                fill.units,
                ConsumableUnitsLib.consumableUnits(MIDNIGHT, id, fill.offer),
                fill.offer.reduceOnly ? credit(market, id, fill.offer.maker) : type(uint256).max
            );
            try IMidnightAdapter(adapter)
                .take(fill.offer, fill.ratifierData, unitsToTake, takerCallbackData[i]) returns (
                uint256 resBuyerAssets, uint256
            ) {
                filledUnits += unitsToTake;
                filledBuyerAssets += resBuyerAssets;
            } catch {}
        }

        require(targetFilledBuyerAssets - filledBuyerAssets <= maxUnfilledBuyerAssets, OutOfOffers());
        require(filledBuyerAssets <= UtilsLib.mulDivDown(maxBuyerPrice, filledUnits, WAD), BuyerPriceTooHigh());
    }

    /// @dev The vault may receive up to maxUnfilledSellerAssets less than targetSellerAssets.
    /// @dev If the adapter has credit, as much credit as possible is withdrawn to the vault before the take loop.
    /// @dev During a Midnight callback, this withdrawal can revert if it exceeds Midnight's loan token balance.
    /// @dev The average seller price in assets per unit (WAD) must be at least minSellerPrice.
    function midnightAdapterBundlesV1SellWithAssetsTarget(
        address adapter,
        Market memory market,
        uint256 targetSellerAssets,
        uint256 maxUnfilledSellerAssets,
        uint256 minSellerPrice,
        OfferFill[] memory offerFills,
        uint256 deadline
    ) external {
        require(block.timestamp <= deadline, DeadlinePassed());
        address vault = IMidnightAdapter(adapter).parentVault();
        require(IVaultV2(vault).isAllocator(msg.sender), Unauthorized());
        require(IMidnightAdapter(adapter).midnight() == MIDNIGHT, InconsistentMidnight());
        emit MarketOrder(adapter, msg.sender);
        // touchMarket to have the correct settlement fees.
        bytes32 id = IMidnight(MIDNIGHT).touchMarket(market);

        uint256 targetFilledSellerAssets = targetSellerAssets;

        uint256 withdrawUnits =
            min(targetFilledSellerAssets, credit(market, id, adapter), IMidnight(MIDNIGHT).withdrawable(id));
        if (withdrawUnits > 0) IVaultV2(vault).deallocate(adapter, abi.encode(market), withdrawUnits);
        uint256 filledUnits = withdrawUnits;
        uint256 filledSellerAssets = withdrawUnits;
        for (uint256 i; i < offerFills.length && filledSellerAssets < targetFilledSellerAssets; i++) {
            OfferFill memory fill = offerFills[i];
            require(fill.offer.buy, InconsistentSide());
            require(IdLib.toId(fill.offer.market) == id, InconsistentMarket());
            uint256 unitsToTake = min(
                TakeAmountsLib.sellerAssetsToUnits(
                    MIDNIGHT, id, fill.offer, targetFilledSellerAssets - filledSellerAssets
                ),
                fill.units,
                ConsumableUnitsLib.consumableUnits(MIDNIGHT, id, fill.offer),
                fill.offer.reduceOnly ? debt(id, fill.offer.maker) : type(uint256).max,
                TakeAmountsLib.buyerAssetsToUnits(MIDNIGHT, id, fill.offer, buyerAssetsBound(id, fill.offer))
            );
            try IMidnightAdapter(adapter).take(fill.offer, fill.ratifierData, unitsToTake, "") returns (
                uint256, uint256 resSellerAssets
            ) {
                filledUnits += unitsToTake;
                filledSellerAssets += resSellerAssets;
            } catch {}
        }

        require(targetFilledSellerAssets - filledSellerAssets <= maxUnfilledSellerAssets, OutOfOffers());
        require(filledSellerAssets >= UtilsLib.mulDivUp(minSellerPrice, filledUnits, WAD), SellerPriceTooLow());
    }

    /// INTERNAL FUNCTIONS ///

    /// @dev Returns user's credit on market, after fee accrual and slashing.
    function credit(Market memory market, bytes32 id, address user) internal view returns (uint256) {
        (uint128 userCredit,,) = IMidnight(MIDNIGHT).updatePositionView(market, id, user);
        return userCredit;
    }

    /// @dev Returns user's debt on market.
    function debt(bytes32 id, address user) internal view returns (uint256) {
        return IMidnight(MIDNIGHT).debt(id, user);
    }

    /// @dev Returns the maker's callback funding cap in buyer assets for a buy offer.
    /// @dev Buy offers already limit buyer assets to uint128.max through maxAssets or maxUnits and buyerPrice <= WAD.
    function buyerAssetsBound(bytes32 id, Offer memory offer) internal view returns (uint256) {
        if (offer.callback == address(0)) return type(uint128).max;
        try IBuyerAssetsBound(offer.callback)
            .buyerAssetsBound(id, offer.market, offer.maker, offer.callbackData) returns (
            uint256 bound
        ) {
            return UtilsLib.min(bound, type(uint128).max);
        } catch {
            return type(uint128).max;
        }
    }

    /// @dev Calls the log contract and bubbles up any revert data.
    function log(bytes memory payload) internal {
        (bool success, bytes memory returndata) = LOG.call(payload);
        if (!success) {
            assembly ("memory-safe") {
                revert(add(returndata, 0x20), mload(returndata))
            }
        }
    }

    /// @dev Returns min(x, y, z).
    function min(uint256 x, uint256 y, uint256 z) internal pure returns (uint256) {
        return UtilsLib.min(UtilsLib.min(x, y), z);
    }

    /// @dev Returns min(x, y, z, w).
    function min(uint256 x, uint256 y, uint256 z, uint256 w) internal pure returns (uint256) {
        return UtilsLib.min(UtilsLib.min(x, y), UtilsLib.min(z, w));
    }

    /// @dev Returns min(x, y, z, w, v).
    function min(uint256 x, uint256 y, uint256 z, uint256 w, uint256 v) internal pure returns (uint256) {
        return UtilsLib.min(min(x, y, z), UtilsLib.min(w, v));
    }
}
