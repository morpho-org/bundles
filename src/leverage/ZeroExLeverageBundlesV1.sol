// SPDX-License-Identifier: BUSL-1.1
// Copyright (c) 2026 Morpho Association
pragma solidity 0.8.34;

import {IZeroExLeverageBundlesV1} from "./interfaces/IZeroExLeverageBundlesV1.sol";
import {PublicAllocations, IBluePublicAllocator} from "./interfaces/IBluePublicAllocator.sol";
import {IMorpho, Id, MarketParams, Position, Market} from "../../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {
    IMorphoFlashLoanCallback,
    IMorphoRepayCallback,
    IMorphoSupplyCollateralCallback
} from "../../lib/morpho-blue/src/interfaces/IMorphoCallbacks.sol";
import {IOracle} from "../../lib/morpho-blue/src/interfaces/IOracle.sol";
import {MarketParamsLib} from "../../lib/morpho-blue/src/libraries/MarketParamsLib.sol";
import {SharesMathLib} from "../../lib/morpho-blue/src/libraries/SharesMathLib.sol";
import {ORACLE_PRICE_SCALE} from "../../lib/morpho-blue/src/libraries/ConstantsLib.sol";
import {SafeTransferLib} from "../../lib/midnight/src/libraries/SafeTransferLib.sol";
import {UtilsLib} from "../../lib/midnight/src/libraries/UtilsLib.sol";
import {WAD} from "../../lib/midnight/src/libraries/ConstantsLib.sol";
import {IERC20} from "../../lib/vault-v2/src/interfaces/IERC20.sol";
import {TokenLib} from "../libraries/TokenLib.sol";
import {IWNative} from "../libraries/interfaces/IWNative.sol";

