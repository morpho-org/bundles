// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {ITestToken, TokenTest} from "../helpers/TokenTest.sol";
import {WETHMock} from "../helpers/WETHMock.sol";
import {IAllowanceHolder} from "../helpers/IAllowanceHolder.sol";
import {ISettlerTakerSubmitted} from "../helpers/ISettlerTakerSubmitted.sol";
import {AllowanceHolderMock} from "../helpers/AllowanceHolderMock.sol";
import {SettlerMock} from "../helpers/SettlerMock.sol";
import {ZeroExLeverageBundlesV1} from "../../src/leverage/ZeroExLeverageBundlesV1.sol";
import {PublicAllocations} from "../../src/leverage/interfaces/IBluePublicAllocator.sol";
import {IMorpho, MarketParams} from "../../lib/morpho-blue/src/interfaces/IMorpho.sol";
import {ORACLE_PRICE_SCALE} from "../../lib/morpho-blue/src/libraries/ConstantsLib.sol";
import {OracleMock} from "../../lib/morpho-blue/src/mocks/OracleMock.sol";

/// @dev Spec tests: full production flows of ZeroExLeverageBundlesV1, which only check that nothing reverts. Changes to this file require a human review.
/// @dev 0x is mocked: swaps are at a price of 1 and spend only what is needed to buy the output floor.
contract ZeroExLeverageBundlesV1IntegrationTest is TokenTest {
    struct TokenAmount {
        address token;
        uint256 amount;
    }

    struct Permit {
        TokenAmount permitted;
        uint256 nonce;
        uint256 deadline;
    }

    uint256 internal constant SUPPLY_ASSETS = 1000e18;

    address internal owner = makeAddr("owner");
    address internal supplier = makeAddr("supplier");
    address internal user = makeAddr("user");

    IMorpho internal morpho;
    SettlerMock internal settler;
    ZeroExLeverageBundlesV1 internal bundles;
    ITestToken internal loanToken;
    ITestToken internal collateralToken;
    /// @dev The market the user acts on.
    MarketParams internal marketParams;

    function setUp() public {
        morpho = IMorpho(deployCode("Morpho.sol:Morpho", abi.encode(owner)));
        loanToken = deployToken("loan");
        collateralToken = deployToken("collateral");
        OracleMock oracle = new OracleMock();
        oracle.setPrice(ORACLE_PRICE_SCALE);
        vm.startPrank(owner);
        morpho.enableIrm(address(0));
        morpho.enableLltv(0.8e18);
        vm.stopPrank();
        marketParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: address(oracle),
            irm: address(0),
            lltv: 0.8e18
        });
        morpho.createMarket(marketParams);

        deal(address(loanToken), supplier, SUPPLY_ASSETS);
        vm.startPrank(supplier);
        safeApprove(loanToken, address(morpho), SUPPLY_ASSETS);
        morpho.supply(marketParams, SUPPLY_ASSETS, 0, supplier, "");
        vm.stopPrank();

        bundles = new ZeroExLeverageBundlesV1(address(morpho), address(0));
        vm.etch(bundles.ALLOWANCE_HOLDER(), address(new AllowanceHolderMock()).code);
        settler = new SettlerMock(AllowanceHolderMock(bundles.ALLOWANCE_HOLDER()));
        settler.setExactOutput(true);
    }

    /// @dev The user brings 10 of loan assets, and borrows 12 to buy 20 of collateral. The 2 not spent repay the debt.
    function testLever() public {
        bytes memory swapData = _swapData(address(loanToken), address(collateralToken), 22e18, 20e18);
        deal(address(loanToken), user, 10e18);
        vm.startPrank(user);
        safeApprove(loanToken, address(bundles), 10e18);
        morpho.setAuthorization(address(bundles), true);
        bundles.zeroExLeverageBundlesV1Lever({
            marketParams: marketParams,
            collateralAssets: 0,
            loanAssets: 10e18,
            minReceived: 20e18,
            maxBorrowAssets: 12e18,
            swapData: swapData,
            maxLtv: 0.8e18,
            reallocations: new PublicAllocations[](0),
            penaltyAssets: 0,
            deadline: block.timestamp,
            wrappedNative: address(0)
        });
        vm.stopPrank();
    }

    /// @dev The user brings 10 of collateral as native tokens, and borrows 12 to buy 10 more. The 2 not spent repay the debt.
    /// @dev The only test of this file that sends native tokens: it is there to test the wrapping path.
    function testLeverNative() public {
        MarketParams memory nativeMarketParams = marketParams;
        nativeMarketParams.collateralToken = address(new WETHMock());
        morpho.createMarket(nativeMarketParams);
        deal(address(loanToken), supplier, SUPPLY_ASSETS);
        vm.startPrank(supplier);
        safeApprove(loanToken, address(morpho), SUPPLY_ASSETS);
        morpho.supply(nativeMarketParams, SUPPLY_ASSETS, 0, supplier, "");
        vm.stopPrank();

        bytes memory swapData = _swapData(address(loanToken), nativeMarketParams.collateralToken, 12e18, 10e18);
        vm.deal(user, 10e18);
        vm.startPrank(user);
        WETHMock(nativeMarketParams.collateralToken).approve(address(bundles), 10e18);
        morpho.setAuthorization(address(bundles), true);
        bundles.zeroExLeverageBundlesV1Lever{value: 10e18}({
            marketParams: nativeMarketParams,
            collateralAssets: 10e18,
            loanAssets: 0,
            minReceived: 10e18,
            maxBorrowAssets: 12e18,
            swapData: swapData,
            maxLtv: 0.8e18,
            reallocations: new PublicAllocations[](0),
            penaltyAssets: 0,
            deadline: block.timestamp,
            wrappedNative: nativeMarketParams.collateralToken
        });
        vm.stopPrank();
    }

    function testDelever() public {
        testLever();
        bytes memory swapData = _swapData(address(collateralToken), address(loanToken), 5e18, 5e18);
        vm.prank(user);
        bundles.zeroExLeverageBundlesV1Delever({
            marketParams: marketParams,
            maxSpent: 5e18,
            minReceived: 5e18,
            swapData: swapData,
            maxLtv: 0.8e18,
            deadline: block.timestamp
        });
    }

    /// @dev The debt is of 10. The swap sells all of the 12 collateral withdrawn, so its surplus of 4 above the 8 repaid repays the remaining debt of 2, and the last 2 are sent to the user.
    function testDeleverWithSurplusAboveDebt() public {
        testLever();
        settler.setExactOutput(false);
        bytes memory swapData = _swapData(address(collateralToken), address(loanToken), 12e18, 8e18);
        deal(address(loanToken), address(settler), 12e18);
        vm.prank(user);
        bundles.zeroExLeverageBundlesV1Delever({
            marketParams: marketParams,
            maxSpent: 12e18,
            minReceived: 8e18,
            swapData: swapData,
            maxLtv: 0.8e18,
            deadline: block.timestamp
        });
    }

    /// @dev The debt is of 10.
    function testClose() public {
        testLever();
        bytes memory swapData = _swapData(address(collateralToken), address(loanToken), 10e18, 10e18);
        vm.prank(user);
        bundles.zeroExLeverageBundlesV1Close({
            marketParams: marketParams,
            maxSpent: 10e18,
            minReceived: 10e18,
            swapData: swapData,
            deadline: block.timestamp
        });
    }

    /// @dev Sell all 20 collateral, repay the debt of 10 and receive the surplus in loan tokens.
    function testCloseWithLoanTokenSurplus() public {
        testLever();
        settler.setExactOutput(false);
        bytes memory swapData = _swapData(address(collateralToken), address(loanToken), 20e18, 10e18);
        deal(address(loanToken), address(settler), 20e18);
        vm.prank(user);
        bundles.zeroExLeverageBundlesV1Close({
            marketParams: marketParams,
            maxSpent: 20e18,
            minReceived: 10e18,
            swapData: swapData,
            deadline: block.timestamp
        });
    }

    /// @dev Calldata of a swap of at most maxSpent of tokenIn for minReceived of tokenOut, in the format of the 0x API.
    function _swapData(address tokenIn, address tokenOut, uint256 maxSpent, uint256 minReceived)
        internal
        returns (bytes memory)
    {
        deal(tokenOut, address(settler), minReceived);
        bytes[] memory actions = new bytes[](1);
        actions[0] = abi.encodeWithSelector(
            bytes4(keccak256("TRANSFER_FROM(address,((address,uint256),uint256,uint256),bytes)")),
            address(bundles),
            Permit({permitted: TokenAmount({token: tokenIn, amount: maxSpent}), nonce: 0, deadline: 0}),
            bytes("")
        );
        bytes memory settlerData = abi.encodeCall(
            ISettlerTakerSubmitted.execute,
            (
                ISettlerTakerSubmitted.AllowedSlippage({
                    recipient: address(bundles), buyToken: tokenOut, minAmountOut: minReceived
                }),
                actions,
                bytes32(0)
            )
        );
        return abi.encodeCall(
            IAllowanceHolder.exec, (address(settler), tokenIn, maxSpent, payable(address(settler)), settlerData)
        );
    }
}
