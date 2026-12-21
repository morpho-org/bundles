// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {Vm} from "../lib/forge-std/src/Test.sol";
import {Market, Offer, CollateralParams} from "../lib/vault-v2/lib/midnight/src/interfaces/IMidnight.sol";
import {IMidnight} from "../lib/vault-v2/lib/midnight/src/interfaces/IMidnight.sol";
import {UtilsLib} from "../lib/vault-v2/lib/midnight/src/libraries/UtilsLib.sol";
import {EventsLib} from "../lib/vault-v2/lib/midnight/src/libraries/EventsLib.sol";
import {TickLib} from "../lib/vault-v2/lib/midnight/src/libraries/TickLib.sol";
import {Log} from "../lib/vault-v2/lib/midnight/src/periphery/log/Log.sol";
import {
    CALLBACK_SUCCESS,
    WAD,
    ORACLE_PRICE_SCALE,
    DEFAULT_TICK_SPACING,
    maxSettlementFee
} from "../lib/vault-v2/lib/midnight/src/libraries/ConstantsLib.sol";
import {ITestToken, TokenTest} from "./helpers/TokenTest.sol";
import {Oracle} from "../lib/vault-v2/lib/midnight/test/helpers/Oracle.sol";
import {DummyRatifier} from "../lib/vault-v2/lib/midnight/test/helpers/DummyRatifier.sol";
import {IVaultV2} from "../lib/vault-v2/src/interfaces/IVaultV2.sol";
import {IVaultV2Factory} from "../lib/vault-v2/src/interfaces/IVaultV2Factory.sol";
import {MidnightAdapterBundlesV1} from "../src/midnight-adapter/MidnightAdapterBundlesV1.sol";
import {IMidnightAdapterBundlesV1, OfferFill} from "../src/midnight-adapter/interfaces/IMidnightAdapterBundlesV1.sol";
import {
    IMidnightAdapter,
    IMidnightAdapterBase
} from "../lib/vault-v2/src/adapters/midnight/interfaces/IMidnightAdapter.sol";
import {IMidnightAdapterFactory} from "../lib/vault-v2/src/adapters/midnight/interfaces/IMidnightAdapterFactory.sol";

/// @dev Ratifier that only accepts the data it was built with.
contract DataRatifier {
    bytes32 internal immutable expected;

    constructor(bytes memory data) {
        expected = keccak256(data);
    }

    function isRatified(Offer memory, bytes memory data, address) external view returns (bytes32) {
        return keccak256(data) == expected ? CALLBACK_SUCCESS : bytes32(0);
    }
}

/// @dev An adapter that names a real vault and does nothing on take.
contract FakeAdapter {
    address public parentVault;
    address public midnight;

    constructor(address _parentVault, address _midnight) {
        parentVault = _parentVault;
        midnight = _midnight;
    }

    function take(Offer memory, bytes calldata, uint256, bytes calldata) external pure returns (uint256, uint256) {
        return (0, 0);
    }
}

/// @dev A vault that says everyone is an allocator.
contract FakeVault {
    function isAllocator(address) external pure returns (bool) {
        return true;
    }
}

/// @dev Buyer callback of a buy offer: pays from its own balance and reports a funding bound, or reverts on it.
contract BoundedBuyCallback {
    uint256 public bound;
    bool public reverts;

    constructor(address token, address midnight, uint256 _bound, bool _reverts) {
        bound = _bound;
        reverts = _reverts;
        (bool success,) = token.call(abi.encodeWithSignature("approve(address,uint256)", midnight, type(uint256).max));
        require(success);
    }

    function buyerAssetsBound(bytes32, Market memory, address, bytes memory) external view returns (uint256) {
        require(!reverts, "no bound");
        return bound;
    }

    function onBuy(bytes32, Market memory, uint256, uint256, uint256, address, bytes memory)
        external
        pure
        returns (bytes32)
    {
        return CALLBACK_SUCCESS;
    }
}

