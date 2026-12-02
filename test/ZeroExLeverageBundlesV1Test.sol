// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {LeverageTest} from "./helpers/LeverageTest.sol";
import {ITestToken} from "./helpers/TokenTest.sol";
import {MarketParams, Market, Position} from "../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {MarketParamsLib} from "../lib/morpho-blue/src/libraries/MarketParamsLib.sol";
import {SharesMathLib} from "../lib/morpho-blue/src/libraries/SharesMathLib.sol";
import {IAllowanceHolder} from "./helpers/IAllowanceHolder.sol";
import {ISettlerTakerSubmitted} from "./helpers/ISettlerTakerSubmitted.sol";
import {IZeroExLeverageBundlesV1} from "../src/leverage/interfaces/IZeroExLeverageBundlesV1.sol";
import {ZeroExLeverageBundlesV1} from "../src/leverage/ZeroExLeverageBundlesV1.sol";
import {AllowanceHolderMock} from "./helpers/AllowanceHolderMock.sol";
import {SettlerMock} from "./helpers/SettlerMock.sol";
import {PublicAllocatorMock} from "./helpers/PublicAllocatorMock.sol";
import {PublicAllocations} from "../src/leverage/interfaces/IBluePublicAllocator.sol";
import {IMorphoBase} from "../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {ErrorsLib as BlueErrorsLib} from "../lib/morpho-blue/src/libraries/ErrorsLib.sol";
import {WETHMock} from "./helpers/WETHMock.sol";

