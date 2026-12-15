// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Morpho Association
pragma solidity 0.8.34;

import {IMidnight, Market, Offer} from "../../lib/midnight/src/interfaces/IMidnight.sol";
import {IRepayCallback, IBuyerAssetsBound} from "../../lib/midnight/src/interfaces/ICallbacks.sol";
import {IMorpho} from "../../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {IMorphoFlashLoanCallback} from "../../lib/morpho-blue/src/interfaces/IMorphoCallbacks.sol";
import {UtilsLib} from "../../lib/midnight/src/libraries/UtilsLib.sol";
import {IdLib} from "../../lib/midnight/src/libraries/IdLib.sol";
import {SafeTransferLib} from "../../lib/midnight/src/libraries/SafeTransferLib.sol";
import {TakeAmountsLib} from "../../lib/midnight/src/periphery/libraries/TakeAmountsLib.sol";
import {ConsumableUnitsLib} from "../../lib/midnight/src/periphery/libraries/ConsumableUnitsLib.sol";
import {WAD, CALLBACK_SUCCESS} from "../../lib/midnight/src/libraries/ConstantsLib.sol";
import {TokenLib} from "../libraries/TokenLib.sol";
import {
    IMidnightTakeRollingBundlesV1,
    CollateralRoll,
    OfferFill,
    BorrowRoll
} from "./interfaces/IMidnightTakeRollingBundlesV1.sol";

