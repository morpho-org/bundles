// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {ITestToken, TokenTest} from "../helpers/TokenTest.sol";
import {IBluePublicAllocatorConfig} from "../helpers/IBluePublicAllocatorConfig.sol";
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
import {IVaultV2} from "../../lib/vault-v2/src/interfaces/IVaultV2.sol";
import {IVaultV2Factory} from "../../lib/vault-v2/src/interfaces/IVaultV2Factory.sol";
import {MAX_MAX_RATE, WAD} from "../../lib/vault-v2/src/libraries/ConstantsLib.sol";
import {
    IMorphoMarketV1AdapterV2Factory
} from "../../lib/vault-v2/src/adapters/interfaces/IMorphoMarketV1AdapterV2Factory.sol";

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

    uint64 internal constant PENALTY = 0.01e18;
    uint256 internal constant VAULT_ASSETS = 1000e18;

    address internal owner = makeAddr("owner");
    address internal curator = makeAddr("curator");
    address internal allocator = makeAddr("allocator");
    address internal depositor = makeAddr("depositor");
    address internal user = makeAddr("user");

    IMorpho internal morpho;
    IVaultV2 internal vault;
    address internal adapter;
    SettlerMock internal settler;
    ZeroExLeverageBundlesV1 internal bundles;
    ITestToken internal loanToken;
    ITestToken internal collateralToken;
    /// @dev The market the user acts on. It has no liquidity.
    MarketParams internal marketParams;
    /// @dev The market that the vault's assets are allocated to.
    MarketParams internal vaultMarketParams;
    /// @dev Same as marketParams, with the wrapped-native token as collateral.
    MarketParams internal nativeMarketParams;

    function setUp() public {
        morpho = IMorpho(deployCode("Morpho.sol:Morpho", abi.encode(owner)));
        loanToken = deployToken("loan");
        collateralToken = deployToken("collateral");
        OracleMock oracle = new OracleMock();
        oracle.setPrice(ORACLE_PRICE_SCALE);
        vm.startPrank(owner);
        morpho.enableIrm(address(0));
        morpho.enableLltv(0.8e18);
        morpho.enableLltv(0.95e18);
        vm.stopPrank();
        marketParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: address(oracle),
            irm: address(0),
            lltv: 0.8e18
        });
        vaultMarketParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(collateralToken),
            oracle: address(oracle),
            irm: address(0),
            lltv: 0.95e18
        });
        morpho.createMarket(marketParams);
        morpho.createMarket(vaultMarketParams);
        nativeMarketParams = MarketParams({
            loanToken: address(loanToken),
            collateralToken: address(new WETHMock()),
            oracle: address(oracle),
            irm: address(0),
            lltv: 0.8e18
        });
        morpho.createMarket(nativeMarketParams);

        IVaultV2Factory vaultFactory = IVaultV2Factory(deployCode("VaultV2Factory.sol:VaultV2Factory"));
        vault = IVaultV2(vaultFactory.createVaultV2(owner, address(loanToken), bytes32(0)));
        vm.prank(owner);
        vault.setCurator(curator);
        adapter = IMorphoMarketV1AdapterV2Factory(
                deployCode(
                    "MorphoMarketV1AdapterV2Factory.sol:MorphoMarketV1AdapterV2Factory",
                    abi.encode(address(morpho), address(0))
                )
            )
            .createMorphoMarketV1AdapterV2(address(vault));
        IBluePublicAllocatorConfig publicAllocator = IBluePublicAllocatorConfig(
            deployCode("BluePublicAllocator.sol:BluePublicAllocator", abi.encode(address(vaultFactory)))
        );
        _submitAndSet(abi.encodeCall(IVaultV2.setIsAllocator, (allocator, true)));
        _submitAndSet(abi.encodeCall(IVaultV2.setIsAllocator, (address(publicAllocator), true)));
        _submitAndSet(abi.encodeCall(IVaultV2.addAdapter, (adapter)));
        _increaseCaps(abi.encode("this", adapter));
        _increaseCaps(abi.encode("collateralToken", address(collateralToken)));
        _increaseCaps(abi.encode("this/marketParams", adapter, marketParams));
        _increaseCaps(abi.encode("this/marketParams", adapter, vaultMarketParams));
        _increaseCaps(abi.encode("collateralToken", nativeMarketParams.collateralToken));
        _increaseCaps(abi.encode("this/marketParams", adapter, nativeMarketParams));
        vm.startPrank(allocator);
        vault.setMaxRate(MAX_MAX_RATE);
        publicAllocator.setIsActiveAdapter(address(vault), adapter, true);
        publicAllocator.setAbsoluteCap(address(vault), adapter, marketParams, type(uint128).max);
        publicAllocator.setAbsoluteCap(address(vault), adapter, nativeMarketParams, type(uint128).max);
        publicAllocator.setCanPullFromMarket(address(vault), adapter, vaultMarketParams, true);
        publicAllocator.setPenalty(address(vault), PENALTY);
        vm.stopPrank();

        deal(address(loanToken), depositor, VAULT_ASSETS);
        vm.startPrank(depositor);
        safeApprove(loanToken, address(vault), VAULT_ASSETS);
        vault.deposit(VAULT_ASSETS, depositor);
        vm.stopPrank();
        vm.prank(allocator);
        vault.allocate(adapter, abi.encode(vaultMarketParams), VAULT_ASSETS);

        bundles = new ZeroExLeverageBundlesV1(address(morpho), address(publicAllocator));
        vm.etch(bundles.ALLOWANCE_HOLDER(), address(new AllowanceHolderMock()).code);
        settler = new SettlerMock(AllowanceHolderMock(bundles.ALLOWANCE_HOLDER()));
        settler.setExactOutput(true);
        vm.prank(user);
        morpho.setAuthorization(address(bundles), true);
    }

    /// @dev The user brings 10 of collateral, and borrows to buy 10 more. The borrowed assets are reallocated from the vault's market.
    /// @dev The penalty of 0.12 is flash loaned, then repaid from the 12 borrowed.
    function testLever() public {
        PublicAllocations[] memory reallocations = new PublicAllocations[](1);
        reallocations[0] = PublicAllocations({
            vault: address(vault),
            adapter: adapter,
            marketParams: marketParams,
            fromIdle: false,
            sourceAdapter: adapter,
            sourceMarketParams: vaultMarketParams,
            assets: 12e18,
            penalty: PENALTY
        });
        bytes memory swapData = _swapData(address(loanToken), address(collateralToken), 11.88e18, 10e18);
        deal(address(collateralToken), user, 10e18);
        vm.startPrank(user);
        safeApprove(collateralToken, address(bundles), 10e18);
        bundles.zeroExLeverageBundlesV1Lever({
            marketParams: marketParams,
            collateralAssets: 10e18,
            loanAssets: 0,
            minReceived: 10e18,
            maxBorrowAssets: 12e18,
            swapData: swapData,
            maxLtv: 0.8e18,
            reallocations: reallocations,
            penaltyAssets: 0.12e18,
            deadline: block.timestamp,
            wrappedNative: address(0)
        });
        vm.stopPrank();
    }

    /// @dev Same as testLever, with the user's collateral sent as native tokens.
    /// @dev The only test of this file that sends native tokens: it is there to test the wrapping path.
    function testLeverNative() public {
        PublicAllocations[] memory reallocations = new PublicAllocations[](1);
        reallocations[0] = PublicAllocations({
            vault: address(vault),
            adapter: adapter,
            marketParams: nativeMarketParams,
            fromIdle: false,
            sourceAdapter: adapter,
            sourceMarketParams: vaultMarketParams,
            assets: 12e18,
            penalty: PENALTY
        });
        bytes memory swapData = _swapData(address(loanToken), nativeMarketParams.collateralToken, 11.88e18, 10e18);
        vm.deal(user, 10e18);
        vm.startPrank(user);
        WETHMock(nativeMarketParams.collateralToken).approve(address(bundles), 10e18);
        bundles.zeroExLeverageBundlesV1Lever{value: 10e18}({
            marketParams: nativeMarketParams,
            collateralAssets: 10e18,
            loanAssets: 0,
            minReceived: 10e18,
            maxBorrowAssets: 12e18,
            swapData: swapData,
            maxLtv: 0.8e18,
            reallocations: reallocations,
            penaltyAssets: 0.12e18,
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

    /// @dev The debt is of about 10.12.
    function testClose() public {
        testLever();
        bytes memory swapData = _swapData(address(collateralToken), address(loanToken), 10.2e18, 10.2e18);
        vm.prank(user);
        bundles.zeroExLeverageBundlesV1Close({
            marketParams: marketParams,
            maxSpent: 10.2e18,
            minReceived: 10.2e18,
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

    function _submitAndSet(bytes memory data) internal {
        vm.prank(curator);
        vault.submit(data);
        (bool success,) = address(vault).call(data);
        require(success);
    }

    function _increaseCaps(bytes memory idData) internal {
        _submitAndSet(abi.encodeCall(IVaultV2.increaseAbsoluteCap, (idData, type(uint128).max)));
        _submitAndSet(abi.encodeCall(IVaultV2.increaseRelativeCap, (idData, WAD)));
    }
}