contract ZeroExLeverageBundlesV1Test is LeverageTest {
    using MarketParamsLib for MarketParams;
    using SharesMathLib for uint256;

    struct TokenAmount {
        address token;
        uint256 amount;
    }

    struct Permit {
        TokenAmount permitted;
        uint256 nonce;
        uint256 deadline;
    }

    bytes4 internal constant TRANSFER_FROM_SELECTOR =
        bytes4(keccak256("TRANSFER_FROM(address,((address,uint256),uint256,uint256),bytes)"));

    AllowanceHolderMock internal allowanceHolder;
    SettlerMock internal settler;
    ZeroExLeverageBundlesV1 internal bundle;

    uint256 internal constant LLTV_LIQUID = 0.9e18;
    uint64 internal constant PENALTY = 0.01e18;

    PublicAllocatorMock internal publicAllocator;
    address internal vault;
    /// @dev Another market of the same loan token, used as the deallocation source of the reallocations.
    MarketParams internal liquidMarketParams;

    function setUp() public {
        setUpLeverageMarket();
        allowanceHolder = AllowanceHolderMock(0x0000000000001fF3684f28c67538d4D072C22734);
        vm.etch(address(allowanceHolder), address(new AllowanceHolderMock()).code);
        settler = new SettlerMock(allowanceHolder);
        publicAllocator = new PublicAllocatorMock(morpho);
        vault = makeAddr("vault");
        bundle = new ZeroExLeverageBundlesV1(address(morpho), address(publicAllocator));
        assertEq(bundle.PUBLIC_ALLOCATOR(), address(publicAllocator));
    }

    function testLeverExactOutput() public {
        uint256 collateralAssets = 10e18;
        uint256 minReceived = 10e18;
        uint256 maxSpent = 12e18;
        fundUser(address(bundle), collateralAssets);
        bytes memory swapData = buildSwapData(address(loanToken), address(collateralToken), maxSpent, minReceived);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            collateralAssets,
            0,
            maxSpent,
            minReceived,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(0)
        );

        Position memory position = morpho.position(marketParams.id(), user);
        assertEq(position.collateral, collateralAssets + minReceived);
        assertEq(_debt(position, morpho.market(marketParams.id())), minReceived);
        assertNoResiduals();
    }

    function testLeverInfersBorrowAssetsFromMaxSpent() public {
        uint256 collateralAssets = 5e18;
        uint256 minReceived = 10e18;
        uint256 maxSpent = 10e18;
        fundUser(address(bundle), collateralAssets);
        bytes memory swapData = buildSwapData(address(loanToken), address(collateralToken), maxSpent, minReceived);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            collateralAssets,
            0,
            maxSpent,
            minReceived,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(0)
        );

        Position memory position = morpho.position(marketParams.id(), user);
        assertEq(position.collateral, collateralAssets + minReceived);
        assertEq(_debt(position, morpho.market(marketParams.id())), minReceived);
        assertNoResiduals();
    }

    function testLeverRejectsExcessiveLoanAssets() public {
        uint256 loanAssets = 2e18;
        fundUserWithLoanAssets(loanAssets);

        vm.expectRevert(IZeroExLeverageBundlesV1.ExcessiveLoanAssets.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            0,
            loanAssets,
            loanAssets - 1,
            1,
            "",
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(0)
        );
        assertNoResiduals();
    }

    function testOutputSentElsewhereReverts() public {
        uint256 collateralAssets = 10e18;
        uint256 minReceived = 10e18;
        uint256 maxSpent = 12e18;
        fundUser(address(bundle), collateralAssets);
        settler.setExactOutput(true);
        bytes memory swapData =
            _buildSwapDataTo(address(loanToken), address(collateralToken), maxSpent, minReceived, address(0xbeef));

        vm.expectRevert(IZeroExLeverageBundlesV1.InsufficientOutput.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            collateralAssets,
            0,
            maxSpent,
            minReceived,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(0)
        );
        assertNoResiduals();
    }

    function testLeverRejectsZeroMinReceived() public {
        vm.expectRevert(IZeroExLeverageBundlesV1.ZeroMinReceived.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams, 0, 0, 1e18, 0, "", type(uint256).max, noReallocations(), 0, block.timestamp, address(0)
        );
        assertNoResiduals();
    }

    function testLeverEnforcesMaxLtv() public {
        uint256 collateralAssets = 10e18;
        uint256 minReceived = 10e18;
        fundUser(address(bundle), collateralAssets);
        bytes memory swapData = buildSwapData(address(loanToken), address(collateralToken), 12e18, minReceived);

        vm.expectRevert(IZeroExLeverageBundlesV1.LtvExceeded.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            collateralAssets,
            0,
            12e18,
            minReceived,
            swapData,
            0.49e18,
            noReallocations(),
            0,
            block.timestamp,
            address(0)
        );
        assertNoResiduals();

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            collateralAssets,
            0,
            12e18,
            minReceived,
            swapData,
            0.51e18,
            noReallocations(),
            0,
            block.timestamp,
            address(0)
        );
        assertNoResiduals();
    }

    function testLeverFromLoanAssetsExactOutput() public {
        uint256 loanAssets = 10e18;
        uint256 minReceived = 20e18;
        uint256 borrowAssets = 12e18;
        fundUserWithLoanAssets(loanAssets);
        bytes memory swapData =
            buildSwapData(address(loanToken), address(collateralToken), loanAssets + borrowAssets, minReceived);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            0,
            loanAssets,
            loanAssets + borrowAssets,
            minReceived,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(0)
        );

        Position memory position = morpho.position(marketParams.id(), user);
        assertEq(position.collateral, minReceived);
        assertEq(_debt(position, morpho.market(marketParams.id())), minReceived - loanAssets);
        assertEq(loanToken.balanceOf(user), 0);
        assertNoResiduals();
    }

    function testLeverWithoutBorrow() public {
        uint256 collateralAssets = 5e18;
        uint256 loanAssets = 12e18;
        uint256 minReceived = 10e18;
        fundUser(address(bundle), collateralAssets);
        fundUserWithLoanAssets(loanAssets);
        bytes memory swapData = buildSwapData(address(loanToken), address(collateralToken), loanAssets, minReceived);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            collateralAssets,
            loanAssets,
            loanAssets,
            minReceived,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(0)
        );

        Position memory position = morpho.position(marketParams.id(), user);
        assertEq(position.collateral, collateralAssets + minReceived);
        assertEq(position.borrowShares, 0);
        assertEq(loanToken.balanceOf(user), loanAssets - minReceived);
        assertNoResiduals();
    }

    function testLeverWithoutBorrowRepaysAccruedDebt() public {
        // Another borrower brings utilization up, so that interest accrues on the user's first position.
        address whale = makeAddr("whale");
        deal(address(collateralToken), whale, 1e32);
        vm.startPrank(whale);
        safeApprove(collateralToken, address(morpho), 1e32);
        morpho.supplyCollateral(marketParams, 1e32, whale, "");
        morpho.borrow(marketParams, 0.5e32, 0, whale, whale);
        vm.stopPrank();

        openPosition();
        vm.warp(vm.getBlockTimestamp() + 30 days);

        uint256 loanAssets = 15e18;
        uint256 minReceived = 1e18;
        fundUserWithLoanAssets(loanAssets);
        bytes memory swapData = buildSwapData(address(loanToken), address(collateralToken), loanAssets, minReceived);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            0,
            loanAssets,
            loanAssets,
            minReceived,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            vm.getBlockTimestamp(),
            address(0)
        );

        Position memory position = morpho.position(marketParams.id(), user);
        assertEq(position.borrowShares, 0);
        assertEq(position.collateral, 21e18);
        // The debt of 10e18 has accrued interest, and what is left of the 14e18 unspent is sent to the user.
        assertGt(loanToken.balanceOf(user), 3e18);
        assertLt(loanToken.balanceOf(user), 4e18);
        assertNoResiduals();
    }

    function testLeverFromBothAssets() public {
        uint256 collateralAssets = 5e18;
        uint256 loanAssets = 5e18;
        uint256 minReceived = 15e18;
        uint256 borrowAssets = 12e18;
        fundUser(address(bundle), collateralAssets);
        fundUserWithLoanAssets(loanAssets);
        bytes memory swapData =
            buildSwapData(address(loanToken), address(collateralToken), loanAssets + borrowAssets, minReceived);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            collateralAssets,
            loanAssets,
            loanAssets + borrowAssets,
            minReceived,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(0)
        );

        Position memory position = morpho.position(marketParams.id(), user);
        assertEq(position.collateral, collateralAssets + minReceived);
        assertEq(_debt(position, morpho.market(marketParams.id())), minReceived - loanAssets);
        assertNoResiduals();
    }

    function testLeverExactInput() public {
        uint256 collateralAssets = 10e18;
        uint256 minReceived = 10e18;
        uint256 maxSpent = 10e18;
        fundUser(address(bundle), collateralAssets);
        settler.setRate(11, 10);
        bytes memory swapData =
            buildExactInSwapData(address(loanToken), address(collateralToken), maxSpent, minReceived);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            collateralAssets,
            0,
            maxSpent,
            minReceived,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(0)
        );

        Position memory position = morpho.position(marketParams.id(), user);
        assertEq(position.collateral, collateralAssets + 11e18);
        assertEq(_debt(position, morpho.market(marketParams.id())), maxSpent);
        assertNoResiduals();
    }

    function testLeverSurplusAboveDebtIsSentToUser() public {
        uint256 loanAssets = 10e18;
        uint256 minReceived = 5e18;
        uint256 borrowAssets = 1e18;
        fundUserWithLoanAssets(loanAssets);
        bytes memory swapData =
            buildSwapData(address(loanToken), address(collateralToken), loanAssets + borrowAssets, minReceived);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            0,
            loanAssets,
            loanAssets + borrowAssets,
            minReceived,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(0)
        );

        Position memory position = morpho.position(marketParams.id(), user);
        assertEq(position.collateral, minReceived);
        assertEq(position.borrowShares, 0);
        assertEq(loanToken.balanceOf(user), loanAssets - minReceived);
        assertNoResiduals();
    }

    function testDeleverSellsCollateral() public {
        uint256 debtBefore = openPosition();
        Position memory beforePosition = morpho.position(marketParams.id(), user);
        uint256 maxCollateralToSell = 6e18;
        uint256 minRepayAssets = debtBefore / 2;
        bytes memory swapData =
            buildExactInSwapData(address(collateralToken), address(loanToken), maxCollateralToSell, minRepayAssets);
        uint256 loanBalanceBefore = loanToken.balanceOf(user);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Delever(
            marketParams, maxCollateralToSell, minRepayAssets, swapData, type(uint256).max, block.timestamp
        );

        Position memory afterPosition = morpho.position(marketParams.id(), user);
        uint256 debtAfter = _debt(afterPosition, morpho.market(marketParams.id()));
        assertGe(debtBefore - debtAfter, minRepayAssets);
        assertEq(beforePosition.collateral - afterPosition.collateral, maxCollateralToSell);
        assertEq(loanToken.balanceOf(user), loanBalanceBefore);
        assertNoResiduals();
    }

    function testDeleverExactOutput() public {
        uint256 debtBefore = openPosition();
        Position memory beforePosition = morpho.position(marketParams.id(), user);
        uint256 maxCollateralToSell = 6e18;
        uint256 minRepayAssets = 5e18;
        bytes memory swapData =
            buildSwapData(address(collateralToken), address(loanToken), maxCollateralToSell, minRepayAssets);
        uint256 loanBalanceBefore = loanToken.balanceOf(user);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Delever(
            marketParams, maxCollateralToSell, minRepayAssets, swapData, type(uint256).max, block.timestamp
        );

        Position memory afterPosition = morpho.position(marketParams.id(), user);
        uint256 debtAfter = _debt(afterPosition, morpho.market(marketParams.id()));
        assertEq(debtBefore - debtAfter, minRepayAssets);
        assertEq(beforePosition.collateral - afterPosition.collateral, minRepayAssets);
        assertEq(loanToken.balanceOf(user), loanBalanceBefore);
        assertNoResiduals();
    }

    function testDeleverRequiresMinRepayAssets() public {
        uint256 debt = openPosition();
        uint256 maxCollateralToSell = 6e18;
        uint256 minRepayAssets = debt / 2;
        settler.setRate(minRepayAssets - 1, maxCollateralToSell);
        bytes memory swapData =
            buildExactInSwapData(address(collateralToken), address(loanToken), maxCollateralToSell, 1);

        vm.expectRevert(IZeroExLeverageBundlesV1.InsufficientOutput.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Delever(
            marketParams, maxCollateralToSell, minRepayAssets, swapData, type(uint256).max, block.timestamp
        );
        assertNoResiduals();
    }

    function testDeleverSurplusRepaysDebtThenReturnsWalletRemainder() public {
        uint256 debtBefore = openPosition();
        uint256 minRepayAssets = debtBefore / 2;
        uint256 remainingDebt = debtBefore - minRepayAssets;
        uint256 surplus = remainingDebt + 2e18;
        uint256 maxCollateralToSell = minRepayAssets + surplus;
        bytes memory swapData =
            buildExactInSwapData(address(collateralToken), address(loanToken), maxCollateralToSell, minRepayAssets);
        uint256 loanBalanceBefore = loanToken.balanceOf(user);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Delever(
            marketParams, maxCollateralToSell, minRepayAssets, swapData, type(uint256).max, block.timestamp
        );

        assertEq(morpho.position(marketParams.id(), user).borrowShares, 0);
        assertApproxEqAbs(loanToken.balanceOf(user) - loanBalanceBefore, surplus - remainingDebt, 2);
        assertGt(maxCollateralToSell, debtBefore);
        assertNoResiduals();
    }

    function testDeleverEnforcesMaxLtv() public {
        uint256 debt = openPosition();
        uint256 maxCollateralToSell = debt / 2;
        uint256 minRepayAssets = debt / 2;
        bytes memory swapData =
            buildExactInSwapData(address(collateralToken), address(loanToken), maxCollateralToSell, minRepayAssets);

        vm.expectRevert(IZeroExLeverageBundlesV1.LtvExceeded.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Delever(
            marketParams, maxCollateralToSell, minRepayAssets, swapData, 0.1e18, block.timestamp
        );
        assertNoResiduals();
    }

    function testCloseExactOutputReturnsBufferAsLoanAssets() public {
        openPosition();
        Position memory beforePosition = morpho.position(marketParams.id(), user);
        uint256 debt = _debt(beforePosition, morpho.market(marketParams.id()));
        uint256 buffer = 1e18;
        uint256 buyAmount = debt + buffer;
        bytes memory swapData =
            buildSwapData(address(collateralToken), address(loanToken), beforePosition.collateral, buyAmount);
        uint256 loanBalanceBefore = loanToken.balanceOf(user);
        uint256 collateralBalanceBefore = collateralToken.balanceOf(user);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Close(
            marketParams, beforePosition.collateral, buyAmount, swapData, block.timestamp
        );

        Position memory afterPosition = morpho.position(marketParams.id(), user);
        assertEq(afterPosition.borrowShares, 0);
        assertEq(afterPosition.collateral, 0);
        assertEq(loanToken.balanceOf(user) - loanBalanceBefore, buffer);
        assertEq(collateralToken.balanceOf(user) - collateralBalanceBefore, beforePosition.collateral - buyAmount);
        assertNoResiduals();
    }

    function testCloseWithInputBalanceIncreaseDuringSwap() public {
        openPosition();
        Position memory beforePosition = morpho.position(marketParams.id(), user);
        uint256 debt = _debt(beforePosition, morpho.market(marketParams.id()));
        bytes memory swapData =
            buildSwapData(address(collateralToken), address(loanToken), beforePosition.collateral, debt);
        uint256 donation = debt + 1e18;
        deal(address(collateralToken), address(settler), donation);
        settler.setReentry(
            address(collateralToken), abi.encodeWithSignature("transfer(address,uint256)", address(bundle), donation)
        );
        uint256 collateralBalanceBefore = collateralToken.balanceOf(user);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Close(marketParams, beforePosition.collateral, debt, swapData, block.timestamp);

        Position memory afterPosition = morpho.position(marketParams.id(), user);
        assertEq(afterPosition.borrowShares, 0);
        assertEq(afterPosition.collateral, 0);
        assertEq(collateralToken.balanceOf(user) - collateralBalanceBefore, beforePosition.collateral);
        assertEq(collateralToken.balanceOf(address(bundle)), donation - debt);
        assertEq(loanToken.balanceOf(address(bundle)), 0);
    }

    function testCloseExactOutRequiresMinLoanOut() public {
        openPosition();
        Position memory position = morpho.position(marketParams.id(), user);
        uint256 debt = _debt(position, morpho.market(marketParams.id()));
        uint256 buyAmount = debt + 1e18;
        bytes memory swapData =
            buildSwapData(address(collateralToken), address(loanToken), position.collateral, buyAmount);

        vm.expectRevert(IZeroExLeverageBundlesV1.InsufficientOutput.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Close(marketParams, position.collateral, buyAmount + 1, swapData, block.timestamp);
        assertNoResiduals();
    }

    function testCloseExactInReturnsEquityAsLoanAssets() public {
        openPosition();
        Position memory beforePosition = morpho.position(marketParams.id(), user);
        uint256 debt = _debt(beforePosition, morpho.market(marketParams.id()));
        uint256 equity = 5e18;
        uint256 minLoanOut = debt + equity;
        settler.setRate(minLoanOut, beforePosition.collateral);
        bytes memory swapData =
            buildExactInSwapData(address(collateralToken), address(loanToken), beforePosition.collateral, minLoanOut);
        uint256 loanBalanceBefore = loanToken.balanceOf(user);
        uint256 collateralBalanceBefore = collateralToken.balanceOf(user);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Close(marketParams, type(uint256).max, minLoanOut, swapData, block.timestamp);

        Position memory afterPosition = morpho.position(marketParams.id(), user);
        assertEq(afterPosition.borrowShares, 0);
        assertEq(afterPosition.collateral, 0);
        assertEq(loanToken.balanceOf(user) - loanBalanceBefore, equity);
        assertEq(collateralToken.balanceOf(user), collateralBalanceBefore);
        assertNoResiduals();
    }

    function testCloseExactInRequiresMinLoanOut() public {
        openPosition();
        Position memory position = morpho.position(marketParams.id(), user);
        uint256 debt = _debt(position, morpho.market(marketParams.id()));
        uint256 minLoanOut = debt + 5e18;
        settler.setRate(minLoanOut - 1, position.collateral);
        bytes memory swapData =
            buildExactInSwapData(address(collateralToken), address(loanToken), position.collateral, 1);

        vm.expectRevert(IZeroExLeverageBundlesV1.InsufficientOutput.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Close(marketParams, type(uint256).max, minLoanOut, swapData, block.timestamp);
        assertNoResiduals();
    }

    function testCloseExactInRequiresOutputToCoverDebt() public {
        openPosition();
        Position memory position = morpho.position(marketParams.id(), user);
        uint256 debt = _debt(position, morpho.market(marketParams.id()));
        settler.setRate(debt - 1, position.collateral);
        bytes memory swapData =
            buildExactInSwapData(address(collateralToken), address(loanToken), position.collateral, 1);

        vm.expectRevert();
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Close(marketParams, type(uint256).max, 1, swapData, block.timestamp);
        assertNoResiduals();
    }

    function testCloseWithoutDebtExactInSendsAllLoanAssets() public {
        openPosition();
        repayAllOnBehalfOfUser();
        uint256 collateral = morpho.position(marketParams.id(), user).collateral;
        uint256 minLoanOut = collateral - 1e18;
        settler.setRate(minLoanOut, collateral);
        bytes memory swapData =
            buildExactInSwapData(address(collateralToken), address(loanToken), collateral, minLoanOut);
        uint256 loanBalanceBefore = loanToken.balanceOf(user);
        uint256 collateralBalanceBefore = collateralToken.balanceOf(user);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Close(marketParams, type(uint256).max, minLoanOut, swapData, block.timestamp);

        assertEq(morpho.position(marketParams.id(), user).collateral, 0);
        assertEq(loanToken.balanceOf(user) - loanBalanceBefore, minLoanOut);
        assertEq(collateralToken.balanceOf(user), collateralBalanceBefore);
        assertNoResiduals();
    }

    function testCloseWithoutDebtExactInRequiresMinLoanOut() public {
        openPosition();
        repayAllOnBehalfOfUser();
        uint256 collateral = morpho.position(marketParams.id(), user).collateral;
        uint256 minLoanOut = collateral - 1e18;
        settler.setRate(minLoanOut - 1, collateral);
        bytes memory swapData = buildExactInSwapData(address(collateralToken), address(loanToken), collateral, 1);

        vm.expectRevert(IZeroExLeverageBundlesV1.InsufficientOutput.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Close(marketParams, type(uint256).max, minLoanOut, swapData, block.timestamp);
        assertNoResiduals();
    }

    function testCloseWithoutDebtExactOutSendsBoughtLoanAssetsAndUnsoldCollateral() public {
        uint256 debt = openPosition();
        repayAllOnBehalfOfUser();
        uint256 collateral = morpho.position(marketParams.id(), user).collateral;
        uint256 buyAmount = debt + 1e18;
        bytes memory swapData = buildSwapData(address(collateralToken), address(loanToken), collateral, buyAmount);
        uint256 loanBalanceBefore = loanToken.balanceOf(user);
        uint256 collateralBalanceBefore = collateralToken.balanceOf(user);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Close(marketParams, collateral, buyAmount, swapData, block.timestamp);

        assertEq(morpho.position(marketParams.id(), user).collateral, 0);
        assertEq(loanToken.balanceOf(user) - loanBalanceBefore, buyAmount);
        assertEq(collateralToken.balanceOf(user) - collateralBalanceBefore, collateral - buyAmount);
        assertNoResiduals();
    }

    /// @dev Repays all of user's debt from a third party.
    function repayAllOnBehalfOfUser() internal {
        address thirdParty = makeAddr("thirdParty");
        deal(address(loanToken), thirdParty, 1e24);
        vm.startPrank(thirdParty);
        safeApprove(loanToken, address(morpho), type(uint256).max);
        morpho.repay(marketParams, 0, morpho.position(marketParams.id(), user).borrowShares, user, "");
        vm.stopPrank();
    }

    function testSwapRevertBubbles() public {
        uint256 debt = openPosition();
        uint256 maxCollateralToSell = 6e18;
        uint256 minRepayAssets = debt / 2;
        settler.setRate(1, 2);
        bytes memory swapData =
            buildExactInSwapData(address(collateralToken), address(loanToken), maxCollateralToSell, minRepayAssets);

        vm.expectRevert(SettlerMock.MinimumOutputNotMet.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Delever(
            marketParams, maxCollateralToSell, minRepayAssets, swapData, type(uint256).max, block.timestamp
        );
        assertNoResiduals();
    }

    function testAllowanceHolderCapsInput() public {
        uint256 maxSpent = 2e18;
        uint256 collateralAssets = 2e18;
        fundUser(address(bundle), collateralAssets);
        deal(address(loanToken), address(bundle), 1);
        bytes memory swapData = buildSwapData(address(loanToken), address(collateralToken), maxSpent + 1, 1e18);

        // The bundle approves only maxSpent, so the pull of maxSpent + 1 reverts in the token.
        vm.expectRevert();
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            collateralAssets,
            0,
            maxSpent,
            1e18,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(0)
        );
        deal(address(loanToken), address(bundle), 0);
        assertNoResiduals();
    }

    function testSettlerReentryIsBlocked() public {
        uint256 collateralAssets = 10e18;
        uint256 minReceived = 10e18;
        uint256 maxSpent = 12e18;
        fundUser(address(bundle), collateralAssets);
        bytes memory reentryData = abi.encodeCall(
            bundle.zeroExLeverageBundlesV1Lever,
            (
                marketParams,
                0,
                0,
                maxSpent,
                minReceived,
                bytes(""),
                type(uint256).max,
                noReallocations(),
                0,
                block.timestamp,
                address(0)
            )
        );
        settler.setReentry(address(bundle), reentryData);
        bytes memory swapData = buildSwapData(address(loanToken), address(collateralToken), maxSpent, minReceived);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            collateralAssets,
            0,
            maxSpent,
            minReceived,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(0)
        );

        assertTrue(settler.reentryAttempted());
        assertFalse(settler.reentrySucceeded());
        assertEq(_revertSelector(settler.reentryReturnData()), IZeroExLeverageBundlesV1.Reentrancy.selector);
        assertNoResiduals();
    }

    function testAllEntrypointsRejectSecondCallInSameTransaction() public {
        uint256 loanAssets = 10e18;
        uint256 minCollateralToBuy = 10e18;
        fundUserWithLoanAssets(loanAssets);
        bytes memory swapData =
            buildSwapData(address(loanToken), address(collateralToken), loanAssets, minCollateralToBuy);

        this.leverAndCheckEntrypoints(loanAssets, minCollateralToBuy, swapData, vm.getBlockTimestamp());
        assertNoResiduals();
    }

    function leverAndCheckEntrypoints(
        uint256 loanAssets,
        uint256 minCollateralToBuy,
        bytes calldata swapData,
        uint256 deadline
    ) external {
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            0,
            loanAssets,
            loanAssets,
            minCollateralToBuy,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            deadline,
            address(0)
        );

        vm.expectRevert(IZeroExLeverageBundlesV1.Reentrancy.selector);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            0,
            loanAssets,
            loanAssets,
            minCollateralToBuy,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            deadline,
            address(0)
        );

        vm.expectRevert(IZeroExLeverageBundlesV1.Reentrancy.selector);
        bundle.zeroExLeverageBundlesV1Delever(marketParams, 1, 1, "", type(uint256).max, deadline);

        vm.expectRevert(IZeroExLeverageBundlesV1.Reentrancy.selector);
        bundle.zeroExLeverageBundlesV1Close(marketParams, 1, 1, "", deadline);
    }

    function testAllEntrypointsRejectExpiredDeadline() public {
        uint256 futureTimestamp = vm.getBlockTimestamp() + 1 days;
        vm.warp(futureTimestamp);
        uint256 expired = futureTimestamp - 1;
        bytes memory emptySwapData = "";

        vm.expectRevert(IZeroExLeverageBundlesV1.DeadlinePassed.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams, 0, 0, 1, 1, emptySwapData, type(uint256).max, noReallocations(), 0, expired, address(0)
        );

        vm.expectRevert(IZeroExLeverageBundlesV1.DeadlinePassed.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Delever(marketParams, 1, 1, emptySwapData, type(uint256).max, expired);

        vm.expectRevert(IZeroExLeverageBundlesV1.DeadlinePassed.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Close(marketParams, 1, 1, emptySwapData, expired);

        assertNoResiduals();
    }

    function testCallbacksOnlyAcceptMorpho() public {
        vm.expectRevert(IZeroExLeverageBundlesV1.UnauthorizedCallback.selector);
        bundle.onMorphoSupplyCollateral(0, "");

        vm.expectRevert(IZeroExLeverageBundlesV1.UnauthorizedCallback.selector);
        bundle.onMorphoRepay(0, "");

        vm.expectRevert(IZeroExLeverageBundlesV1.UnauthorizedCallback.selector);
        bundle.onMorphoFlashLoan(0, "");
        assertNoResiduals();
    }

    function testRepayCallbackRejectsUnknownSelector() public {
        bytes memory callbackData = abi.encode(bytes4(0xdeadbeef), bytes(""));

        vm.expectRevert(IZeroExLeverageBundlesV1.UnauthorizedCallback.selector);
        vm.prank(address(morpho));
        bundle.onMorphoRepay(0, callbackData);
        assertNoResiduals();
    }

    // Native wrapping.

    function testLeverPullsNativeLoanAssets() public {
        WETHMock weth = new WETHMock();
        MarketParams memory wethMarket = _market(address(weth), address(collateralToken));
        _supplyLiquidity(wethMarket);

        uint256 loanAssets = 10e18;
        uint256 minReceived = 20e18;
        uint256 borrowAssets = 12e18;
        deal(user, loanAssets);
        vm.startPrank(user);
        weth.approve(address(bundle), type(uint256).max);
        morpho.setAuthorization(address(bundle), true);
        vm.stopPrank();
        bytes memory swapData =
            buildSwapData(address(weth), address(collateralToken), loanAssets + borrowAssets, minReceived);

        // msg.value is wrapped for the user and then pulled as loan assets.
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever{value: loanAssets}(
            wethMarket,
            0,
            loanAssets,
            loanAssets + borrowAssets,
            minReceived,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(weth)
        );

        Position memory position = morpho.position(wethMarket.id(), user);
        assertEq(position.collateral, minReceived, "collateral");
        assertEq(_debt(position, morpho.market(wethMarket.id())), minReceived - loanAssets, "debt");
        assertEq(user.balance, 0, "user native residual");
        assertEq(address(bundle).balance, 0, "bundler native residual");
        assertEq(weth.balanceOf(user), 0, "user wrapped residual");
        assertEq(weth.balanceOf(address(bundle)), 0, "bundler wrapped residual");
    }

    function testLeverPullsNativeCollateral() public {
        WETHMock weth = new WETHMock();
        MarketParams memory wethMarket = _market(address(loanToken), address(weth));
        _supplyLiquidity(wethMarket);

        uint256 collateralAssets = 10e18;
        uint256 minReceived = 10e18;
        uint256 maxSpent = 12e18;
        deal(user, collateralAssets);
        vm.startPrank(user);
        weth.approve(address(bundle), type(uint256).max);
        morpho.setAuthorization(address(bundle), true);
        vm.stopPrank();
        bytes memory swapData = buildSwapData(address(loanToken), address(weth), maxSpent, minReceived);

        // msg.value is wrapped for the user and then pulled as collateral.
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever{value: collateralAssets}(
            wethMarket,
            collateralAssets,
            0,
            maxSpent,
            minReceived,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(weth)
        );

        Position memory position = morpho.position(wethMarket.id(), user);
        assertEq(position.collateral, collateralAssets + minReceived, "collateral");
        assertEq(_debt(position, morpho.market(wethMarket.id())), minReceived, "debt");
        assertEq(user.balance, 0, "user native residual");
        assertEq(weth.balanceOf(user), 0, "user wrapped residual");
        assertEq(weth.balanceOf(address(bundle)), 0, "bundler wrapped residual");
    }

    function testLeverCombinesNativeWithWrappedLoanBalance() public {
        WETHMock weth = new WETHMock();
        MarketParams memory wethMarket = _market(address(weth), address(collateralToken));
        _supplyLiquidity(wethMarket);

        uint256 loanAssets = 10e18;
        uint256 nativeIn = 4e18;
        uint256 wrappedBalance = 7e18;
        uint256 minReceived = 20e18;
        uint256 borrowAssets = 12e18;
        deal(user, nativeIn + wrappedBalance);
        vm.startPrank(user);
        weth.deposit{value: wrappedBalance}();
        weth.approve(address(bundle), type(uint256).max);
        morpho.setAuthorization(address(bundle), true);
        vm.stopPrank();
        bytes memory swapData =
            buildSwapData(address(weth), address(collateralToken), loanAssets + borrowAssets, minReceived);

        // msg.value does not have to equal loanAssets; the rest is taken from the existing wrapped balance.
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever{value: nativeIn}(
            wethMarket,
            0,
            loanAssets,
            loanAssets + borrowAssets,
            minReceived,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(weth)
        );

        Position memory position = morpho.position(wethMarket.id(), user);
        assertEq(_debt(position, morpho.market(wethMarket.id())), minReceived - loanAssets, "debt");
        assertEq(user.balance, 0, "user native residual");
        assertEq(weth.balanceOf(user), wrappedBalance + nativeIn - loanAssets, "unspent wrapped balance");
        assertEq(weth.balanceOf(address(bundle)), 0, "bundler wrapped residual");
    }

    function testLeverIgnoresNativeAlreadyHeldByTheBundle() public {
        // A prior donation must not let a later call strand its own msg.value, nor block a legitimate one.
        deal(address(bundle), 5 ether);

        WETHMock weth = new WETHMock();
        MarketParams memory wethMarket = _market(address(weth), address(collateralToken));
        _supplyLiquidity(wethMarket);

        uint256 loanAssets = 10e18;
        uint256 minReceived = 20e18;
        uint256 borrowAssets = 12e18;
        deal(user, loanAssets);
        vm.startPrank(user);
        weth.approve(address(bundle), type(uint256).max);
        morpho.setAuthorization(address(bundle), true);
        vm.stopPrank();
        bytes memory swapData =
            buildSwapData(address(weth), address(collateralToken), loanAssets + borrowAssets, minReceived);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever{value: loanAssets}(
            wethMarket,
            0,
            loanAssets,
            loanAssets + borrowAssets,
            minReceived,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(weth)
        );

        assertEq(morpho.position(wethMarket.id(), user).collateral, minReceived, "collateral");
        assertEq(address(bundle).balance, 5 ether, "donation untouched");
        assertEq(weth.balanceOf(address(bundle)), 0, "bundler wrapped residual");
    }

    /// PUBLIC ALLOCATOR ///

    function testLeverWithoutLiquidityReverts() public {
        setUpIlliquidMarket();
        fundUser(address(bundle), 10e18);
        bytes memory swapData = buildSwapData(address(loanToken), address(collateralToken), 12e18, 10e18);

        vm.expectRevert(bytes(BlueErrorsLib.INSUFFICIENT_LIQUIDITY));
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            10e18,
            0,
            11.88e18,
            10e18,
            swapData,
            type(uint256).max,
            noReallocations(),
            0,
            block.timestamp,
            address(0)
        );
    }

    function testLeverAllocatesFromIdleAndPaysPenaltyFromBorrow() public {
        setUpIlliquidMarket();
        _testLeverWithPenalty(idleReallocation(12e18, PENALTY), 0);
    }

    function testLeverReallocatesFromMarketAndPaysPenaltyFromBorrow() public {
        setUpIlliquidMarket();
        _testLeverWithPenalty(marketReallocation(12e18, PENALTY), 0);
    }

    function testLeverFlashLoansOnlyUncoveredPenalty() public {
        setUpIlliquidMarket();
        _testLeverWithPenalty(idleReallocation(12e18, PENALTY), 0.05e18);
    }

    function _testLeverWithPenalty(PublicAllocations[] memory reallocations, uint256 loanAssets) internal {
        uint256 collateralAssets = 10e18;
        uint256 minReceived = 10e18;
        uint256 borrowAssets = 12e18;
        uint256 penaltyAssets = 0.12e18;
        fundUser(address(bundle), collateralAssets);
        fundUserWithLoanAssets(loanAssets);
        bytes memory swapData = buildSwapData(
            address(loanToken), address(collateralToken), loanAssets + borrowAssets - penaltyAssets, minReceived
        );

        vm.expectCall(
            address(morpho),
            abi.encodeWithSelector(IMorphoBase.flashLoan.selector, address(loanToken), penaltyAssets - loanAssets),
            1
        );
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            collateralAssets,
            loanAssets,
            loanAssets + borrowAssets - penaltyAssets,
            minReceived,
            swapData,
            type(uint256).max,
            reallocations,
            penaltyAssets,
            block.timestamp,
            address(0)
        );

        Position memory position = morpho.position(marketParams.id(), user);
        assertEq(position.collateral, collateralAssets + minReceived);
        assertEq(_debt(position, morpho.market(marketParams.id())), minReceived + penaltyAssets - loanAssets);
        assertEq(loanToken.balanceOf(user), 0);
        assertEq(collateralToken.balanceOf(user), 0);
        assertEq(loanToken.balanceOf(vault), penaltyAssets);
        assertNoResiduals();
    }

    function testLeverFromLoanAssetsPaysPenaltyWithoutFlashLoan() public {
        setUpIlliquidMarket();
        uint256 loanAssets = 10e18;
        uint256 minReceived = 20e18;
        uint256 borrowAssets = 12e18;
        uint256 penaltyAssets = 0.12e18;
        fundUserWithLoanAssets(loanAssets);
        bytes memory swapData = buildSwapData(
            address(loanToken), address(collateralToken), loanAssets + borrowAssets - penaltyAssets, minReceived
        );

        vm.expectCall(address(morpho), abi.encodeWithSelector(IMorphoBase.flashLoan.selector), 0);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            0,
            loanAssets,
            loanAssets + borrowAssets - penaltyAssets,
            minReceived,
            swapData,
            type(uint256).max,
            idleReallocation(12e18, PENALTY),
            penaltyAssets,
            block.timestamp,
            address(0)
        );

        Position memory position = morpho.position(marketParams.id(), user);
        assertEq(position.collateral, minReceived);
        assertEq(_debt(position, morpho.market(marketParams.id())), minReceived - loanAssets + penaltyAssets);
        assertEq(loanToken.balanceOf(user), 0);
        assertEq(loanToken.balanceOf(vault), penaltyAssets);
        assertNoResiduals();
    }

    function testLeverReallocatesWithoutBorrow() public {
        setUpIlliquidMarket();
        uint256 loanAssets = 10e18;
        uint256 penaltyAssets = 0.12e18;
        uint256 minReceived = 5e18;
        fundUserWithLoanAssets(loanAssets);
        bytes memory swapData =
            buildSwapData(address(loanToken), address(collateralToken), loanAssets - penaltyAssets, minReceived);

        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            0,
            loanAssets,
            loanAssets - penaltyAssets,
            minReceived,
            swapData,
            type(uint256).max,
            idleReallocation(12e18, PENALTY),
            penaltyAssets,
            block.timestamp,
            address(0)
        );

        Position memory position = morpho.position(marketParams.id(), user);
        assertEq(position.collateral, minReceived);
        assertEq(position.borrowShares, 0);
        assertEq(loanToken.balanceOf(user), loanAssets - penaltyAssets - minReceived);
        assertEq(loanToken.balanceOf(vault), penaltyAssets);
        assertNoResiduals();
    }

    function testLeverWithZeroPenaltySkipsFlashLoan() public {
        setUpIlliquidMarket();
        publicAllocator.setPenalty(vault, 0);
        uint256 collateralAssets = 10e18;
        uint256 minReceived = 10e18;
        uint256 maxSpent = 12e18;
        fundUser(address(bundle), collateralAssets);
        bytes memory swapData = buildSwapData(address(loanToken), address(collateralToken), maxSpent, minReceived);

        vm.expectCall(address(morpho), abi.encodeWithSelector(IMorphoBase.flashLoan.selector), 0);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            collateralAssets,
            0,
            maxSpent,
            minReceived,
            swapData,
            type(uint256).max,
            idleReallocation(12e18, 0),
            0,
            block.timestamp,
            address(0)
        );

        Position memory position = morpho.position(marketParams.id(), user);
        assertEq(_debt(position, morpho.market(marketParams.id())), minReceived);
        assertEq(loanToken.balanceOf(vault), 0);
        assertNoResiduals();
    }

    function testLeverRevertsWhenPenaltyAssetsIsInconsistent(uint256 penaltyAssets) public {
        vm.assume(penaltyAssets != 0.12e18);
        fundUser(address(bundle), 10e18);
        bytes memory swapData = buildSwapData(address(loanToken), address(collateralToken), 11.88e18, 10e18);
        PublicAllocations[] memory reallocations = idleReallocation(12e18, PENALTY);

        vm.expectRevert(IZeroExLeverageBundlesV1.InconsistentPenaltyAssets.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            10e18,
            0,
            11.88e18,
            10e18,
            swapData,
            type(uint256).max,
            reallocations,
            penaltyAssets,
            block.timestamp,
            address(0)
        );
    }

    function testLeverSwapInputIsCappedNetOfPenalty() public {
        setUpIlliquidMarket();
        fundUser(address(bundle), 10e18);
        // The quote pulls the full borrowAssets, which exceeds what is left after the penalty.
        bytes memory swapData = buildSwapData(address(loanToken), address(collateralToken), 12e18, 10e18);

        vm.expectRevert();
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            10e18,
            0,
            11.88e18,
            10e18,
            swapData,
            type(uint256).max,
            idleReallocation(12e18, PENALTY),
            0.12e18,
            block.timestamp,
            address(0)
        );
    }

    function testLeverRejectsReallocationOfAnotherLoanToken() public {
        setUpIlliquidMarket();
        fundUser(address(bundle), 10e18);
        PublicAllocations[] memory reallocations = idleReallocation(12e18, PENALTY);
        reallocations[0].marketParams.loanToken = address(collateralToken);
        bytes memory swapData = buildSwapData(address(loanToken), address(collateralToken), 11.88e18, 10e18);

        vm.expectRevert(IZeroExLeverageBundlesV1.InconsistentTokens.selector);
        vm.prank(user);
        bundle.zeroExLeverageBundlesV1Lever(
            marketParams,
            10e18,
            0,
            11.88e18,
            10e18,
            swapData,
            type(uint256).max,
            reallocations,
            0.12e18,
            block.timestamp,
            address(0)
        );
    }

    /// HELPERS ///

    function noReallocations() internal pure returns (PublicAllocations[] memory) {
        return new PublicAllocations[](0);
    }

    function _market(address loan, address collateral) internal returns (MarketParams memory market) {
        market = MarketParams({
            loanToken: loan, collateralToken: collateral, oracle: address(oracle), irm: address(irm), lltv: LLTV
        });
        morpho.createMarket(market);
    }

    function _supplyLiquidity(MarketParams memory market) internal {
        deal(market.loanToken, supplier, LIQUIDITY);
        vm.startPrank(supplier);
        safeApprove(ITestToken(market.loanToken), address(morpho), type(uint256).max);
        morpho.supply(market, LIQUIDITY, 0, supplier, "");
        vm.stopPrank();
    }

    /// @dev Empties the lever market, and gives the public allocator idle assets and a supply position in another
    /// market of the same loan token (which also keeps Blue able to flash loan the penalty).
    function setUpIlliquidMarket() internal {
        vm.prank(supplier);
        morpho.withdraw(marketParams, LIQUIDITY, 0, supplier, supplier);

        liquidMarketParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: address(oracle),
            irm: address(irm),
            lltv: LLTV_LIQUID
        });
        vm.prank(owner);
        morpho.enableLltv(LLTV_LIQUID);
        morpho.createMarket(liquidMarketParams);

        deal(address(loanToken), address(publicAllocator), 200e18);
        vm.startPrank(address(publicAllocator));
        safeApprove(loanToken, address(morpho), type(uint256).max);
        morpho.supply(liquidMarketParams, 100e18, 0, address(publicAllocator), "");
        vm.stopPrank();
        publicAllocator.setPenalty(vault, PENALTY);
    }

    function idleReallocation(uint128 assets, uint64 penalty) internal view returns (PublicAllocations[] memory) {
        PublicAllocations[] memory reallocations = new PublicAllocations[](1);
        reallocations[0].vault = vault;
        reallocations[0].marketParams = marketParams;
        reallocations[0].fromIdle = true;
        reallocations[0].assets = assets;
        reallocations[0].penalty = penalty;
        return reallocations;
    }

    function marketReallocation(uint128 assets, uint64 penalty) internal view returns (PublicAllocations[] memory) {
        PublicAllocations[] memory reallocations = idleReallocation(assets, penalty);
        reallocations[0].fromIdle = false;
        reallocations[0].sourceMarketParams = liquidMarketParams;
        return reallocations;
    }

    function buildSwapData(address tokenIn, address tokenOut, uint256 quoteAmount, uint256 quotedMinOut)
        internal
        returns (bytes memory)
    {
        settler.setExactOutput(true);
        return _buildSwapData(tokenIn, tokenOut, quoteAmount, quotedMinOut);
    }

    function buildExactInSwapData(address tokenIn, address tokenOut, uint256 sellAmount, uint256 quotedMinOut)
        internal
        returns (bytes memory)
    {
        settler.setExactOutput(false);
        return _buildSwapData(tokenIn, tokenOut, sellAmount, quotedMinOut);
    }

    function _buildSwapData(address tokenIn, address tokenOut, uint256 quoteAmount, uint256 quotedMinOut)
        internal
        returns (bytes memory)
    {
        return _buildSwapDataTo(tokenIn, tokenOut, quoteAmount, quotedMinOut, address(bundle));
    }

    function _buildSwapDataTo(
        address tokenIn,
        address tokenOut,
        uint256 quoteAmount,
        uint256 quotedMinOut,
        address recipient
    ) internal returns (bytes memory) {
        bytes[] memory actions = new bytes[](1);
        actions[0] = _transferFromAction(address(bundle), tokenIn, quoteAmount);
        deal(tokenOut, address(settler), 1e30);
        bytes memory settlerData = _settlerData(tokenOut, quotedMinOut, actions, recipient);
        return _encodeExec(address(settler), tokenIn, quoteAmount, address(settler), settlerData);
    }

    function _settlerData(address tokenOut, uint256 quotedMinOut, bytes[] memory actions, address recipient)
        internal
        pure
        returns (bytes memory)
    {
        ISettlerTakerSubmitted.AllowedSlippage memory slippage =
            ISettlerTakerSubmitted.AllowedSlippage(recipient, tokenOut, quotedMinOut);
        return abi.encodeWithSelector(ISettlerTakerSubmitted.execute.selector, slippage, actions, bytes32(0));
    }

    function _transferFromAction(address recipient, address token, uint256 amount)
        internal
        pure
        returns (bytes memory)
    {
        Permit memory permit = Permit(TokenAmount(token, amount), 0, 0);
        return abi.encodeWithSelector(TRANSFER_FROM_SELECTOR, recipient, permit, bytes(""));
    }

    function _encodeExec(address operator, address token, uint256 amount, address target, bytes memory settlerData)
        internal
        pure
        returns (bytes memory)
    {
        return
            abi.encodeWithSelector(
                IAllowanceHolder.exec.selector, operator, token, amount, payable(target), settlerData
            );
    }

    function fundUserWithLoanAssets(uint256 loanAssets) internal {
        deal(address(loanToken), user, loanAssets);
        vm.startPrank(user);
        safeApprove(loanToken, address(bundle), loanAssets);
        if (!morpho.isAuthorized(user, address(bundle))) morpho.setAuthorization(address(bundle), true);
        vm.stopPrank();
    }

    function openPosition() internal returns (uint256 debt) {
        uint256 collateralAssets = 20e18;
        deal(address(collateralToken), user, collateralAssets);

        vm.startPrank(user);
        safeApprove(collateralToken, address(morpho), collateralAssets);
        morpho.supplyCollateral(marketParams, collateralAssets, user, "");
        morpho.borrow(marketParams, 10e18, 0, user, address(this));
        morpho.setAuthorization(address(bundle), true);
        vm.stopPrank();
        Position memory position = morpho.position(marketParams.id(), user);
        debt = _debt(position, morpho.market(marketParams.id()));
    }

    function _debt(Position memory position, Market memory market) internal pure returns (uint256) {
        return uint256(position.borrowShares).toAssetsUp(market.totalBorrowAssets, market.totalBorrowShares);
    }

    function _revertSelector(bytes memory returnData) internal pure returns (bytes4 selector) {
        assembly ("memory-safe") {
            selector := mload(add(returnData, 0x20))
        }
    }

    function assertNoResiduals() internal view {
        closeAllTokenBalances(address(bundle));
        assertEq(loanToken.allowance(address(bundle), address(allowanceHolder)), 0);
        assertEq(collateralToken.allowance(address(bundle), address(allowanceHolder)), 0);
        assertEq(allowanceHolder.transientAllowance(address(settler), address(bundle), address(loanToken)), 0);
        assertEq(allowanceHolder.transientAllowance(address(settler), address(bundle), address(collateralToken)), 0);
    }
}