/// @dev Rolls a Midnight position from a source market to a destination market with the same loan token, by taking existing offers.
/// @dev All entrypoints revert if the destination market has matured. Nothing requires the destination market to mature later than the source market.
/// @dev Users must make sure that the oracles and the LLTVs of the destination market are appropriate; otherwise, their position on the destination market could be left close to liquidation.
/// @dev The rate and price bounds should take into consideration that they are checked on amounts rounded against msg.sender by up to 1 per take.
/// @dev Only touched offers are checked to point to the expected market.
/// @dev Offers are skipped if their take reverts. This avoids reverting the whole call when other offers passed as argument still have liquidity.
/// @dev Offers are taken in the order they are passed. One sensible strategy is to sort them by price (increasing to buy, decreasing to sell).
/// @dev offerFills[i].units should prevent taking more than what is takeable w.r.t. the callback / the balances / the health.
/// @dev No token is pulled from or sent to msg.sender, so no token approval is needed.
/// @dev Unusable with tokens that revert on such a sequence: approve(..., 0); approve(..., type(uint256).max).
/// @dev Inherits the token safety requirements of Midnight and Morpho Blue.
/// @dev The users must authorize this contract on Midnight beforehand.
contract MidnightTakeRollingBundlesV1 is IMidnightTakeRollingBundlesV1, IRepayCallback, IMorphoFlashLoanCallback {
    using UtilsLib for uint256;

    address public immutable MIDNIGHT;
    address public immutable BLUE;

    /// @dev Set to true in the borrow roll with repay entrypoint, cleared in the repay callback.
    bool internal transient inRollBorrowWithRepay;

    constructor(address _midnight, address _blue) {
        MIDNIGHT = _midnight;
        BLUE = _blue;
    }

    /// BORROW ROLL ///

    /// @dev Repays repayUnits of msg.sender's debt on sourceMarket at face value, moves collateral to destMarket and sells there exactly repayUnits + the referral fee of loan assets.
    /// @dev repayUnits = type(uint256).max targets msg.sender's debt on sourceMarket.
    /// @dev maxNetRate upper-bounds the realized rate of the roll, net of the settlement fee and the referral fee: the units sold on destMarket are at most repayUnits * (1 + maxNetRate * timeToMaturity).
    /// @dev maxNetRate is a WAD-scaled per-second rate, quoted as simple interest over the time to maturity of destMarket.
    /// @dev The referral fee is repayUnits * referralFeePct / (WAD - referralFeePct).
    /// @dev Set collateralRolls[i].assets to type(uint256).max to move msg.sender's full balance of that collateral at the time of withdrawal.
    /// @dev The collaterals that are not in collateralRolls stay on sourceMarket.
    /// @dev The collateral is withdrawn after the debt on sourceMarket is reduced by repayUnits, and the source position must be healthy after each withdrawal.
    /// @dev The collateral is moved before selling on destMarket and must be enough for the destination position to be healthy.
    /// @dev Takes on destMarket that would leave msg.sender unhealthy are skipped.
    /// @dev The debt opened on destMarket is larger than the debt repaid on sourceMarket when the destination offers are priced below 1.
    /// @dev In particular, a position close to its maximum debt might not be rollable entirely without supplying collateral on destMarket or reducing the debt on sourceMarket beforehand.
    /// @dev If msg.sender has credit on destMarket, selling reduces it before increasing the debt.
    /// @dev The repaid units are withdrawable on sourceMarket while selling on destMarket, so destination buy offers can be funded by withdrawing the maker's credit on sourceMarket from their callback.
    function midnightTakeRollingBundlesV1RollBorrowWithRepay(
        Market memory sourceMarket,
        Market memory destMarket,
        uint256 repayUnits,
        uint256 maxNetRate,
        CollateralRoll[] memory collateralRolls,
        OfferFill[] memory destOfferFills,
        uint256 referralFeePct,
        address referralFeeRecipient,
        uint256 deadline
    ) external {
        require(block.timestamp <= deadline, DeadlinePassed());
        require(block.timestamp <= destMarket.maturity, DestMarketMatured());
        require(referralFeePct < WAD, PctExceeded());
        require(sourceMarket.loanToken == destMarket.loanToken, InconsistentLoanToken());

        if (repayUnits == type(uint256).max) {
            repayUnits = IMidnight(MIDNIGHT).debt(IdLib.toId(sourceMarket), msg.sender);
        }

        bytes memory data = abi.encode(
            BorrowRoll({
                destMarket: destMarket,
                maxNetRate: maxNetRate,
                collateralRolls: collateralRolls,
                destOfferFills: destOfferFills,
                referralFeePct: referralFeePct,
                referralFeeRecipient: referralFeeRecipient
            })
        );
        inRollBorrowWithRepay = true;
        IMidnight(MIDNIGHT).repay(sourceMarket, repayUnits, msg.sender, address(this), data);
    }

    /// @dev Buys targetUnits on sourceMarket across sourceOfferFills to reduce msg.sender's debt, moves collateral to destMarket and sells there exactly what was paid on sourceMarket + the referral fee.
    /// @dev targetUnits = type(uint256).max targets msg.sender's debt on sourceMarket before taking offers.
    /// @dev Only msg.sender's debt can be bought back: msg.sender's credit on sourceMarket never increases.
    /// @dev If repayEnabled and msg.sender has debt, the remaining amount not covered by the take loop is repaid.
    /// @dev The purchases and the repayment are paid with a flash loan of maxBuyerAssets from Blue, repaid with what is sold on destMarket: Blue must hold that amount of the loan token, and maxBuyerAssets must not be zero.
    /// @dev maxBuyerAssets thus upper-bounds filledBuyerAssets, the loan assets paid to buy back and repay the debt on sourceMarket: a take on sourceMarket that costs more than what is left of the flash loan is skipped.
    /// @dev maxBuyerAssets does not include the referral fee, which is bounded by maxNetRate.
    /// @dev The bound relies on this contract holding no loan token besides the flash loan: loan tokens sent to this contract beforehand can be spent on top of maxBuyerAssets.
    /// @dev maxNetRate upper-bounds the realized rate on destMarket, net of the settlement fee and the referral fee: the units sold on destMarket are at most filledBuyerAssets * (1 + maxNetRate * timeToMaturity).
    /// @dev maxNetRate is a WAD-scaled per-second rate, quoted as simple interest over the time to maturity of destMarket.
    /// @dev The referral fee is filledBuyerAssets * referralFeePct / (WAD - referralFeePct).
    /// @dev Source makers are paid before the destination offers are taken, so they can fund destination buy offers with the proceeds.
    /// @dev The collateral, the health and the destination offers are handled as in midnightTakeRollingBundlesV1RollBorrowWithRepay.
    function midnightTakeRollingBundlesV1RollBorrowWithBuy(
        Market memory sourceMarket,
        Market memory destMarket,
        uint256 targetUnits,
        uint256 maxBuyerAssets,
        uint256 maxNetRate,
        bool repayEnabled,
        OfferFill[] memory sourceOfferFills,
        CollateralRoll[] memory collateralRolls,
        OfferFill[] memory destOfferFills,
        uint256 referralFeePct,
        address referralFeeRecipient,
        uint256 deadline
    ) external {
        require(block.timestamp <= deadline, DeadlinePassed());
        require(block.timestamp <= destMarket.maturity, DestMarketMatured());
        require(referralFeePct < WAD, PctExceeded());
        require(sourceMarket.loanToken == destMarket.loanToken, InconsistentLoanToken());

        if (targetUnits == type(uint256).max) {
            targetUnits = IMidnight(MIDNIGHT).debt(IdLib.toId(sourceMarket), msg.sender);
        }

        bytes memory data = abi.encode(
            msg.sender,
            sourceMarket,
            targetUnits,
            repayEnabled,
            sourceOfferFills,
            BorrowRoll({
                destMarket: destMarket,
                maxNetRate: maxNetRate,
                collateralRolls: collateralRolls,
                destOfferFills: destOfferFills,
                referralFeePct: referralFeePct,
                referralFeeRecipient: referralFeeRecipient
            })
        );
        TokenLib.forceApproveMax(sourceMarket.loanToken, BLUE);
        IMorpho(BLUE).flashLoan(sourceMarket.loanToken, maxBuyerAssets, data);
    }

    /// LEND ROLL ///

    /// @dev Sells targetUnits of msg.sender's credit on sourceMarket across sourceOfferFills, and buys on destMarket across destOfferFills with exactly the proceeds - the referral fee.
    /// @dev targetUnits = type(uint256).max targets msg.sender's credit on sourceMarket before withdrawing and taking offers.
    /// @dev Only msg.sender's credit can be sold: msg.sender's debt on sourceMarket never increases.
    /// @dev If msg.sender has credit, as much credit as possible is withdrawn before the take loop.
    /// @dev minSellerPrice lower-bounds the WAD-scaled price at which the credit is sold on sourceMarket, net of the settlement fee: filledSellerAssets is at least targetUnits * minSellerPrice / WAD, where filledSellerAssets is the loan assets received on sourceMarket.
    /// @dev minNetRate lower-bounds the realized rate on destMarket, net of the settlement fee and the referral fee: the units bought on destMarket are at least filledSellerAssets * (1 + minNetRate * timeToMaturity).
    /// @dev minNetRate is a WAD-scaled per-second rate, quoted as simple interest over the time to maturity of destMarket. It does not account for the continuous fees.
    /// @dev minNetRate = 0 only requires the referral fee to be lower than the discount at which the units are bought.
    /// @dev The referral fee is filledSellerAssets * referralFeePct / WAD.
    /// @dev If msg.sender has debt on destMarket, buying reduces it before increasing the credit.
    /// @dev The destMarket continuous fee must be at most maxContinuousFee when taking offers.
    function midnightTakeRollingBundlesV1RollLendWithSell(
        Market memory sourceMarket,
        Market memory destMarket,
        uint256 targetUnits,
        uint256 minSellerPrice,
        uint256 minNetRate,
        OfferFill[] memory sourceOfferFills,
        OfferFill[] memory destOfferFills,
        uint256 referralFeePct,
        address referralFeeRecipient,
        uint256 maxContinuousFee,
        uint256 deadline
    ) external {
        require(block.timestamp <= deadline, DeadlinePassed());
        require(block.timestamp <= destMarket.maturity, DestMarketMatured());
        require(referralFeePct < WAD, PctExceeded());
        require(sourceMarket.loanToken == destMarket.loanToken, InconsistentLoanToken());
        // touchMarket to have the correct settlement fees.
        bytes32 sourceId = IMidnight(MIDNIGHT).touchMarket(sourceMarket);
        bytes32 destId = IMidnight(MIDNIGHT).touchMarket(destMarket);

        uint256 currentCredit = credit(sourceMarket, sourceId, msg.sender);
        if (targetUnits == type(uint256).max) targetUnits = currentCredit;

        uint256 withdrawUnits = min(targetUnits, currentCredit, IMidnight(MIDNIGHT).withdrawable(sourceId));
        if (withdrawUnits > 0) IMidnight(MIDNIGHT).withdraw(sourceMarket, withdrawUnits, msg.sender, address(this));
        uint256 filledUnits = withdrawUnits;
        uint256 filledSellerAssets = withdrawUnits;
        for (uint256 i; i < sourceOfferFills.length && filledUnits < targetUnits; i++) {
            OfferFill memory fill = sourceOfferFills[i];
            require(fill.offer.buy, InconsistentSide());
            require(IdLib.toId(fill.offer.market) == sourceId, InconsistentMarket());
            uint256 unitsToTake = min(
                targetUnits - filledUnits,
                fill.units,
                ConsumableUnitsLib.consumableUnits(MIDNIGHT, sourceId, fill.offer),
                fill.offer.reduceOnly ? debt(sourceId, fill.offer.maker) : type(uint256).max,
                TakeAmountsLib.buyerAssetsToUnits(
                    MIDNIGHT, sourceId, fill.offer, buyerAssetsBound(sourceId, fill.offer)
                )
            );
            require(unitsToTake <= credit(sourceMarket, sourceId, msg.sender), NotReduceOnly());
            try IMidnight(MIDNIGHT)
                .take(fill.offer, fill.ratifierData, unitsToTake, msg.sender, address(this), address(0), "") returns (
                uint256, uint256 resSellerAssets
            ) {
                filledUnits += unitsToTake;
                filledSellerAssets += resSellerAssets;
            } catch {}
        }

        require(filledUnits == targetUnits, OutOfOffers());
        require(filledSellerAssets * WAD >= targetUnits * minSellerPrice, SellerPriceTooLow());

        uint256 referralFeeAssets = filledSellerAssets.mulDivDown(referralFeePct, WAD);
        uint256 filledDestUnits =
            executeBuy(destMarket, destId, filledSellerAssets - referralFeeAssets, destOfferFills, maxContinuousFee);

        require(
            filledDestUnits * WAD >= filledSellerAssets * (WAD + minNetRate * (destMarket.maturity - block.timestamp)),
            NetRateTooLow()
        );

        if (referralFeeAssets > 0) {
            SafeTransferLib.safeTransfer(destMarket.loanToken, referralFeeRecipient, referralFeeAssets);
        }
    }

    /// @dev Withdraws withdrawUnits of msg.sender's credit on sourceMarket at face value, and buys on destMarket across destOfferFills with exactly withdrawUnits - the referral fee of loan assets.
    /// @dev Only what was repaid on sourceMarket can be withdrawn, which is typically the case after its maturity.
    /// @dev withdrawUnits = type(uint256).max targets msg.sender's credit on sourceMarket, capped by what is withdrawable, leaving the rest on sourceMarket.
    /// @dev minNetRate lower-bounds the realized rate of the roll, net of the settlement fee and the referral fee: the units bought on destMarket are at least withdrawUnits * (1 + minNetRate * timeToMaturity).
    /// @dev minNetRate is a WAD-scaled per-second rate, quoted as simple interest over the time to maturity of destMarket. It does not account for the continuous fees.
    /// @dev minNetRate = 0 only requires the referral fee to be lower than the discount at which the units are bought.
    /// @dev The referral fee is withdrawUnits * referralFeePct / WAD.
    /// @dev If msg.sender has debt on destMarket, buying reduces it before increasing the credit.
    /// @dev The destMarket continuous fee must be at most maxContinuousFee when taking offers.
    function midnightTakeRollingBundlesV1RollLendWithWithdraw(
        Market memory sourceMarket,
        Market memory destMarket,
        uint256 withdrawUnits,
        uint256 minNetRate,
        OfferFill[] memory destOfferFills,
        uint256 referralFeePct,
        address referralFeeRecipient,
        uint256 maxContinuousFee,
        uint256 deadline
    ) external {
        require(block.timestamp <= deadline, DeadlinePassed());
        require(block.timestamp <= destMarket.maturity, DestMarketMatured());
        require(referralFeePct < WAD, PctExceeded());
        require(sourceMarket.loanToken == destMarket.loanToken, InconsistentLoanToken());
        // touchMarket to have the correct settlement fees.
        bytes32 destId = IMidnight(MIDNIGHT).touchMarket(destMarket);

        if (withdrawUnits == type(uint256).max) {
            bytes32 sourceId = IdLib.toId(sourceMarket);
            withdrawUnits =
                UtilsLib.min(credit(sourceMarket, sourceId, msg.sender), IMidnight(MIDNIGHT).withdrawable(sourceId));
        }
        IMidnight(MIDNIGHT).withdraw(sourceMarket, withdrawUnits, msg.sender, address(this));

        uint256 referralFeeAssets = withdrawUnits.mulDivDown(referralFeePct, WAD);
        uint256 filledDestUnits =
            executeBuy(destMarket, destId, withdrawUnits - referralFeeAssets, destOfferFills, maxContinuousFee);

        require(
            filledDestUnits * WAD >= withdrawUnits * (WAD + minNetRate * (destMarket.maturity - block.timestamp)),
            NetRateTooLow()
        );

        if (referralFeeAssets > 0) {
            SafeTransferLib.safeTransfer(destMarket.loanToken, referralFeeRecipient, referralFeeAssets);
        }
    }

    /// CALLBACKS ///

    /// @dev Called by Midnight after repayUnits of onBehalf's debt are repaid, before the repayUnits of loan assets are pulled from this contract.
    /// @dev Moves onBehalf's collateral from the source market to the destination market, then sells on the destination market for onBehalf exactly repayUnits + the referral fee.
    /// @dev Only the callback started by the entrypoint is accepted. Otherwise, an address authorized by onBehalf on Midnight could repay with this contract as callback with arbitrary data.
    /// @dev The checks of the entrypoint are thus not repeated here.
    function onRepay(
        bytes32 sourceId,
        Market memory sourceMarket,
        uint256 repayUnits,
        address onBehalf,
        bytes calldata data
    ) external returns (bytes32) {
        require(msg.sender == MIDNIGHT && inRollBorrowWithRepay, UnauthorizedCallback());
        inRollBorrowWithRepay = false;

        BorrowRoll memory roll = abi.decode(data, (BorrowRoll));
        uint256 filledUnits = moveCollateralAndSell(roll, sourceMarket, sourceId, onBehalf, repayUnits);
        require(
            repayUnits * (WAD + roll.maxNetRate * (roll.destMarket.maturity - block.timestamp)) >= filledUnits * WAD,
            NetRateTooHigh()
        );

        TokenLib.forceApproveMax(sourceMarket.loanToken, MIDNIGHT);

        return CALLBACK_SUCCESS;
    }

    /// @dev Called by Blue after the loan assets of midnightTakeRollingBundlesV1RollBorrowWithBuy are sent to this contract, before they are pulled back.
    /// @dev Buys back user's debt on the source market, moves user's collateral to the destination market, then sells there for user exactly what the purchases and the repayment cost + the referral fee.
    /// @dev Blue only calls this callback for the flash loans taken by this contract, so the checks of the entrypoint are not repeated here.
    function onMorphoFlashLoan(uint256, bytes calldata data) external {
        require(msg.sender == BLUE, UnauthorizedCallback());

        (
            address user,
            Market memory sourceMarket,
            uint256 targetUnits,
            bool repayEnabled,
            OfferFill[] memory sourceOfferFills,
            BorrowRoll memory roll
        ) = abi.decode(data, (address, Market, uint256, bool, OfferFill[], BorrowRoll));
        // touchMarket to have the correct settlement fees.
        bytes32 sourceId = IMidnight(MIDNIGHT).touchMarket(sourceMarket);
        TokenLib.forceApproveMax(sourceMarket.loanToken, MIDNIGHT);

        uint256 filledUnits;
        uint256 filledBuyerAssets;
        for (uint256 i; i < sourceOfferFills.length && filledUnits < targetUnits; i++) {
            OfferFill memory fill = sourceOfferFills[i];
            require(!fill.offer.buy, InconsistentSide());
            require(IdLib.toId(fill.offer.market) == sourceId, InconsistentMarket());
            uint256 unitsToTake = min(
                targetUnits - filledUnits,
                fill.units,
                ConsumableUnitsLib.consumableUnits(MIDNIGHT, sourceId, fill.offer),
                fill.offer.reduceOnly ? credit(sourceMarket, sourceId, fill.offer.maker) : type(uint256).max
            );
            require(unitsToTake <= debt(sourceId, user), NotReduceOnly());
            try IMidnight(MIDNIGHT)
                .take(fill.offer, fill.ratifierData, unitsToTake, user, address(0), address(0), "") returns (
                uint256 resBuyerAssets, uint256
            ) {
                filledUnits += unitsToTake;
                filledBuyerAssets += resBuyerAssets;
            } catch {}
        }
        if (repayEnabled) {
            uint256 repayUnits = UtilsLib.min(targetUnits - filledUnits, debt(sourceId, user));
            if (repayUnits > 0) IMidnight(MIDNIGHT).repay(sourceMarket, repayUnits, user, address(0), "");
            filledUnits += repayUnits;
            filledBuyerAssets += repayUnits;
        }

        require(filledUnits == targetUnits, OutOfOffers());

        uint256 filledDestUnits = moveCollateralAndSell(roll, sourceMarket, sourceId, user, filledBuyerAssets);
        require(
            filledBuyerAssets * (WAD + roll.maxNetRate * (roll.destMarket.maturity - block.timestamp))
                >= filledDestUnits * WAD,
            NetRateTooHigh()
        );
    }

    /// INTERNAL FUNCTIONS ///

    /// @dev Moves user's collateral from the source market to the destination market, then sells on the destination market for user exactly targetSellerAssets + the referral fee.
    /// @dev Expects user's debt on the source market to be already reduced, and leaves targetSellerAssets in this contract.
    /// @dev Returns the units sold.
    function moveCollateralAndSell(
        BorrowRoll memory roll,
        Market memory sourceMarket,
        bytes32 sourceId,
        address user,
        uint256 targetSellerAssets
    ) internal returns (uint256) {
        // touchMarket to have the correct settlement fees.
        bytes32 destId = IMidnight(MIDNIGHT).touchMarket(roll.destMarket);

        for (uint256 i; i < roll.collateralRolls.length; i++) {
            CollateralRoll memory collateralRoll = roll.collateralRolls[i];
            address collateralToken = sourceMarket.collateralParams[collateralRoll.sourceCollateralIndex].token;
            require(
                roll.destMarket.collateralParams[collateralRoll.destCollateralIndex].token == collateralToken,
                InconsistentCollateralToken()
            );
            uint256 assets = collateralRoll.assets;
            if (assets == type(uint256).max) {
                assets = IMidnight(MIDNIGHT).collateral(sourceId, user, collateralRoll.sourceCollateralIndex);
            }
            IMidnight(MIDNIGHT)
                .withdrawCollateral(sourceMarket, collateralRoll.sourceCollateralIndex, assets, user, address(this));
            TokenLib.forceApproveMax(collateralToken, MIDNIGHT);
            IMidnight(MIDNIGHT).supplyCollateral(roll.destMarket, collateralRoll.destCollateralIndex, assets, user);
        }

        uint256 referralFeeAssets = targetSellerAssets.mulDivDown(roll.referralFeePct, WAD - roll.referralFeePct);
        uint256 targetFilledSellerAssets = targetSellerAssets + referralFeeAssets;

        uint256 filledUnits;
        uint256 filledSellerAssets;
        for (uint256 i; i < roll.destOfferFills.length && filledSellerAssets < targetFilledSellerAssets; i++) {
            OfferFill memory fill = roll.destOfferFills[i];
            require(fill.offer.buy, InconsistentSide());
            require(IdLib.toId(fill.offer.market) == destId, InconsistentMarket());
            uint256 unitsToTake = min(
                TakeAmountsLib.sellerAssetsToUnits(
                    MIDNIGHT, destId, fill.offer, targetFilledSellerAssets - filledSellerAssets
                ),
                fill.units,
                ConsumableUnitsLib.consumableUnits(MIDNIGHT, destId, fill.offer),
                fill.offer.reduceOnly ? debt(destId, fill.offer.maker) : type(uint256).max,
                TakeAmountsLib.buyerAssetsToUnits(MIDNIGHT, destId, fill.offer, buyerAssetsBound(destId, fill.offer))
            );
            try IMidnight(MIDNIGHT)
                .take(fill.offer, fill.ratifierData, unitsToTake, user, address(this), address(0), "") returns (
                uint256, uint256 resSellerAssets
            ) {
                filledUnits += unitsToTake;
                filledSellerAssets += resSellerAssets;
            } catch {}
        }

        require(filledSellerAssets == targetFilledSellerAssets, OutOfOffers());

        if (referralFeeAssets > 0) {
            SafeTransferLib.safeTransfer(roll.destMarket.loanToken, roll.referralFeeRecipient, referralFeeAssets);
        }

        return filledUnits;
    }

    /// @dev Buys on the destination market for msg.sender with exactly targetFilledBuyerAssets, paid by this contract.
    /// @dev Returns the units bought.
    function executeBuy(
        Market memory destMarket,
        bytes32 destId,
        uint256 targetFilledBuyerAssets,
        OfferFill[] memory destOfferFills,
        uint256 maxContinuousFee
    ) internal returns (uint256) {
        TokenLib.forceApproveMax(destMarket.loanToken, MIDNIGHT);

        uint256 filledUnits;
        uint256 filledBuyerAssets;
        for (uint256 i; i < destOfferFills.length && filledBuyerAssets < targetFilledBuyerAssets; i++) {
            OfferFill memory fill = destOfferFills[i];
            require(!fill.offer.buy, InconsistentSide());
            require(IdLib.toId(fill.offer.market) == destId, InconsistentMarket());
            require(IMidnight(MIDNIGHT).continuousFee(destId) <= maxContinuousFee, ContinuousFeeAboveMax());
            uint256 unitsToTake = min(
                TakeAmountsLib.buyerAssetsToUnits(
                    MIDNIGHT, destId, fill.offer, targetFilledBuyerAssets - filledBuyerAssets
                ),
                fill.units,
                ConsumableUnitsLib.consumableUnits(MIDNIGHT, destId, fill.offer),
                fill.offer.reduceOnly ? credit(destMarket, destId, fill.offer.maker) : type(uint256).max
            );
            try IMidnight(MIDNIGHT)
                .take(fill.offer, fill.ratifierData, unitsToTake, msg.sender, address(0), address(0), "") returns (
                uint256 resBuyerAssets, uint256
            ) {
                filledUnits += unitsToTake;
                filledBuyerAssets += resBuyerAssets;
            } catch {}
        }

        require(filledBuyerAssets == targetFilledBuyerAssets, OutOfOffers());
        return filledUnits;
    }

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