/// @dev Deploys Midnight, a real Vault V2 with a real MidnightAdapter, and the bundle. Shared with the invariant test.
abstract contract MidnightAdapterBundlesV1Setup is TokenTest {
    using UtilsLib for uint256;

    uint256 internal constant VAULT_ASSETS = 1_000_000e18;
    uint256 internal constant OFFER_UNITS = 20_000e18;

    IMidnight internal midnight;
    IVaultV2Factory internal vaultFactory;
    IMidnightAdapterFactory internal adapterFactory;
    IVaultV2 internal vault;
    IMidnightAdapter internal adapter;
    MidnightAdapterBundlesV1 internal bundle;
    Log internal offerLog;
    ITestToken internal loanToken;
    ITestToken internal collateralToken;
    Oracle internal oracle;
    DummyRatifier internal dummyRatifier;

    address internal owner = makeAddr("owner");
    address internal curator = makeAddr("curator");
    address internal allocator = makeAddr("allocator");
    address internal sentinel = makeAddr("sentinel");
    address internal stranger = makeAddr("stranger");
    address internal borrower = makeAddr("borrower");
    address internal lender = makeAddr("lender");
    address internal depositor = makeAddr("depositor");

    Market internal market;
    bytes32 internal id;
    uint256 internal sellTick;
    uint256 internal buyTick;

    function setUp() public virtual {
        midnight = IMidnight(deployCode("Midnight"));
        dummyRatifier = new DummyRatifier();
        midnight.setFeeSetter(address(this));
        midnight.setTickSpacingSetter(address(this));
        midnight.enableLltv(0.77e18);
        midnight.enableLiquidationCursor(0.25e18);

        loanToken = deployToken("loan");
        collateralToken = deployToken("collat");
        oracle = new Oracle();

        // Settlement fees at their max, so the computed amounts exercise the fee.
        midnight.setFeeClaimer(makeAddr("feeClaimer"));
        for (uint256 i; i <= 6; i++) {
            midnight.setDefaultSettlementFee(address(loanToken), i, maxSettlementFee(i));
        }

        market.loanToken = address(loanToken);
        market.chainId = block.chainid;
        market.midnight = address(midnight);
        market.maturity = vm.getBlockTimestamp() + 30 days;
        market.collateralParams
            .push(
                CollateralParams({
                    token: address(collateralToken), lltv: 0.77e18, liquidationCursor: 0.25e18, oracle: address(oracle)
                })
            );
        id = midnight.touchMarket(market);
        sellTick = TickLib.priceToTick(0.98e18, DEFAULT_TICK_SPACING);
        buyTick = TickLib.priceToTick(0.99e18, DEFAULT_TICK_SPACING);

        vaultFactory = IVaultV2Factory(deployCode("VaultV2Factory.sol:VaultV2Factory"));
        adapterFactory = IMidnightAdapterFactory(
            deployCode("MidnightAdapterFactory.sol:MidnightAdapterFactory", abi.encode(address(midnight)))
        );
        offerLog = new Log();
        bundle = new MidnightAdapterBundlesV1(address(midnight), address(offerLog));
        assertEq(bundle.MIDNIGHT(), address(midnight));
        assertEq(bundle.LOG(), address(offerLog));

        (vault, adapter) = deployVaultWithAdapter(owner, curator, allocator, bytes32(0));
        submitAndExec(vault, abi.encodeCall(IVaultV2.setIsAllocator, (address(bundle), true)));
        vm.prank(owner);
        vault.setIsSentinel(sentinel, true);

        deal(address(loanToken), depositor, VAULT_ASSETS);
        vm.startPrank(depositor);
        safeApprove(loanToken, address(vault), VAULT_ASSETS);
        vault.deposit(VAULT_ASSETS, depositor);
        vm.stopPrank();

        // The borrower makes sell offers, the lender makes buy offers. Both use the DummyRatifier.
        vm.prank(borrower);
        midnight.setIsAuthorized(address(dummyRatifier), true, borrower);
        vm.prank(lender);
        midnight.setIsAuthorized(address(dummyRatifier), true, lender);
        collateralize(borrower, 2 * OFFER_UNITS);
        deal(address(loanToken), lender, type(uint128).max);
        vm.prank(lender);
        safeApprove(loanToken, address(midnight), type(uint256).max);
    }

    /// SETUP HELPERS ///

    /// @dev A real Vault V2 with a real MidnightAdapter, set up as in vault-v2's Midnight adapter integration test.
    function deployVaultWithAdapter(address _owner, address _curator, address _allocator, bytes32 salt)
        internal
        returns (IVaultV2 _vault, IMidnightAdapter _adapter)
    {
        _vault = IVaultV2(vaultFactory.createVaultV2(_owner, address(loanToken), salt));
        vm.prank(_owner);
        _vault.setCurator(_curator);
        // No duration caps: durations are empty.
        _adapter =
            IMidnightAdapter(adapterFactory.createMidnightAdapter(address(_vault), new uint256[](0), address(0), salt));

        submitAndExecAdapter(_adapter, abi.encodeCall(IMidnightAdapterBase.increaseMaxTtm, (365 days)));
        submitAndExecAdapter(_adapter, abi.encodeCall(IMidnightAdapterBase.increaseMaxMarkets, (10)));
        submitAndExec(_vault, abi.encodeCall(IVaultV2.addAdapter, (address(_adapter))));
        submitAndExec(_vault, abi.encodeCall(IVaultV2.setIsAllocator, (address(_adapter), true)));
        submitAndExec(_vault, abi.encodeCall(IVaultV2.setIsAllocator, (_allocator, true)));

        increaseCaps(_vault, abi.encode("this", address(_adapter)));
        increaseCaps(
            _vault,
            abi.encode(
                "collateralParams/rcfThreshold/liquidatorGate/enterGate",
                market.collateralParams,
                market.rcfThreshold,
                market.liquidatorGate,
                market.enterGate
            )
        );
        for (uint256 i; i < market.collateralParams.length; i++) {
            increaseCaps(_vault, abi.encode("collateralToken", market.collateralParams[i].token));
        }

        // The ids capped above are exactly the adapter's ids for the market.
        bytes32[] memory adapterIds = _adapter.ids(market);
        for (uint256 i; i < adapterIds.length; i++) {
            assertEq(_vault.absoluteCap(adapterIds[i]), type(uint128).max, "cap set");
        }
    }

    function submitAndExec(IVaultV2 _vault, bytes memory data) internal {
        vm.prank(_vault.curator());
        _vault.submit(data);
        (bool success, bytes memory returnData) = address(_vault).call(data);
        if (!success) {
            assembly ("memory-safe") {
                revert(add(32, returnData), mload(returnData))
            }
        }
    }

    function submitAndExecAdapter(IMidnightAdapter _adapter, bytes memory data) internal {
        vm.prank(IVaultV2(_adapter.parentVault()).curator());
        _adapter.submit(data);
        (bool success, bytes memory returnData) = address(_adapter).call(data);
        if (!success) {
            assembly ("memory-safe") {
                revert(add(32, returnData), mload(returnData))
            }
        }
    }

    function increaseCaps(IVaultV2 _vault, bytes memory idData) internal {
        submitAndExec(_vault, abi.encodeCall(IVaultV2.increaseAbsoluteCap, (idData, type(uint128).max)));
        submitAndExec(_vault, abi.encodeCall(IVaultV2.increaseRelativeCap, (idData, WAD)));
    }

    /// @dev Lets the adapter sell at any price, as in vault-v2's setUpRealVault.
    function relaxSaleGuardrails() internal {
        submitAndExecAdapter(adapter, abi.encodeCall(IMidnightAdapterBase.increaseMaxNetSellRate, (type(uint64).max)));
        submitAndExecAdapter(
            adapter, abi.encodeCall(IMidnightAdapterBase.increaseShortfallAllowance, (type(uint128).max))
        );
    }

    function collateralize(address _borrower, uint256 debt) internal {
        uint256 collateral =
            debt.mulDivUp(WAD, market.collateralParams[0].lltv).mulDivUp(ORACLE_PRICE_SCALE, oracle.price());
        deal(address(collateralToken), _borrower, collateral);
        vm.startPrank(_borrower);
        safeApprove(collateralToken, address(midnight), collateral);
        midnight.supplyCollateral(market, 0, collateral, _borrower);
        vm.stopPrank();
    }

    /// @dev A second borrower who owes `debt` units to the lender and can pay for a buy offer.
    function smallDebtor(uint256 debt) internal returns (address smallBorrower) {
        smallBorrower = makeAddr("smallBorrower");
        collateralize(smallBorrower, debt);
        vm.prank(smallBorrower);
        midnight.setIsAuthorized(address(dummyRatifier), true, smallBorrower);
        Offer memory offer = sellOffer(bytes32(uint256(72)));
        offer.maker = smallBorrower;
        offer.receiverIfMakerIsSeller = smallBorrower;
        vm.prank(lender);
        midnight.take(offer, "", debt, lender, address(0), address(0), "");
        deal(address(loanToken), smallBorrower, 2 * debt);
        vm.prank(smallBorrower);
        safeApprove(loanToken, address(midnight), type(uint256).max);
    }

    function sellOffer(bytes32 group) internal view returns (Offer memory offer) {
        offer.market = market;
        offer.buy = false;
        offer.maker = borrower;
        offer.start = vm.getBlockTimestamp();
        offer.expiry = market.maturity;
        offer.tick = sellTick;
        offer.group = group;
        offer.receiverIfMakerIsSeller = borrower;
        offer.ratifier = address(dummyRatifier);
        offer.maxUnits = uint128(OFFER_UNITS);
        offer.continuousFeeCap = type(uint256).max;
    }

    function buyOffer(bytes32 group) internal view returns (Offer memory offer) {
        offer.market = market;
        offer.buy = true;
        offer.maker = lender;
        offer.start = vm.getBlockTimestamp();
        offer.expiry = market.maturity;
        offer.tick = buyTick;
        offer.group = group;
        offer.ratifier = address(dummyRatifier);
        offer.maxUnits = uint128(OFFER_UNITS);
        offer.continuousFeeCap = type(uint256).max;
    }

    function twoSellFills(uint256 unitsEach) internal view returns (OfferFill[] memory fills) {
        fills = new OfferFill[](2);
        fills[0] = OfferFill({offer: sellOffer(bytes32(uint256(1))), ratifierData: "", units: unitsEach});
        fills[1] = OfferFill({offer: sellOffer(bytes32(uint256(2))), ratifierData: "", units: unitsEach});
    }

    function twoBuyFills(uint256 unitsEach) internal view returns (OfferFill[] memory fills) {
        fills = new OfferFill[](2);
        fills[0] = OfferFill({offer: buyOffer(bytes32(uint256(11))), ratifierData: "", units: unitsEach});
        fills[1] = OfferFill({offer: buyOffer(bytes32(uint256(12))), ratifierData: "", units: unitsEach});
    }

    /// CALL HELPERS ///

    function idleFunding(uint256 count) internal pure returns (bytes[] memory data) {
        data = new bytes[](count);
        for (uint256 i; i < count; i++) {
            data[i] = abi.encode(address(0), bytes(""), address(0));
        }
    }

    function buyWithAssets(address caller, uint256 targetBuyerAssets, uint256 maxBuyerPrice, OfferFill[] memory fills)
        internal
    {
        vm.prank(caller);
        bundle.midnightAdapterBundlesV1BuyWithAssetsTarget(
            address(adapter),
            market,
            targetBuyerAssets,
            0,
            maxBuyerPrice,
            fills,
            idleFunding(fills.length),
            type(uint256).max,
            vm.getBlockTimestamp()
        );
    }

    function creditOf(address user) internal view returns (uint256) {
        (uint128 userCredit,,) = midnight.updatePositionView(market, id, user);
        return userCredit;
    }

    struct TakeTotals {
        uint256 count;
        uint256 units;
        uint256 buyerAssets;
        uint256 sellerAssets;
    }

    /// @dev Sums Midnight's Take events in the recorded logs.
    /// @dev vm.recordLogs also records the logs of reverted sub-calls, so a take that the adapter rejected after
    /// Midnight emitted Take still shows up. Such events are left out by skipping offers whose group is unconsumed.
    /// This assumes every recorded take of a group either all succeeded or all reverted, as in these tests.
    function sumTakeEvents() internal view returns (TakeTotals memory totals) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(midnight) || logs[i].topics[0] != EventsLib.Take.selector) continue;
            // Static head words of the event data: group is the 4th, units, buyerAssets and sellerAssets the 7th to 9th.
            bytes memory data = logs[i].data;
            bytes32 group = bytes32(word(data, 3));
            uint256 units = word(data, 6);
            uint256 buyerAssets = word(data, 7);
            uint256 sellerAssets = word(data, 8);
            address maker = address(uint160(uint256(logs[i].topics[2])));
            if (midnight.consumed(maker, group) == 0) continue;
            totals.count++;
            totals.units += units;
            totals.buyerAssets += buyerAssets;
            totals.sellerAssets += sellerAssets;
        }
    }

    struct TakeRecord {
        bytes32 group;
        uint256 units;
        uint256 buyerAssets;
        uint256 sellerAssets;
    }

    /// @dev Midnight's Take events in the recorded logs, in order, with the same filter as sumTakeEvents.
    function recordedTakes() internal view returns (TakeRecord[] memory takes) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        takes = new TakeRecord[](logs.length);
        uint256 n;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter != address(midnight) || logs[i].topics[0] != EventsLib.Take.selector) continue;
            bytes memory data = logs[i].data;
            bytes32 group = bytes32(word(data, 3));
            if (midnight.consumed(address(uint160(uint256(logs[i].topics[2]))), group) == 0) continue;
            takes[n++] = TakeRecord(group, word(data, 6), word(data, 7), word(data, 8));
        }
        assembly ("memory-safe") {
            mstore(takes, n)
        }
    }

    /// @dev Returns the i-th 32-byte word of data.
    function word(bytes memory data, uint256 i) internal pure returns (uint256 value) {
        assembly ("memory-safe") {
            value := mload(add(add(data, 32), mul(i, 32)))
        }
    }

    function assertBundleHoldsNothing() internal view {
        assertEq(loanToken.balanceOf(address(bundle)), 0, "bundle loan balance");
        assertEq(collateralToken.balanceOf(address(bundle)), 0, "bundle collateral balance");
        assertEq(loanToken.allowance(address(bundle), address(midnight)), 0, "bundle allowance midnight");
        assertEq(loanToken.allowance(address(bundle), address(adapter)), 0, "bundle allowance adapter");
        (uint128 bundleCredit,,) = midnight.updatePositionView(market, id, address(bundle));
        assertEq(bundleCredit, 0, "bundle credit");
        assertEq(midnight.debt(id, address(bundle)), 0, "bundle debt");
    }
}