/// @dev Leverage bundle for Morpho Blue that swaps through 0x AllowanceHolder, using Blue's callbacks instead of flash loans (a flash loan is only taken to pay the public allocator's penalties when loanAssets doesn't cover them).
/// @dev Inherits the token safety requirements of Morpho Blue (see IMorpho.sol).
/// @dev Unusable with tokens that revert on such a sequence: approve(..., 0); approve(..., type(uint256).max).
/// @dev Markets with the same collateral token and loan token are not supported.
/// @dev This contract is not meant to hold token balances between transactions: there is no guarantee about how such balances are used.
/// @dev swapData is forwarded as-is to the AllowanceHolder. As slippage protection, every entrypoint reverts if the swap spends more than its input cap or receives less than its output floor.
/// @dev The quote type is not enforced. swapData is expected to encode either a 0x SELL quote with sellAmount set to the input cap and minBuyAmount set to the output floor, or a 0x BUY quote with buyAmount set to the output floor and maxSellAmount set to the input cap.
/// @dev Users should not rely on the surplus for health checks on Blue. In particular, health checks are performed before the surplus of the swap is used, so a Lever or Delever call can revert even if the position would be healthy once the surplus has repaid debt or been supplied as collateral. Consider tighter slippage bounds to mitigate this error case.
/// @dev ALLOWANCE_HOLDER is hardcoded to the address of 0x AllowanceHolder on the chains supporting the Cancun hardfork; this contract must not be deployed on a chain where AllowanceHolder is at another address.
/// @dev Because the swap can make arbitrary calls, all entrypoints remain locked throughout the transaction once this contract is called.
contract ZeroExLeverageBundlesV1 is
    IZeroExLeverageBundlesV1,
    IMorphoSupplyCollateralCallback,
    IMorphoRepayCallback,
    IMorphoFlashLoanCallback
{
    using MarketParamsLib for MarketParams;
    using SharesMathLib for uint256;
    using UtilsLib for uint256;

    address public constant ALLOWANCE_HOLDER = 0x0000000000001fF3684f28c67538d4D072C22734;

    address public immutable BLUE;
    address public immutable PUBLIC_ALLOCATOR;

    address internal transient initiator;

    constructor(address _blue, address _publicAllocator) {
        BLUE = _blue;
        PUBLIC_ALLOCATOR = _publicAllocator;
    }

    /// ENTRYPOINTS ///

    /// @dev Pulls collateralAssets and loanAssets from msg.sender, executes the public reallocations and supplies collateralAssets + minCollateralToBuy for msg.sender; in Blue's callback, borrows at most maxBorrowAssets and buys at least minCollateralToBuy through 0x.
    /// @dev The quote type is not enforced: loanAssets + maxBorrowAssets - penaltyAssets and minCollateralToBuy are expected to be the quote's input cap and output floor.
    /// @dev To buy a chosen amount of collateral, swapData is expected to be a 0x BUY quote with buyAmount = minCollateralToBuy and maxSellAmount = loanAssets + maxBorrowAssets - penaltyAssets.
    /// @dev To sell a chosen amount of loan assets, swapData is expected to be a 0x SELL quote with sellAmount = loanAssets + maxBorrowAssets - penaltyAssets and minBuyAmount = minCollateralToBuy.
    /// @dev As slippage protection, the call reverts if the swap would spend more than loanAssets + maxBorrowAssets - penaltyAssets or buy less than minCollateralToBuy.
    /// @dev penaltyAssets must be the aggregate penalty of the reallocations, so that it can be verified from the calldata.
    /// @dev penaltyAssets is paid to the public allocator upfront from loanAssets. If penaltyAssets > loanAssets, the difference is flash loaned and repaid from maxBorrowAssets.
    /// @dev reallocations must be empty when maxBorrowAssets is zero.
    /// @dev All public reallocations execute unconditionally.
    /// @dev The surplus of loan assets repays msg.sender's debt and the rest is sent to msg.sender; the collateral bought above minCollateralToBuy is supplied for msg.sender.
    /// @dev With maxBorrowAssets > 0, the msg.sender must be healthy on Blue with maxBorrowAssets borrowed and collateralAssets + minCollateralToBuy supplied, or else Blue reverts: the health check is performed before the surplus repays debt or is supplied as collateral.
    /// @dev The msg.sender must have approved this contract for collateralAssets and loanAssets, and authorized it on Blue when maxBorrowAssets > 0.
    /// @dev When msg.value is non-zero, it is wrapped using wrappedNative and transferred to msg.sender before the regular ERC20 pulls.
    /// @dev Native tokens may be combined with an existing wrappedNative balance and are not required to match any individual transfer amount.
    /// @dev wrappedNative must behave like WETH9.
    /// @dev maxLtv caps msg.sender's resulting LTV; type(uint256).max disables it.
    function zeroExLeverageBundlesV1Lever(
        MarketParams memory marketParams,
        uint256 collateralAssets,
        uint256 loanAssets,
        uint256 minCollateralToBuy,
        uint256 maxBorrowAssets,
        bytes calldata swapData,
        uint256 maxLtv,
        PublicAllocations[] calldata reallocations,
        uint256 penaltyAssets,
        uint256 deadline,
        address wrappedNative
    ) external payable {
        require(initiator == address(0), Reentrancy());
        initiator = msg.sender;

        require(block.timestamp <= deadline, DeadlinePassed());
        require(minCollateralToBuy != 0, ZeroMinCollateralToBuy());
        require(maxBorrowAssets > 0 || reallocations.length == 0, InconsistentBorrowInput());
        require(penaltyAssets == totalPenaltyAssets(reallocations), InconsistentPenaltyAssets());
        if (msg.value > 0) {
            // forge-lint: disable-next-item(arbitrary-send-eth) wrappedNative is chosen by msg.sender, who also receives the wrapped tokens.
            IWNative(wrappedNative).deposit{value: msg.value}();
            SafeTransferLib.safeTransfer(wrappedNative, msg.sender, msg.value);
        }

        if (collateralAssets > 0) {
            SafeTransferLib.safeTransferFrom(marketParams.collateralToken, msg.sender, address(this), collateralAssets);
        }
        if (loanAssets > 0) {
            SafeTransferLib.safeTransferFrom(marketParams.loanToken, msg.sender, address(this), loanAssets);
        }

        bytes memory leverData = abi.encode(
            marketParams, minCollateralToBuy, maxBorrowAssets, loanAssets + maxBorrowAssets - penaltyAssets, swapData
        );

        if (penaltyAssets > loanAssets) {
            bytes memory flashLoanData =
                abi.encode(marketParams, collateralAssets + minCollateralToBuy, reallocations, leverData);
            TokenLib.forceApproveMax(marketParams.loanToken, BLUE);
            // forge-lint: disable-next-item(reentrancy-no-eth) The entrypoint lock remains active through the callback.
            IMorpho(BLUE).flashLoan(marketParams.loanToken, penaltyAssets - loanAssets, flashLoanData);
        } else {
            executePublicAllocations(marketParams.loanToken, reallocations);
            TokenLib.forceApproveMax(marketParams.collateralToken, BLUE);
            // forge-lint: disable-next-item(reentrancy-no-eth) The entrypoint lock remains active through the callback.
            IMorpho(BLUE).supplyCollateral(marketParams, collateralAssets + minCollateralToBuy, msg.sender, leverData);
        }
        requireMaxLtv(marketParams, msg.sender, maxLtv);
    }

    /// @dev Repays minRepayAssets of msg.sender's debt; in Blue's callback, withdraws maxCollateralToSell and sells at most that amount through 0x for at least minRepayAssets.
    /// @dev The quote type is not enforced: maxCollateralToSell and minRepayAssets are expected to be the quote's input cap and output floor.
    /// @dev To sell a chosen amount of collateral, swapData is expected to be a 0x SELL quote with sellAmount = maxCollateralToSell and minBuyAmount = minRepayAssets.
    /// @dev To buy a chosen amount of loan assets, swapData is expected to be a 0x BUY quote with buyAmount = minRepayAssets and maxSellAmount = maxCollateralToSell.
    /// @dev As slippage protection, the call reverts if the swap would spend more than maxCollateralToSell or returns less than minRepayAssets.
    /// @dev minRepayAssets must be non-zero and must not exceed msg.sender's debt, or else Blue reverts.
    /// @dev The debt is repaid by assets: to repay all the debt or sell all the collateral, use Close.
    /// @dev Unsold collateral is supplied back; the loan assets received above minRepayAssets repay the remaining debt, and the rest is sent to msg.sender.
    /// @dev The msg.sender must be healthy on Blue with minRepayAssets repaid and maxCollateralToSell withdrawn, or else Blue reverts: the health check is performed before the surplus repays debt or is supplied as collateral.
    /// @dev The msg.sender must have authorized this contract on Blue.
    /// @dev maxLtv caps msg.sender's resulting LTV; type(uint256).max disables it.
    function zeroExLeverageBundlesV1Delever(
        MarketParams memory marketParams,
        uint256 maxCollateralToSell,
        uint256 minRepayAssets,
        bytes calldata swapData,
        uint256 maxLtv,
        uint256 deadline
    ) external {
        require(initiator == address(0), Reentrancy());
        initiator = msg.sender;

        require(block.timestamp <= deadline, DeadlinePassed());
        TokenLib.forceApproveMax(marketParams.loanToken, BLUE);

        bytes memory deleverData = abi.encode(marketParams, maxCollateralToSell, swapData);
        bytes memory repayData = abi.encode(this.zeroExLeverageBundlesV1Delever.selector, deleverData);
        // forge-lint: disable-next-item(reentrancy-no-eth) The entrypoint lock remains active through the callback.
        IMorpho(BLUE).repay(marketParams, minRepayAssets, 0, msg.sender, repayData);
        requireMaxLtv(marketParams, msg.sender, maxLtv);
    }

    /// @dev Repays all of msg.sender's borrow shares; in Blue's callback, withdraws all collateral and swaps at most maxCollateralIn of it through 0x for at least minLoanOut.
    /// @dev The quote type is not enforced: maxCollateralIn and minLoanOut are expected to be the quote's input cap and output floor.
    /// @dev To keep the collateral left after the repay, swapData is expected to be a 0x BUY quote with buyAmount = minLoanOut, and maxSellAmount = maxCollateralIn.
    /// @dev To exit fully into loan assets, swapData is expected to be a 0x SELL quote with sellAmount = maxCollateralIn = msg.sender's collateral and minBuyAmount = minLoanOut.
    /// @dev As slippage protection, the call reverts if the swap would spend more than maxCollateralIn or returns less than minLoanOut.
    /// @dev Use the debt plus a buffer for the interest accrued until execution as minLoanOut, to avoid the repayment reverting on Blue.
    /// @dev The unsold collateral and the loan assets received above the debt are sent to msg.sender.
    /// @dev Without debt, nothing is repaid: all collateral is still withdrawn and swapped as above, and all the loan assets received are sent to msg.sender.
    /// @dev The msg.sender must have authorized this contract on Blue.
    function zeroExLeverageBundlesV1Close(
        MarketParams memory marketParams,
        uint256 maxCollateralIn,
        uint256 minLoanOut,
        bytes calldata swapData,
        uint256 deadline
    ) external {
        require(initiator == address(0), Reentrancy());
        initiator = msg.sender;

        require(block.timestamp <= deadline, DeadlinePassed());

        Position memory position = IMorpho(BLUE).position(marketParams.id(), msg.sender);
        if (position.borrowShares > 0) {
            bytes memory closeData =
                abi.encode(marketParams, position.collateral, maxCollateralIn, minLoanOut, swapData);
            TokenLib.forceApproveMax(marketParams.loanToken, BLUE);
            bytes memory repayData = abi.encode(this.zeroExLeverageBundlesV1Close.selector, closeData);
            // forge-lint: disable-next-item(reentrancy-no-eth) The entrypoint lock remains active through the callback.
            IMorpho(BLUE).repay(marketParams, 0, position.borrowShares, msg.sender, repayData);
        } else {
            executeClose(0, marketParams, position.collateral, maxCollateralIn, minLoanOut, swapData);
        }
    }

    /// CALLBACKS ///

    function onMorphoSupplyCollateral(uint256, bytes calldata leverData) external {
        require(msg.sender == BLUE, UnauthorizedCallback());

        (
            MarketParams memory marketParams,
            uint256 minCollateralToBuy,
            uint256 maxBorrowAssets,
            uint256 maxSwapIn,
            bytes memory swapData
        ) = abi.decode(leverData, (MarketParams, uint256, uint256, uint256, bytes));
        executeLever(marketParams, minCollateralToBuy, maxBorrowAssets, maxSwapIn, swapData);
    }

    function onMorphoRepay(uint256 assets, bytes calldata repayData) external {
        require(msg.sender == BLUE, UnauthorizedCallback());

        (bytes4 selector, bytes memory operationData) = abi.decode(repayData, (bytes4, bytes));
        if (selector == this.zeroExLeverageBundlesV1Delever.selector) {
            (MarketParams memory marketParams, uint256 maxCollateralToSell, bytes memory swapData) =
                abi.decode(operationData, (MarketParams, uint256, bytes));
            executeDelever(assets, marketParams, maxCollateralToSell, swapData);
        } else if (selector == this.zeroExLeverageBundlesV1Close.selector) {
            (
                MarketParams memory marketParams,
                uint256 collateral,
                uint256 maxCollateralIn,
                uint256 minLoanOut,
                bytes memory swapData
            ) = abi.decode(operationData, (MarketParams, uint256, uint256, uint256, bytes));
            executeClose(assets, marketParams, collateral, maxCollateralIn, minLoanOut, swapData);
        } else {
            revert UnauthorizedCallback();
        }
    }

    function onMorphoFlashLoan(uint256, bytes calldata flashLoanData) external {
        require(msg.sender == BLUE, UnauthorizedCallback());

        (
            MarketParams memory marketParams,
            uint256 supplyAssets,
            PublicAllocations[] memory reallocations,
            bytes memory leverData
        ) = abi.decode(flashLoanData, (MarketParams, uint256, PublicAllocations[], bytes));

        executePublicAllocations(marketParams.loanToken, reallocations);
        TokenLib.forceApproveMax(marketParams.collateralToken, BLUE);
        IMorpho(BLUE).supplyCollateral(marketParams, supplyAssets, initiator, leverData);
    }

    /// INTERNAL ///

    /// @dev maxSwapIn is loanAssets + maxBorrowAssets - penaltyAssets.
    /// @dev The flash-loaned amount, if any, is repaid by leaving unspent borrowed assets in this contract.
    function executeLever(
        MarketParams memory marketParams,
        uint256 minCollateralToBuy,
        uint256 maxBorrowAssets,
        uint256 maxSwapIn,
        bytes memory swapData
    ) internal {
        if (maxBorrowAssets > 0) {
            IMorpho(BLUE).borrow(marketParams, maxBorrowAssets, 0, initiator, address(this));
        }
        (uint256 spent, uint256 received) =
            swap(marketParams.loanToken, marketParams.collateralToken, maxSwapIn, minCollateralToBuy, swapData);

        repaySurplus(marketParams, maxSwapIn - spent);
        if (received > minCollateralToBuy) {
            TokenLib.forceApproveMax(marketParams.collateralToken, BLUE);
            IMorpho(BLUE).supplyCollateral(marketParams, received - minCollateralToBuy, initiator, "");
        }
    }

    /// @dev All touched markets' loan token must be loanToken, such that all penalties are paid in that same token.
    function executePublicAllocations(address loanToken, PublicAllocations[] memory reallocations) internal {
        if (reallocations.length > 0) {
            TokenLib.forceApproveMax(loanToken, PUBLIC_ALLOCATOR);

            for (uint256 i; i < reallocations.length; i++) {
                PublicAllocations memory reallocation = reallocations[i];
                require(reallocation.marketParams.loanToken == loanToken, InconsistentTokens());

                if (reallocation.fromIdle) {
                    // forge-lint: disable-next-item(reentrancy-no-eth) The entrypoint lock remains active.
                    IBluePublicAllocator(PUBLIC_ALLOCATOR)
                        .allocateFromIdle(
                            reallocation.vault,
                            reallocation.adapter,
                            reallocation.marketParams,
                            reallocation.assets,
                            reallocation.penalty
                        );
                } else {
                    // forge-lint: disable-next-item(reentrancy-no-eth) The entrypoint lock remains active.
                    IBluePublicAllocator(PUBLIC_ALLOCATOR)
                        .reallocate(
                            reallocation.vault,
                            reallocation.sourceAdapter,
                            reallocation.sourceMarketParams,
                            reallocation.adapter,
                            reallocation.marketParams,
                            reallocation.assets,
                            reallocation.penalty
                        );
                }
            }
        }
    }

    function totalPenaltyAssets(PublicAllocations[] calldata reallocations) internal pure returns (uint256) {
        uint256 penaltyAssets;
        for (uint256 i; i < reallocations.length; i++) {
            penaltyAssets += uint256(reallocations[i].assets).mulDivUp(reallocations[i].penalty, WAD);
        }
        return penaltyAssets;
    }

    function executeDelever(
        uint256 assets,
        MarketParams memory marketParams,
        uint256 maxCollateralToSell,
        bytes memory swapData
    ) internal {
        IMorpho(BLUE).withdrawCollateral(marketParams, maxCollateralToSell, initiator, address(this));
        (uint256 spent, uint256 received) =
            swap(marketParams.collateralToken, marketParams.loanToken, maxCollateralToSell, assets, swapData);

        if (maxCollateralToSell > spent) {
            TokenLib.forceApproveMax(marketParams.collateralToken, BLUE);
            IMorpho(BLUE).supplyCollateral(marketParams, maxCollateralToSell - spent, initiator, "");
        }
        repaySurplus(marketParams, received - assets);
    }

    /// @dev Repays initiator's debt with the surplus of loan assets, and sends what is left above the debt to initiator.
    /// @dev Accrues interest when needed.
    function repaySurplus(MarketParams memory marketParams, uint256 surplus) internal {
        if (surplus > 0) {
            Id id = marketParams.id();
            uint256 borrowShares = IMorpho(BLUE).position(id, initiator).borrowShares;
            Market memory market = IMorpho(BLUE).market(id);
            if (market.lastUpdate != block.timestamp) {
                IMorpho(BLUE).accrueInterest(marketParams);
                market = IMorpho(BLUE).market(id);
            }
            uint256 debt = borrowShares.toAssetsUp(market.totalBorrowAssets, market.totalBorrowShares);

            if (surplus < debt) {
                TokenLib.forceApproveMax(marketParams.loanToken, BLUE);
                IMorpho(BLUE).repay(marketParams, surplus, 0, initiator, "");
            } else {
                if (borrowShares > 0) {
                    TokenLib.forceApproveMax(marketParams.loanToken, BLUE);
                    IMorpho(BLUE).repay(marketParams, 0, borrowShares, initiator, "");
                }
                SafeTransferLib.safeTransfer(marketParams.loanToken, initiator, surplus - debt);
            }
        }
    }

    function executeClose(
        uint256 assets,
        MarketParams memory marketParams,
        uint256 collateral,
        uint256 maxCollateralIn,
        uint256 minLoanOut,
        bytes memory swapData
    ) internal {
        // forge-lint: disable-next-line(reentrancy-no-eth) The helper is only called from locked entrypoints.
        IMorpho(BLUE).withdrawCollateral(marketParams, collateral, initiator, address(this));
        (uint256 spent, uint256 received) =
            swap(marketParams.collateralToken, marketParams.loanToken, maxCollateralIn, minLoanOut, swapData);

        if (collateral > spent) {
            SafeTransferLib.safeTransfer(marketParams.collateralToken, initiator, collateral - spent);
        }
        if (received > assets) {
            SafeTransferLib.safeTransfer(marketParams.loanToken, initiator, received - assets);
        }
    }

    /// @dev Reverts unless sender's LTV is at or below maxLtv; type(uint256).max disables the check (and notably skips the oracle call).
    /// @dev Accrues interest when needed, then mirrors Blue's health check against maxLtv.
    function requireMaxLtv(MarketParams memory marketParams, address sender, uint256 maxLtv) internal {
        if (maxLtv != type(uint256).max) {
            Id id = marketParams.id();
            Position memory position = IMorpho(BLUE).position(id, sender);
            if (position.borrowShares != 0) {
                Market memory market = IMorpho(BLUE).market(id);
                if (market.lastUpdate != block.timestamp) {
                    // forge-lint: disable-next-line(reentrancy-no-eth) The helper is only called from locked entrypoints.
                    IMorpho(BLUE).accrueInterest(marketParams);
                    market = IMorpho(BLUE).market(id);
                }
                uint256 borrowed =
                    uint256(position.borrowShares).toAssetsUp(market.totalBorrowAssets, market.totalBorrowShares);
                uint256 price = IOracle(marketParams.oracle).price();
                uint256 maxBorrow =
                    uint256(position.collateral).mulDivDown(price, ORACLE_PRICE_SCALE).mulDivDown(maxLtv, WAD);
                require(borrowed <= maxBorrow, LtvExceeded());
            }
        }
    }

    /// @dev Approves AllowanceHolder for at most maxIn, and checks the balance deltas against maxIn and minOut.
    function swap(address tokenIn, address tokenOut, uint256 maxIn, uint256 minOut, bytes memory swapData)
        internal
        returns (uint256 spent, uint256 received)
    {
        uint256 inBefore = IERC20(tokenIn).balanceOf(address(this));
        uint256 outBefore = IERC20(tokenOut).balanceOf(address(this));

        TokenLib.safeApprove(tokenIn, ALLOWANCE_HOLDER, maxIn);
        // forge-lint: disable-next-line(reentrancy-no-eth) The helper is only called from locked entrypoints.
        (bool success, bytes memory returnData) = ALLOWANCE_HOLDER.call(swapData);
        if (!success) {
            assembly ("memory-safe") {
                revert(add(returnData, 0x20), mload(returnData))
            }
        }
        TokenLib.safeApprove(tokenIn, ALLOWANCE_HOLDER, 0);

        uint256 inAfter = IERC20(tokenIn).balanceOf(address(this));
        spent = inBefore.zeroFloorSub(inAfter);
        require(spent <= maxIn, ExcessiveInput());

        uint256 outAfter = IERC20(tokenOut).balanceOf(address(this));
        received = outAfter - outBefore;
        require(received >= minOut, InsufficientOutput());
    }
}