contract MidnightAdapterBundlesV1Test is MidnightAdapterBundlesV1Setup {
    using UtilsLib for uint256;

    /// MILESTONE 1: BUY WITH ASSETS TARGET ACROSS TWO OFFERS ///

    function expectMarketOrder() internal {
        vm.expectEmit(address(bundle));
        emit IMidnightAdapterBundlesV1.MarketOrder(address(adapter), allocator);
    }

    function testBuyWithAssetsTargetTwoOffers() public {
        // 10k units per offer at ~0.98: 15k assets needs the whole first offer and part of the second.
        uint256 targetBuyerAssets = 15_000e18;
        OfferFill[] memory fills = twoSellFills(10_000e18);

        uint256 creditBefore = creditOf(address(adapter));
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));

        expectMarketOrder();
        vm.recordLogs();
        buyWithAssets(allocator, targetBuyerAssets, type(uint128).max, fills);
        TakeTotals memory totals = sumTakeEvents();

        uint256 creditGained = creditOf(address(adapter)) - creditBefore;
        assertEq(totals.count, 2, "two takes");
        assertEq(creditGained, totals.units, "credit gained = units taken");
        assertGt(creditGained, targetBuyerAssets, "bought below face value");
        assertEq(vaultBalanceBefore - loanToken.balanceOf(address(vault)), targetBuyerAssets, "vault spent target");
        // The bundle's computed buyer assets equal Midnight's: the target is met exactly, and Midnight's events add up
        // to the same amount.
        assertEq(totals.buyerAssets, targetBuyerAssets, "computed buyer assets = sum of Take events");
        assertBundleHoldsNothing();
    }

    /// ACCESS ///

    function testBuyUnauthorizedSentinel() public {
        vm.expectRevert(IMidnightAdapterBundlesV1.Unauthorized.selector);
        buyWithAssets(sentinel, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
    }

    function testBuyUnauthorizedCurator() public {
        vm.expectRevert(IMidnightAdapterBundlesV1.Unauthorized.selector);
        buyWithAssets(curator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
    }

    function testBuyUnauthorizedAllocatorOfOtherVault() public {
        address otherAllocator = makeAddr("otherAllocator");
        (IVaultV2 otherVault,) = deployVaultWithAdapter(owner, curator, otherAllocator, bytes32(uint256(1)));
        submitAndExec(otherVault, abi.encodeCall(IVaultV2.setIsAllocator, (address(bundle), true)));
        assertTrue(otherVault.isAllocator(otherAllocator));

        vm.expectRevert(IMidnightAdapterBundlesV1.Unauthorized.selector);
        buyWithAssets(otherAllocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
    }

    /// SKIPPING AND FINAL CHECKS ///

    function testBuySkipsConsumedFirstOffer() public {
        OfferFill[] memory fills = twoSellFills(OFFER_UNITS);
        vm.prank(borrower);
        midnight.setConsumed(fills[0].offer.group, type(uint128).max, borrower);

        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));
        vm.recordLogs();
        buyWithAssets(allocator, 15_000e18, type(uint128).max, fills);
        TakeTotals memory totals = sumTakeEvents();

        assertEq(totals.count, 1, "one take");
        assertEq(totals.buyerAssets, 15_000e18, "event buyer assets");
        assertEq(midnight.consumed(borrower, fills[1].offer.group), totals.units, "filled from second offer");
        assertEq(vaultBalanceBefore - loanToken.balanceOf(address(vault)), 15_000e18, "vault spent target");
    }

    function testBuySkipsRevertingFirstOffer() public {
        OfferFill[] memory fills = twoSellFills(OFFER_UNITS);
        // The adapter rejects a take whose maker has not authorized the ratifier: Midnight reverts.
        fills[0].offer.ratifier = makeAddr("unauthorizedRatifier");

        vm.recordLogs();
        buyWithAssets(allocator, 15_000e18, type(uint128).max, fills);
        TakeTotals memory totals = sumTakeEvents();
        assertEq(totals.count, 1, "one take");
        assertEq(totals.buyerAssets, 15_000e18, "event buyer assets");
    }

    function testBuyOutOfOffers() public {
        // Two offers of 10k units each at ~0.98 cannot absorb 30k assets.
        vm.expectRevert(IMidnightAdapterBundlesV1.OutOfOffers.selector);
        buyWithAssets(allocator, 30_000e18, type(uint128).max, twoSellFills(10_000e18));
    }

    function testBuyWithAssetsTargetBuyerPriceTooHigh() public {
        vm.expectRevert(IMidnightAdapterBundlesV1.BuyerPriceTooHigh.selector);
        buyWithAssets(allocator, 15_000e18, 0.5e18, twoSellFills(10_000e18));
    }

    function testBundleNotAllocatorEveryTakeRejected() public {
        submitAndExec(vault, abi.encodeCall(IVaultV2.setIsAllocator, (address(bundle), false)));
        assertTrue(vault.isAllocator(allocator));

        vm.expectRevert(IMidnightAdapterBundlesV1.OutOfOffers.selector);
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
    }

    /// TARGET ///

    /// @dev Once the target is met, no further offer is touched: the adapter is called once although two offers
    /// were passed. An extra call would run the next maker's ratifier and callbacks for nothing.
    function testStopsAtTheTargetOnBuys() public {
        vm.expectCall(address(adapter), abi.encodeWithSelector(IMidnightAdapterBase.take.selector), 2);
        callEntry(0, allocator, vm.getBlockTimestamp(), rightSide(0));
        callEntry(1, allocator, vm.getBlockTimestamp(), rightSide(1));
    }

    function testStopsAtTheTargetOnSells() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();

        vm.expectCall(address(adapter), abi.encodeWithSelector(IMidnightAdapterBase.take.selector), 2);
        callEntry(2, allocator, vm.getBlockTimestamp(), rightSide(2));
        callEntry(3, allocator, vm.getBlockTimestamp(), rightSide(3));
    }

    /// SELL ///

    function testSellWithUnitsTargetFullExitAfterBuy() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        uint256 credit = creditOf(address(adapter));
        assertGt(credit, 0, "credit after buy");

        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, type(uint256).max, 0, 0, twoBuyFills(10_000e18), vm.getBlockTimestamp()
        );
        TakeTotals memory totals = sumTakeEvents();

        // Check the average price against the sum of Midnight's Take events.
        vm.revertToState(snapshot);
        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.SellerPriceTooLow.selector);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter),
            market,
            type(uint256).max,
            0,
            totals.sellerAssets.mulDivDown(WAD, credit) + 1,
            twoBuyFills(10_000e18),
            vm.getBlockTimestamp()
        );
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter),
            market,
            type(uint256).max,
            0,
            totals.sellerAssets.mulDivDown(WAD, credit),
            twoBuyFills(10_000e18),
            vm.getBlockTimestamp()
        );

        assertEq(totals.count, 2, "two takes");
        assertEq(totals.units, credit, "sold all credit");
        assertEq(creditOf(address(adapter)), 0, "no credit left");
        assertEq(
            loanToken.balanceOf(address(vault)) - vaultBalanceBefore, totals.sellerAssets, "vault received proceeds"
        );
        assertBundleHoldsNothing();
    }

    function testSellWithUnitsTargetSellerPriceTooLow() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        uint256 credit = creditOf(address(adapter));

        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.SellerPriceTooLow.selector);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, credit, 0, WAD, twoBuyFills(10_000e18), vm.getBlockTimestamp()
        );
    }

    function testSellRejectedByDefaultGuardrails() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        // maxNetSellRate is 0 by default: a sale below face value is rejected by the adapter and skipped.
        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.OutOfOffers.selector);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, type(uint256).max, 0, 0, twoBuyFills(10_000e18), vm.getBlockTimestamp()
        );
    }

    function testSellWithAssetsTarget() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        uint256 creditBefore = creditOf(address(adapter));
        uint256 targetSellerAssets = 12_000e18;

        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));
        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, targetSellerAssets, 0, 0, twoBuyFills(10_000e18), vm.getBlockTimestamp()
        );
        TakeTotals memory totals = sumTakeEvents();

        assertEq(totals.count, 2, "two takes");
        assertEq(totals.sellerAssets, targetSellerAssets, "computed seller assets = sum of Take events");
        assertEq(loanToken.balanceOf(address(vault)) - vaultBalanceBefore, targetSellerAssets, "vault received");
        assertEq(creditBefore - creditOf(address(adapter)), totals.units, "credit sold");
        assertBundleHoldsNothing();
    }

    function testSellWithAssetsTargetSellerPriceTooLow() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();

        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.SellerPriceTooLow.selector);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, 12_000e18, 0, WAD, twoBuyFills(10_000e18), vm.getBlockTimestamp()
        );
    }

    /// BUY WITH UNITS TARGET ///

    function testBuyWithUnitsTarget() public {
        uint256 targetUnits = 15_000e18;
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));

        uint256 snapshot = vm.snapshotState();
        expectMarketOrder();
        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
            address(adapter),
            market,
            targetUnits,
            0,
            WAD,
            twoSellFills(10_000e18),
            idleFunding(2),
            type(uint256).max,
            vm.getBlockTimestamp()
        );
        TakeTotals memory totals = sumTakeEvents();

        // Check the rounded average price against the sum of the Take events.
        vm.revertToState(snapshot);
        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.BuyerPriceTooHigh.selector);
        bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
            address(adapter),
            market,
            targetUnits,
            0,
            totals.buyerAssets.mulDivUp(WAD, targetUnits) - 1,
            twoSellFills(10_000e18),
            idleFunding(2),
            type(uint256).max,
            vm.getBlockTimestamp()
        );
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
            address(adapter),
            market,
            targetUnits,
            0,
            totals.buyerAssets.mulDivUp(WAD, targetUnits),
            twoSellFills(10_000e18),
            idleFunding(2),
            type(uint256).max,
            vm.getBlockTimestamp()
        );

        assertEq(totals.count, 2, "two takes");
        assertEq(totals.units, targetUnits, "units");
        assertEq(creditOf(address(adapter)), targetUnits, "credit");
        assertEq(vaultBalanceBefore - loanToken.balanceOf(address(vault)), totals.buyerAssets, "vault spent");
        assertBundleHoldsNothing();
    }

    function testBuyWithUnitsTargetBuyerPriceTooHigh() public {
        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.BuyerPriceTooHigh.selector);
        bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
            address(adapter),
            market,
            15_000e18,
            0,
            0.95e18,
            twoSellFills(10_000e18),
            idleFunding(2),
            type(uint256).max,
            vm.getBlockTimestamp()
        );
    }

    /// FUZZ ///

    function testBuyWithAssetsTargetFuzz(uint256 targetBuyerAssets, uint256 unitsFirst) public {
        unitsFirst = bound(unitsFirst, 1, OFFER_UNITS);
        // The second offer can absorb the rest: at most OFFER_UNITS units at a buyer price below 1.
        targetBuyerAssets = bound(targetBuyerAssets, 1e6, OFFER_UNITS * 9 / 10);
        OfferFill[] memory fills = twoSellFills(OFFER_UNITS);
        fills[0].units = unitsFirst;

        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));
        vm.recordLogs();
        buyWithAssets(allocator, targetBuyerAssets, type(uint128).max, fills);
        TakeTotals memory totals = sumTakeEvents();

        assertEq(totals.buyerAssets, targetBuyerAssets, "computed buyer assets = sum of Take events");
        assertEq(vaultBalanceBefore - loanToken.balanceOf(address(vault)), targetBuyerAssets, "vault spent target");
        assertEq(creditOf(address(adapter)), totals.units, "credit");
        assertBundleHoldsNothing();
    }

    function testSellWithUnitsTargetFuzz(uint256 buyAssets, uint256 sellUnits) public {
        buyAssets = bound(buyAssets, 1e6, OFFER_UNITS * 9 / 10);
        buyWithAssets(allocator, buyAssets, type(uint128).max, twoSellFills(OFFER_UNITS));
        relaxSaleGuardrails();
        uint256 credit = creditOf(address(adapter));
        // A sale too small to pay out a single asset is rejected by the adapter's maxNetSellRate check.
        sellUnits = bound(sellUnits, 1e6, credit);
        // The same holds for what spills past the first offer (OFFER_UNITS / 2 units): leave out tiny spills.
        vm.assume(sellUnits <= OFFER_UNITS / 2 || sellUnits - OFFER_UNITS / 2 >= 1e6);

        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));
        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, sellUnits, 0, 0, twoBuyFills(OFFER_UNITS / 2), vm.getBlockTimestamp()
        );
        TakeTotals memory totals = sumTakeEvents();

        assertEq(totals.units, sellUnits, "units sold");
        assertEq(creditOf(address(adapter)), credit - sellUnits, "credit left");
        assertEq(
            loanToken.balanceOf(address(vault)) - vaultBalanceBefore, totals.sellerAssets, "vault received proceeds"
        );
        assertBundleHoldsNothing();
    }

    function testSellWithAssetsTargetFuzz(uint256 buyAssets, uint256 targetSellerAssets) public {
        buyAssets = bound(buyAssets, 1e18, OFFER_UNITS * 9 / 10);
        buyWithAssets(allocator, buyAssets, type(uint128).max, twoSellFills(OFFER_UNITS));
        relaxSaleGuardrails();
        uint256 credit = creditOf(address(adapter));
        // Stay below what the credit can fetch at the buy offers' seller price (< 0.99).
        targetSellerAssets = bound(targetSellerAssets, 1e6, credit * 98 / 100);

        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));
        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, targetSellerAssets, 0, 0, twoBuyFills(OFFER_UNITS / 2), vm.getBlockTimestamp()
        );
        TakeTotals memory totals = sumTakeEvents();

        assertEq(totals.sellerAssets, targetSellerAssets, "computed seller assets = sum of Take events");
        assertEq(loanToken.balanceOf(address(vault)) - vaultBalanceBefore, targetSellerAssets, "vault received");
        assertEq(creditOf(address(adapter)), credit - totals.units, "credit left");
        assertBundleHoldsNothing();
    }

    /// GUARDRAIL HELPERS ///

    function tickAt(uint256 price) internal pure returns (uint256) {
        return TickLib.priceToTick(price, DEFAULT_TICK_SPACING);
    }

    function sellFillAt(bytes32 group, uint256 price, uint256 units) internal view returns (OfferFill memory fill) {
        fill.offer = sellOffer(group);
        fill.offer.tick = tickAt(price);
        fill.units = units;
    }

    function buyFillAt(bytes32 group, uint256 price, uint256 units) internal view returns (OfferFill memory fill) {
        fill.offer = buyOffer(group);
        fill.offer.tick = tickAt(price);
        fill.units = units;
    }

    function pair(OfferFill memory a, OfferFill memory b) internal pure returns (OfferFill[] memory fills) {
        fills = new OfferFill[](2);
        fills[0] = a;
        fills[1] = b;
    }

    function sellWithUnits(uint256 targetUnits, OfferFill[] memory fills) internal {
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, targetUnits, 0, 0, fills, vm.getBlockTimestamp()
        );
    }

    /// @dev The first offer (at 0.5) needs about twice the units of the second (at 0.98) for the same assets.
    function assertBuyFilledFromSecondOnly(OfferFill[] memory fills, uint256 targetBuyerAssets) internal {
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));
        vm.recordLogs();
        buyWithAssets(allocator, targetBuyerAssets, type(uint128).max, fills);
        TakeTotals memory totals = sumTakeEvents();

        assertEq(totals.count, 1, "one take");
        assertEq(midnight.consumed(borrower, fills[0].offer.group), 0, "first offer skipped");
        assertEq(midnight.consumed(borrower, fills[1].offer.group), totals.units, "filled from second offer");
        assertEq(totals.buyerAssets, targetBuyerAssets, "event buyer assets");
        assertEq(vaultBalanceBefore - loanToken.balanceOf(address(vault)), targetBuyerAssets, "vault spent target");
        assertBundleHoldsNothing();
    }

    /// BUY GUARDRAILS ///

    function testBuySkipsAbsoluteCapExceeded() public {
        vm.prank(curator);
        vault.decreaseAbsoluteCap(abi.encode("this", address(adapter)), 6_000e18);
        // 5k assets: ~10k units at 0.5 (over the cap), ~5.1k units at 0.98 (under it).
        OfferFill[] memory fills = pair(
            sellFillAt(bytes32(uint256(1)), 0.5e18, OFFER_UNITS), sellFillAt(bytes32(uint256(2)), 0.98e18, OFFER_UNITS)
        );
        assertBuyFilledFromSecondOnly(fills, 5_000e18);
        assertLe(creditOf(address(adapter)), 6_000e18, "within cap");
    }

    function testBuySkipsRelativeCapExceeded() public {
        vm.prank(curator);
        vault.decreaseRelativeCap(abi.encode("this", address(adapter)), 0.006e18);
        // The relative cap is 0.6% of the vault's 1M total assets: 6k units, as in the absolute cap test.
        OfferFill[] memory fills = pair(
            sellFillAt(bytes32(uint256(1)), 0.5e18, OFFER_UNITS), sellFillAt(bytes32(uint256(2)), 0.98e18, OFFER_UNITS)
        );
        assertBuyFilledFromSecondOnly(fills, 5_000e18);
    }

    function testBuySkipsMinNetBuyRate() public {
        // About 3.2% a year. At 0.999 over 30 days the net rate is far below it, at 0.98 it is far above it.
        vm.prank(curator);
        adapter.increaseMinNetBuyRate(1e9);
        OfferFill[] memory fills = pair(
            sellFillAt(bytes32(uint256(1)), 0.999e18, OFFER_UNITS),
            sellFillAt(bytes32(uint256(2)), 0.98e18, OFFER_UNITS)
        );
        assertBuyFilledFromSecondOnly(fills, 5_000e18);
    }

    /// @dev maxTtm is checked against the market's maturity, and every offer of an order is on the same market, so it
    /// rejects every offer: the order reverts OutOfOffers.
    function testBuyMaxTtmRejectsEveryOffer() public {
        vm.prank(curator);
        adapter.decreaseMaxTtm(1 days);
        vm.expectRevert(IMidnightAdapterBundlesV1.OutOfOffers.selector);
        buyWithAssets(allocator, 5_000e18, type(uint128).max, twoSellFills(OFFER_UNITS));
    }

    /// @dev forceSellable is per market, so it rejects every offer of an order: the order reverts OutOfOffers.
    function testBuyForceSellableRejectsEveryOffer() public {
        submitAndExecAdapter(adapter, abi.encodeCall(IMidnightAdapterBase.setForceSellable, (id)));
        vm.expectRevert(IMidnightAdapterBundlesV1.OutOfOffers.selector);
        buyWithAssets(allocator, 5_000e18, type(uint128).max, twoSellFills(OFFER_UNITS));
    }

    /// @dev forceRemove is per market, so it rejects every offer of an order: the order reverts OutOfOffers.
    function testBuyForceRemovedRejectsEveryOffer() public {
        submitAndExecAdapter(adapter, abi.encodeCall(IMidnightAdapterBase.forceRemove, (id)));
        vm.expectRevert(IMidnightAdapterBundlesV1.OutOfOffers.selector);
        buyWithAssets(allocator, 5_000e18, type(uint128).max, twoSellFills(OFFER_UNITS));
    }

    /// SELL GUARDRAILS ///

    function testSellSkipsMaxNetSellRate() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        // About 31% a year: over 30 days, sales must pay at least ~0.975 per unit.
        submitAndExecAdapter(adapter, abi.encodeCall(IMidnightAdapterBase.increaseMaxNetSellRate, (1e10)));
        OfferFill[] memory fills = pair(
            buyFillAt(bytes32(uint256(11)), 0.9e18, OFFER_UNITS), buyFillAt(bytes32(uint256(12)), 0.99e18, OFFER_UNITS)
        );

        uint256 creditBefore = creditOf(address(adapter));
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));
        vm.recordLogs();
        sellWithUnits(5_000e18, fills);
        TakeTotals memory totals = sumTakeEvents();

        assertEq(totals.count, 1, "one take");
        assertEq(midnight.consumed(lender, fills[0].offer.group), 0, "first offer skipped");
        assertEq(midnight.consumed(lender, fills[1].offer.group), 5_000e18, "filled from second offer");
        assertEq(creditBefore - creditOf(address(adapter)), 5_000e18, "credit sold");
        assertEq(loanToken.balanceOf(address(vault)) - vaultBalanceBefore, totals.sellerAssets, "vault received");
    }

    function testSellShortfallAllowanceExhaustedMidOrder() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        submitAndExecAdapter(adapter, abi.encodeCall(IMidnightAdapterBase.increaseMaxNetSellRate, (type(uint64).max)));
        // Selling 2k units bought at ~0.98 for ~0.9 costs a shortfall of ~160: the budget covers one such sale.
        submitAndExecAdapter(adapter, abi.encodeCall(IMidnightAdapterBase.increaseShortfallAllowance, (200e18)));
        OfferFill[] memory cheap =
            pair(buyFillAt(bytes32(uint256(11)), 0.9e18, 2_000e18), buyFillAt(bytes32(uint256(12)), 0.9e18, 2_000e18));

        // A units target above the first fill: the first take uses the budget, the second is rejected.
        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.OutOfOffers.selector);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, 4_000e18, 0, 0, cheap, vm.getBlockTimestamp()
        );

        // Same order with a third offer at 0.99: the second offer is skipped mid-order and the third fills the rest.
        OfferFill[] memory fills = new OfferFill[](3);
        fills[0] = cheap[0];
        fills[1] = cheap[1];
        fills[2] = buyFillAt(bytes32(uint256(13)), 0.99e18, 2_000e18);
        vm.recordLogs();
        sellWithUnits(4_000e18, fills);
        TakeTotals memory totals = sumTakeEvents();

        assertEq(totals.count, 2, "two takes");
        assertEq(midnight.consumed(lender, fills[0].offer.group), 2_000e18, "first offer filled");
        assertEq(midnight.consumed(lender, fills[1].offer.group), 0, "second offer skipped");
        assertEq(midnight.consumed(lender, fills[2].offer.group), 2_000e18, "third offer filled");
        assertLt(adapter.shortfallAllowance(), 200e18 - 100e18, "budget mostly used");
    }

    /// FUNDING FROM ANOTHER SOURCE ///

    /// @dev The first fill uses idle assets and the second uses repaid credit in the 1-day market.
    function testBuyFundedFromIdleAndAdapterCreditInAnotherMarket() public {
        Market memory fundingMarket = market;
        fundingMarket.maturity = vm.getBlockTimestamp() + 1 days;
        bytes32 fundingId = midnight.touchMarket(fundingMarket);
        uint256 collateral = OFFER_UNITS.mulDivUp(WAD, market.collateralParams[0].lltv);
        deal(address(collateralToken), borrower, collateral);
        vm.startPrank(borrower);
        safeApprove(collateralToken, address(midnight), collateral);
        midnight.supplyCollateral(fundingMarket, 0, collateral, borrower);
        vm.stopPrank();

        // Buy credit in the funding market through the bundle.
        Offer memory fundingOffer = sellOffer(bytes32(uint256(21)));
        fundingOffer.market = fundingMarket;
        fundingOffer.expiry = fundingMarket.maturity;
        OfferFill[] memory fundingFills = new OfferFill[](1);
        fundingFills[0] = OfferFill({offer: fundingOffer, ratifierData: "", units: OFFER_UNITS});
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1BuyWithAssetsTarget(
            address(adapter),
            fundingMarket,
            10_000e18,
            0,
            type(uint128).max,
            fundingFills,
            idleFunding(fundingFills.length),
            type(uint256).max,
            vm.getBlockTimestamp()
        );

        // The borrower repays after maturity, so the adapter's credit there becomes withdrawable.
        vm.warp(fundingMarket.maturity + 1);
        uint256 debt = midnight.debt(fundingId, borrower);
        deal(address(loanToken), borrower, debt);
        vm.startPrank(borrower);
        safeApprove(loanToken, address(midnight), debt);
        midnight.repay(fundingMarket, debt, borrower, address(0), "");
        vm.stopPrank();

        (uint128 fundingCreditBefore,,) = midnight.updatePositionView(fundingMarket, fundingId, address(adapter));
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));
        uint256 targetBuyerAssets = 5_000e18;
        bytes[] memory funding = idleFunding(2);
        funding[1] = abi.encode(address(adapter), abi.encode(fundingMarket), address(0));

        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1BuyWithAssetsTarget(
            address(adapter),
            market,
            targetBuyerAssets,
            0,
            type(uint128).max,
            twoSellFills(3_000e18),
            funding,
            type(uint256).max,
            vm.getBlockTimestamp()
        );
        TakeTotals memory totals = sumTakeEvents();

        (uint128 fundingCreditAfter,,) = midnight.updatePositionView(fundingMarket, fundingId, address(adapter));
        assertEq(totals.buyerAssets, targetBuyerAssets, "event buyer assets");
        uint256 fromCredit = fundingCreditBefore - fundingCreditAfter;
        uint256 fromIdle = vaultBalanceBefore - loanToken.balanceOf(address(vault));
        assertGt(fromIdle, fromCredit, "larger first fill uses idle assets");
        assertGt(fromCredit, 0, "second fill uses repaid credit");
        assertEq(fromIdle + fromCredit, targetBuyerAssets);
        assertEq(creditOf(address(adapter)), totals.units, "credit bought");
        assertBundleHoldsNothing();
    }

    /// WITHDRAW FIRST ///

    /// @dev The borrower repays `units`, which makes that much credit withdrawable in the market.
    function repayFromBorrower(uint256 units) internal {
        deal(address(loanToken), borrower, units);
        vm.startPrank(borrower);
        safeApprove(loanToken, address(midnight), units);
        midnight.repay(market, units, borrower, address(0), "");
        vm.stopPrank();
        assertEq(midnight.withdrawable(id), units, "withdrawable");
    }

    function testSellAllLeavesOneUnitWhenLastTakeRoundsToZero() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        uint256 credit = creditOf(address(adapter));
        repayFromBorrower(credit - 1);
        uint256 balanceBefore = loanToken.balanceOf(address(vault));
        OfferFill[] memory fills = twoBuyFills(1);

        vm.startPrank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.OutOfOffers.selector);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, type(uint256).max, 0, WAD, fills, vm.getBlockTimestamp()
        );
        vm.expectRevert(IMidnightAdapterBundlesV1.SellerPriceTooLow.selector);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, type(uint256).max, 1, WAD + 1, fills, vm.getBlockTimestamp()
        );
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, type(uint256).max, 1, WAD, fills, vm.getBlockTimestamp()
        );
        vm.stopPrank();
        assertEq(creditOf(address(adapter)), 1);
        assertEq(loanToken.balanceOf(address(vault)) - balanceBefore, credit - 1);
    }

    function testPartialSellChecksMinSellerPrice() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        repayFromBorrower(4_000e18);
        OfferFill[] memory fills = new OfferFill[](0);

        vm.startPrank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.OutOfOffers.selector);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, 8_000e18, 4_000e18 - 1, WAD, fills, vm.getBlockTimestamp()
        );
        vm.expectRevert(IMidnightAdapterBundlesV1.SellerPriceTooLow.selector);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, 8_000e18, 4_000e18, WAD + 1, fills, vm.getBlockTimestamp()
        );
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, 8_000e18, 4_000e18, WAD, fills, vm.getBlockTimestamp()
        );
        vm.stopPrank();
        assertEq(midnight.withdrawable(id), 0);
    }

    function testPartialBuyChecksMaxBuyerPrice() public {
        OfferFill[] memory fills = twoSellFills(5_000e18);
        vm.startPrank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.BuyerPriceTooHigh.selector);
        bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
            address(adapter),
            market,
            20_000e18,
            10_000e18,
            0.75e18,
            fills,
            idleFunding(2),
            type(uint256).max,
            vm.getBlockTimestamp()
        );
        bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
            address(adapter),
            market,
            20_000e18,
            10_000e18,
            type(uint128).max,
            fills,
            idleFunding(2),
            type(uint256).max,
            vm.getBlockTimestamp()
        );
        vm.stopPrank();
        assertEq(creditOf(address(adapter)), 10_000e18);
    }

    function testPartialBuyWithAssetsTargetChecksMaxBuyerPrice() public {
        OfferFill[] memory fills = twoSellFills(5_000e18);
        vm.startPrank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.BuyerPriceTooHigh.selector);
        bundle.midnightAdapterBundlesV1BuyWithAssetsTarget(
            address(adapter),
            market,
            15_000e18,
            6_000e18,
            0.75e18,
            fills,
            idleFunding(2),
            type(uint256).max,
            vm.getBlockTimestamp()
        );
        bundle.midnightAdapterBundlesV1BuyWithAssetsTarget(
            address(adapter),
            market,
            15_000e18,
            6_000e18,
            WAD,
            fills,
            idleFunding(2),
            type(uint256).max,
            vm.getBlockTimestamp()
        );
        vm.stopPrank();
        assertEq(creditOf(address(adapter)), 10_000e18);
    }

    function testSellWithUnitsTargetWithdrawsRepaidCreditFirst() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        repayFromBorrower(4_000e18);
        uint256 creditBefore = creditOf(address(adapter));
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));

        vm.recordLogs();
        sellWithUnits(10_000e18, twoBuyFills(10_000e18));
        TakeTotals memory totals = sumTakeEvents();

        assertEq(midnight.withdrawable(id), 0, "all repaid credit withdrawn");
        assertEq(totals.units, 6_000e18, "only the rest is sold to offers");
        assertEq(creditBefore - creditOf(address(adapter)), 10_000e18, "credit down by the target");
        assertEq(
            loanToken.balanceOf(address(vault)) - vaultBalanceBefore,
            4_000e18 + totals.sellerAssets,
            "vault received the withdrawal at par plus the sale"
        );
        assertBundleHoldsNothing();
    }

    function testSellWithAssetsTargetWithdrawsRepaidCreditFirst() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        repayFromBorrower(4_000e18);
        uint256 creditBefore = creditOf(address(adapter));
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));

        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, 9_000e18, 0, 0, twoBuyFills(10_000e18), vm.getBlockTimestamp()
        );
        TakeTotals memory totals = sumTakeEvents();

        assertEq(midnight.withdrawable(id), 0, "all repaid credit withdrawn");
        assertEq(totals.sellerAssets, 5_000e18, "only the rest is sold to offers");
        assertEq(loanToken.balanceOf(address(vault)) - vaultBalanceBefore, 9_000e18, "vault received the target");
        assertEq(creditBefore - creditOf(address(adapter)), 4_000e18 + totals.units, "credit withdrawn and sold");
        assertBundleHoldsNothing();
    }

    function testSellWithAssetsTargetCapsLastFillAtRemainingCredit() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        repayFromBorrower(4_000e18);
        uint256 creditBefore = creditOf(address(adapter));
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));

        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, creditBefore, 1_000e18, 0, twoBuyFills(10_000e18), vm.getBlockTimestamp()
        );
        TakeTotals memory totals = sumTakeEvents();

        assertEq(totals.units, creditBefore - 4_000e18, "sold all credit left after withdrawal");
        assertEq(creditOf(address(adapter)), 0, "no unsold credit");
        assertEq(loanToken.balanceOf(address(vault)) - vaultBalanceBefore, 4_000e18 + totals.sellerAssets);
        assertBundleHoldsNothing();
    }

    /// @dev When the repaid credit covers the target, no offer is taken, even if offers are given.
    function testSellWithdrawableAboveTargetTakesNoOffer() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        repayFromBorrower(4_000e18);
        uint256 creditBefore = creditOf(address(adapter));
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));

        vm.recordLogs();
        sellWithUnits(3_000e18, twoBuyFills(10_000e18));

        assertEq(sumTakeEvents().count, 0, "no take");
        assertEq(midnight.withdrawable(id), 1_000e18, "the rest stays withdrawable");
        assertEq(creditBefore - creditOf(address(adapter)), 3_000e18, "credit down by the target");
        assertEq(loanToken.balanceOf(address(vault)) - vaultBalanceBefore, 3_000e18, "vault received at par");
    }

    /// @dev As in MidnightBundlesV2, a sell with a target and no offers only withdraws.
    function testSellWithEmptyOfferFillsOnlyWithdraws() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        repayFromBorrower(4_000e18);
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));

        expectMarketOrder();
        sellWithUnits(3_000e18, new OfferFill[](0));
        expectMarketOrder();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, 1_000e18, 0, 0, new OfferFill[](0), vm.getBlockTimestamp()
        );

        assertEq(midnight.withdrawable(id), 0, "all withdrawn");
        assertEq(loanToken.balanceOf(address(vault)) - vaultBalanceBefore, 4_000e18, "vault received at par");

        // Nothing is left to withdraw and there is no offer: the target cannot be met.
        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.OutOfOffers.selector);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, 1, 0, 0, new OfferFill[](0), vm.getBlockTimestamp()
        );
    }

    /// @dev A withdrawal is at par, so it needs none of the adapter's sale guardrails. The part that would need a
    /// sale is still refused under the default guardrails.
    function testSellWithdrawNeedsNoSaleGuardrails() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        repayFromBorrower(4_000e18);
        uint256 snapshot = vm.snapshotState();
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));

        sellWithUnits(4_000e18, twoBuyFills(10_000e18));
        assertEq(loanToken.balanceOf(address(vault)) - vaultBalanceBefore, 4_000e18, "withdrawn at par");

        vm.revertToState(snapshot);
        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.OutOfOffers.selector);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, 5_000e18, 0, 0, twoBuyFills(10_000e18), vm.getBlockTimestamp()
        );
    }

    function testSellAllWithdrawsThenSells() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        repayFromBorrower(4_000e18);
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));

        vm.recordLogs();
        sellWithUnits(type(uint256).max, twoBuyFills(10_000e18));
        TakeTotals memory totals = sumTakeEvents();

        assertEq(creditOf(address(adapter)), 0, "no credit left");
        assertEq(midnight.withdrawable(id), 0, "all repaid credit withdrawn");
        assertEq(
            loanToken.balanceOf(address(vault)) - vaultBalanceBefore, 4_000e18 + totals.sellerAssets, "vault received"
        );
    }

    /// @dev The withdrawn units count one for one towards proceeds and the average seller price.
    function testSellSlippageLimitsCountTheWithdrawal() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        repayFromBorrower(4_000e18);
        uint256 snapshot = vm.snapshotState();

        vm.recordLogs();
        sellWithUnits(10_000e18, twoBuyFills(10_000e18));
        uint256 sellerAssets = 4_000e18 + sumTakeEvents().sellerAssets;
        vm.revertToState(snapshot);
        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.SellerPriceTooLow.selector);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter),
            market,
            10_000e18,
            0,
            sellerAssets.mulDivDown(WAD, 10_000e18) + 1,
            twoBuyFills(10_000e18),
            vm.getBlockTimestamp()
        );
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter),
            market,
            10_000e18,
            0,
            sellerAssets.mulDivDown(WAD, 10_000e18),
            twoBuyFills(10_000e18),
            vm.getBlockTimestamp()
        );

        vm.revertToState(snapshot);
        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, 9_000e18, 0, 0, twoBuyFills(10_000e18), vm.getBlockTimestamp()
        );
        uint256 units = 4_000e18 + sumTakeEvents().units;
        vm.revertToState(snapshot);
        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.SellerPriceTooLow.selector);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter),
            market,
            9_000e18,
            0,
            uint256(9_000e18).mulDivDown(WAD, units) + 1,
            twoBuyFills(10_000e18),
            vm.getBlockTimestamp()
        );
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter),
            market,
            9_000e18,
            0,
            uint256(9_000e18).mulDivDown(WAD, units),
            twoBuyFills(10_000e18),
            vm.getBlockTimestamp()
        );
    }

    /// @dev A stranger cannot make the bundle withdraw: the caller check comes first.
    function testSellWithdrawUnauthorized() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        repayFromBorrower(4_000e18);

        vm.prank(stranger);
        vm.expectRevert(IMidnightAdapterBundlesV1.Unauthorized.selector);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, 3_000e18, 0, 0, new OfferFill[](0), vm.getBlockTimestamp()
        );
        vm.prank(sentinel);
        vm.expectRevert(IMidnightAdapterBundlesV1.Unauthorized.selector);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, 3_000e18, 0, 0, new OfferFill[](0), vm.getBlockTimestamp()
        );
        assertEq(midnight.withdrawable(id), 4_000e18, "nothing withdrawn");
    }

    /// @dev Without the allocator role the bundle cannot withdraw either: the vault refuses and the call reverts.
    function testSellWithdrawWhenBundleIsNotAllocator() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        repayFromBorrower(4_000e18);
        submitAndExec(vault, abi.encodeCall(IVaultV2.setIsAllocator, (address(bundle), false)));

        vm.prank(allocator);
        vm.expectRevert(bytes4(keccak256("Unauthorized()")));
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, 3_000e18, 0, 0, new OfferFill[](0), vm.getBlockTimestamp()
        );
        assertEq(midnight.withdrawable(id), 4_000e18, "nothing withdrawn");
    }

    /// @dev A fake adapter that names the real vault and holds real credit cannot be used to withdraw through the
    /// vault: the vault only deallocates from its own adapters.
    function testFakeAdapterWithCreditCannotWithdrawThroughRealVault() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        FakeAdapter fake = new FakeAdapter(address(vault), address(midnight));
        deal(address(loanToken), address(fake), 10_000e18);
        vm.startPrank(address(fake));
        safeApprove(loanToken, address(midnight), type(uint256).max);
        midnight.take(sellOffer(bytes32(uint256(73))), "", 2_000e18, address(fake), address(0), address(0), "");
        vm.stopPrank();
        repayFromBorrower(4_000e18);
        assertEq(creditOf(address(fake)), 2_000e18, "fake adapter holds credit");
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));

        vm.prank(allocator);
        vm.expectRevert(bytes4(keccak256("NotAdapter()")));
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(fake), market, 1_000e18, 0, 0, new OfferFill[](0), vm.getBlockTimestamp()
        );

        assertEq(loanToken.balanceOf(address(vault)), vaultBalanceBefore, "real vault untouched");
        assertEq(midnight.withdrawable(id), 4_000e18, "nothing withdrawn");
    }

    /// FAKE ADAPTERS ///

    /// @dev The bundle counts a take that does not revert as filled and trusts the amounts the adapter returns, so an
    /// adapter whose take does nothing makes the call succeed with nothing bought. Harmless: the fake adapter only
    /// acts as itself, and nothing real moves.
    function testFakeAdapterNamingRealVault() public {
        FakeAdapter fake = new FakeAdapter(address(vault), address(midnight));
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));

        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
            address(fake),
            market,
            15_000e18,
            0,
            0,
            twoSellFills(10_000e18),
            idleFunding(2),
            type(uint256).max,
            vm.getBlockTimestamp()
        );

        assertEq(sumTakeEvents().count, 0, "no Midnight take");
        assertEq(loanToken.balanceOf(address(vault)), vaultBalanceBefore, "real vault untouched");
        assertEq(creditOf(address(adapter)), 0, "real adapter credit untouched");
        assertEq(creditOf(address(fake)), 0, "fake adapter has no credit");
        assertBundleHoldsNothing();
    }

    function testFakeAdapterWithFakeVaultCalledByStranger() public {
        FakeAdapter fake = new FakeAdapter(address(new FakeVault()), address(midnight));
        uint256 vaultBalanceBefore = loanToken.balanceOf(address(vault));

        vm.recordLogs();
        vm.prank(stranger);
        bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
            address(fake),
            market,
            15_000e18,
            0,
            0,
            twoSellFills(10_000e18),
            idleFunding(2),
            type(uint256).max,
            vm.getBlockTimestamp()
        );

        assertEq(sumTakeEvents().count, 0, "no Midnight take");
        assertEq(loanToken.balanceOf(address(vault)), vaultBalanceBefore, "real vault untouched");
        assertEq(creditOf(address(adapter)), 0, "real adapter credit untouched");
        assertBundleHoldsNothing();
    }

    /// EVERY CHECK ON EVERY ENTRY POINT ///

    /// @dev Calls entry point `kind` (0: buy assets, 1: buy units, 2: sell assets, 3: sell units) with a 1e18 target.
    function callEntry(uint256 kind, address caller, uint256 deadline, OfferFill[] memory fills) internal {
        vm.prank(caller);
        if (kind == 0) {
            bundle.midnightAdapterBundlesV1BuyWithAssetsTarget(
                address(adapter),
                market,
                1e18,
                0,
                type(uint128).max,
                fills,
                idleFunding(fills.length),
                type(uint256).max,
                deadline
            );
        } else if (kind == 1) {
            bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
                address(adapter),
                market,
                1e18,
                0,
                type(uint128).max,
                fills,
                idleFunding(fills.length),
                type(uint256).max,
                deadline
            );
        } else if (kind == 2) {
            bundle.midnightAdapterBundlesV1SellWithAssetsTarget(address(adapter), market, 1e18, 0, 0, fills, deadline);
        } else {
            bundle.midnightAdapterBundlesV1SellWithUnitsTarget(address(adapter), market, 1e18, 0, 0, fills, deadline);
        }
    }

    /// @dev The offers each entry point expects: sell offers for buys, buy offers for sells.
    function rightSide(uint256 kind) internal view returns (OfferFill[] memory) {
        return kind < 2 ? twoSellFills(10_000e18) : twoBuyFills(10_000e18);
    }

    function testDeadlinePassedEveryEntryPoint() public {
        for (uint256 kind; kind < 4; kind++) {
            vm.expectRevert(IMidnightAdapterBundlesV1.DeadlinePassed.selector);
            callEntry(kind, allocator, vm.getBlockTimestamp() - 1, rightSide(kind));
        }
    }

    function testUnauthorizedEveryEntryPoint() public {
        for (uint256 kind; kind < 4; kind++) {
            vm.expectRevert(IMidnightAdapterBundlesV1.Unauthorized.selector);
            callEntry(kind, stranger, vm.getBlockTimestamp(), rightSide(kind));
        }
    }

    function testBuyRequiresOneCallbackPerFill() public {
        OfferFill[] memory fills = twoSellFills(10_000e18);
        vm.startPrank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.InconsistentLength.selector);
        bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
            address(adapter), market, 1e18, 0, 1e18, fills, idleFunding(1), type(uint256).max, vm.getBlockTimestamp()
        );
        vm.expectRevert(IMidnightAdapterBundlesV1.InconsistentLength.selector);
        bundle.midnightAdapterBundlesV1BuyWithAssetsTarget(
            address(adapter),
            market,
            1e18,
            0,
            type(uint128).max,
            fills,
            idleFunding(3),
            type(uint256).max,
            vm.getBlockTimestamp()
        );
        vm.stopPrank();
    }

    function testInconsistentMidnightEveryEntryPoint() public {
        bundle = new MidnightAdapterBundlesV1(address(1), address(offerLog));
        for (uint256 kind; kind < 4; kind++) {
            vm.expectRevert(IMidnightAdapterBundlesV1.InconsistentMidnight.selector);
            callEntry(kind, allocator, vm.getBlockTimestamp(), rightSide(kind));
        }
    }

    function testInconsistentSideEveryEntryPoint() public {
        for (uint256 kind; kind < 4; kind++) {
            vm.expectRevert(IMidnightAdapterBundlesV1.InconsistentSide.selector);
            callEntry(kind, allocator, vm.getBlockTimestamp(), rightSide(3 - kind));
        }
    }

    function testInconsistentMarketEveryEntryPoint() public {
        for (uint256 kind; kind < 4; kind++) {
            OfferFill[] memory fills = rightSide(kind);
            fills[0].offer.market.maturity += 1;
            vm.expectRevert(IMidnightAdapterBundlesV1.InconsistentMarket.selector);
            callEntry(kind, allocator, vm.getBlockTimestamp(), fills);
        }
    }

    /// REDUCE-ONLY OFFERS ///

    function testReduceOnlySellOfferCappedAtMakerCredit() public {
        // The lender buys 3k units of credit from the borrower, then posts a reduce-only sell offer.
        vm.prank(lender);
        midnight.take(sellOffer(bytes32(uint256(71))), "", 3_000e18, lender, address(0), address(0), "");
        assertEq(creditOf(lender), 3_000e18, "lender credit");
        OfferFill[] memory fills = twoSellFills(10_000e18);
        fills[0].offer.maker = lender;
        fills[0].offer.receiverIfMakerIsSeller = lender;
        fills[0].offer.reduceOnly = true;

        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
            address(adapter),
            market,
            5_000e18,
            0,
            type(uint128).max,
            fills,
            idleFunding(fills.length),
            type(uint256).max,
            vm.getBlockTimestamp()
        );

        assertEq(midnight.consumed(lender, fills[0].offer.group), 3_000e18, "capped at the maker's credit");
        assertEq(midnight.consumed(borrower, fills[1].offer.group), 2_000e18, "rest from the second offer");
        assertEq(creditOf(address(adapter)), 5_000e18, "credit bought");
    }

    function testReduceOnlyBuyOfferCappedAtMakerDebt() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        // A second borrower with 5k units of debt posts a reduce-only buy offer. Nothing is repaid, so nothing is
        // withdrawable and the sale goes to the offers.
        address smallBorrower = smallDebtor(5_000e18);
        OfferFill[] memory fills = twoBuyFills(10_000e18);
        fills[0].offer.maker = smallBorrower;
        fills[0].offer.reduceOnly = true;

        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, 8_000e18, 0, 0, fills, vm.getBlockTimestamp()
        );

        assertEq(midnight.consumed(smallBorrower, fills[0].offer.group), 5_000e18, "capped at the maker's debt");
        assertEq(midnight.consumed(lender, fills[1].offer.group), 3_000e18, "rest from the second offer");
        assertEq(midnight.debt(id, smallBorrower), 0, "maker's debt repaid");
    }

    function testReduceOnlySellOfferCappedAtMakerCreditAssetsTarget() public {
        vm.prank(lender);
        midnight.take(sellOffer(bytes32(uint256(71))), "", 3_000e18, lender, address(0), address(0), "");
        OfferFill[] memory fills = twoSellFills(10_000e18);
        fills[0].offer.maker = lender;
        fills[0].offer.receiverIfMakerIsSeller = lender;
        fills[0].offer.reduceOnly = true;

        buyWithAssets(allocator, 5_000e18, type(uint128).max, fills);

        assertEq(midnight.consumed(lender, fills[0].offer.group), 3_000e18, "capped at the maker's credit");
        assertGt(midnight.consumed(borrower, fills[1].offer.group), 0, "rest from the second offer");
    }

    function testReduceOnlyBuyOfferCappedAtMakerDebtAssetsTarget() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        // A second borrower with 5k units of debt posts a reduce-only buy offer. Nothing is repaid, so nothing is
        // withdrawable and the sale goes to the offers.
        address smallBorrower = smallDebtor(5_000e18);
        OfferFill[] memory fills = twoBuyFills(10_000e18);
        fills[0].offer.maker = smallBorrower;
        fills[0].offer.reduceOnly = true;

        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, 7_000e18, 0, 0, fills, vm.getBlockTimestamp()
        );

        assertEq(midnight.consumed(smallBorrower, fills[0].offer.group), 5_000e18, "capped at the maker's debt");
        assertGt(midnight.consumed(lender, fills[1].offer.group), 0, "rest from the second offer");
    }

    /// CONTINUOUS FEE ///

    function testContinuousFeeAboveMaxOnBuysOnly() public {
        uint256 continuousFee = 1000;
        midnight.setMarketContinuousFee(id, continuousFee);

        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.ContinuousFeeAboveMax.selector);
        bundle.midnightAdapterBundlesV1BuyWithAssetsTarget(
            address(adapter),
            market,
            15_000e18,
            0,
            type(uint128).max,
            twoSellFills(10_000e18),
            idleFunding(2),
            continuousFee - 1,
            vm.getBlockTimestamp()
        );
        vm.prank(allocator);
        vm.expectRevert(IMidnightAdapterBundlesV1.ContinuousFeeAboveMax.selector);
        bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
            address(adapter),
            market,
            15_000e18,
            0,
            type(uint128).max,
            twoSellFills(10_000e18),
            idleFunding(2),
            continuousFee - 1,
            vm.getBlockTimestamp()
        );

        // At the max, the buy goes through.
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1BuyWithAssetsTarget(
            address(adapter),
            market,
            15_000e18,
            0,
            type(uint128).max,
            twoSellFills(10_000e18),
            idleFunding(2),
            continuousFee,
            vm.getBlockTimestamp()
        );

        // Sells have no continuous fee check.
        relaxSaleGuardrails();
        uint256 credit = creditOf(address(adapter));
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, 1_000e18, 0, 0, twoBuyFills(10_000e18), vm.getBlockTimestamp()
        );
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, 1_000e18, 0, 0, twoBuyFills(10_000e18), vm.getBlockTimestamp()
        );
        assertLt(creditOf(address(adapter)), credit - 1_000e18, "both sells went through");
    }

    /// BUYER ASSETS BOUND ///

    function boundedBuyFills(uint256 bound_, bool reverts) internal returns (OfferFill[] memory fills) {
        BoundedBuyCallback callback = new BoundedBuyCallback(address(loanToken), address(midnight), bound_, reverts);
        deal(address(loanToken), address(callback), 1e24);
        fills = twoBuyFills(10_000e18);
        fills[0].offer.callback = address(callback);
    }

    function testBuyerAssetsBoundCapsTake() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        OfferFill[] memory fills = boundedBuyFills(2_000e18, false);

        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, 5_000e18, 0, 0, fills, vm.getBlockTimestamp()
        );
        TakeRecord[] memory takes = recordedTakes();

        assertEq(takes.length, 2, "two takes");
        assertEq(takes[0].buyerAssets, 2_000e18, "first take capped at the callback's bound");
        assertEq(takes[0].units + takes[1].units, 5_000e18, "rest from the second offer");
    }

    function testBuyerAssetsBoundCapsTakeAssetsTarget() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        OfferFill[] memory fills = boundedBuyFills(2_000e18, false);

        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, 4_000e18, 0, 0, fills, vm.getBlockTimestamp()
        );
        TakeRecord[] memory takes = recordedTakes();

        assertEq(takes.length, 2, "two takes");
        assertEq(takes[0].buyerAssets, 2_000e18, "first take capped at the callback's bound");
        assertEq(takes[0].sellerAssets + takes[1].sellerAssets, 4_000e18, "rest from the second offer");
    }

    function testBuyerAssetsBoundRevertIsUnbounded() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        OfferFill[] memory fills = boundedBuyFills(0, true);

        vm.recordLogs();
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithUnitsTarget(
            address(adapter), market, 5_000e18, 0, 0, fills, vm.getBlockTimestamp()
        );
        TakeRecord[] memory takes = recordedTakes();

        assertEq(takes.length, 1, "one take");
        assertEq(takes[0].units, 5_000e18, "uncapped");
        assertEq(midnight.consumed(lender, fills[0].offer.group), 5_000e18, "from the offer whose bound reverted");
    }

    /// @dev A bound above uint128.max is capped before it is converted to units, which would overflow otherwise.
    function testBuyerAssetsBoundAboveUint128IsCapped() public {
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        relaxSaleGuardrails();
        OfferFill[] memory fills = boundedBuyFills(type(uint256).max, false);

        sellWithUnits(5_000e18, fills);

        assertEq(midnight.consumed(lender, fills[0].offer.group), 5_000e18, "first offer filled");
    }

    /// RATIFIER DATA ///

    function dataRatified(OfferFill[] memory fills) internal returns (OfferFill[] memory) {
        DataRatifier ratifier = new DataRatifier("data");
        vm.prank(borrower);
        midnight.setIsAuthorized(address(ratifier), true, borrower);
        vm.prank(lender);
        midnight.setIsAuthorized(address(ratifier), true, lender);
        for (uint256 i; i < fills.length; i++) {
            fills[i].offer.ratifier = address(ratifier);
            fills[i].ratifierData = "data";
        }
        return fills;
    }

    /// @dev Each entry point forwards the fill's ratifier data: without it the ratifier refuses every take.
    function testRatifierDataIsForwarded() public {
        buyWithAssets(allocator, 5_000e18, type(uint128).max, dataRatified(twoSellFills(10_000e18)));
        OfferFill[] memory sellFills = dataRatified(twoSellFills(10_000e18));
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1BuyWithUnitsTarget(
            address(adapter),
            market,
            5_000e18,
            0,
            type(uint128).max,
            sellFills,
            idleFunding(sellFills.length),
            type(uint256).max,
            vm.getBlockTimestamp()
        );

        relaxSaleGuardrails();
        OfferFill[] memory buyFills = dataRatified(twoBuyFills(10_000e18));
        vm.prank(allocator);
        bundle.midnightAdapterBundlesV1SellWithAssetsTarget(
            address(adapter), market, 1_000e18, 0, 0, buyFills, vm.getBlockTimestamp()
        );
        sellWithUnits(1_000e18, dataRatified(twoBuyFills(10_000e18)));
    }

    /// CREDIT AFTER FEE ACCRUAL ///

    /// @dev Selling everything targets the credit net of the continuous fee accrued since the buy.
    function testSellAllAfterContinuousFeeAccrual() public {
        midnight.setMarketContinuousFee(id, 1000);
        buyWithAssets(allocator, 15_000e18, type(uint128).max, twoSellFills(10_000e18));
        vm.warp(vm.getBlockTimestamp() + 7 days);
        assertLt(creditOf(address(adapter)), midnight.credit(id, address(adapter)), "fee accrued");
        relaxSaleGuardrails();

        sellWithUnits(type(uint256).max, twoBuyFills(10_000e18));

        assertEq(creditOf(address(adapter)), 0, "no credit left");
    }
}
