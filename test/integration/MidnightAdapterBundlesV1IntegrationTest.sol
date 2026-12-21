// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {ITestToken, TokenTest} from "../helpers/TokenTest.sol";
import {MidnightAdapterBundlesV1} from "../../src/midnight-adapter/MidnightAdapterBundlesV1.sol";
import {GroupCancellation, OfferFill} from "../../src/midnight-adapter/interfaces/IMidnightAdapterBundlesV1.sol";
import {IVaultV2} from "../../lib/vault-v2/src/interfaces/IVaultV2.sol";
import {IVaultV2Factory} from "../../lib/vault-v2/src/interfaces/IVaultV2Factory.sol";
import {
    IMidnightAdapter,
    IMidnightAdapterBase
} from "../../lib/vault-v2/src/adapters/midnight/interfaces/IMidnightAdapter.sol";
import {IMidnightAdapterFactory} from "../../lib/vault-v2/src/adapters/midnight/interfaces/IMidnightAdapterFactory.sol";
import {IMidnight, Market, Offer, CollateralParams} from "../../lib/vault-v2/lib/midnight/src/interfaces/IMidnight.sol";
import {Log} from "../../lib/vault-v2/lib/midnight/src/periphery/log/Log.sol";
import {PriceRatifierV1} from "../../lib/vault-v2/lib/midnight/src/ratifiers/PriceRatifierV1.sol";
import {HashLib} from "../../lib/vault-v2/lib/midnight/src/ratifiers/libraries/HashLib.sol";
import {Oracle} from "../../lib/vault-v2/lib/midnight/test/helpers/Oracle.sol";

/// @dev Spec tests: full production flows of MidnightAdapterBundlesV1, which only check that nothing reverts. Changes to this file require a human review.
contract MidnightAdapterBundlesV1IntegrationTest is TokenTest {
    uint128 internal constant UNITS = 100e18;
    uint128 internal constant VAULT_ASSETS = 1000e18;
    address internal owner = makeAddr("owner");
    address internal curator = makeAddr("curator");
    address internal allocator = makeAddr("allocator");
    address internal depositor = makeAddr("depositor");
    address internal borrower = makeAddr("borrower");
    address internal lender = makeAddr("lender");

    IMidnight internal midnight;
    IVaultV2 internal vault;
    IMidnightAdapter internal adapter;
    MidnightAdapterBundlesV1 internal bundles;
    PriceRatifierV1 internal priceRatifier;
    Market internal market;

    function setUp() public {
        vm.startPrank(owner);
        midnight = IMidnight(deployCode("Midnight"));
        midnight.enableLltv(0.8e18);
        midnight.enableLiquidationCursor(0.25e18);
        vm.stopPrank();
        bundles = new MidnightAdapterBundlesV1(address(midnight), address(new Log()));
        priceRatifier = new PriceRatifierV1(address(midnight));

        ITestToken loanToken = deployToken("loan");
        ITestToken collateralToken = deployToken("collateral");
        market.chainId = block.chainid;
        market.midnight = address(midnight);
        market.loanToken = address(loanToken);
        market.maturity = block.timestamp + 100 days;
        market.collateralParams
            .push(
                CollateralParams({
                    token: address(collateralToken),
                    lltv: 0.8e18,
                    liquidationCursor: 0.25e18,
                    oracle: address(new Oracle())
                })
            );

        vault = IVaultV2(
            IVaultV2Factory(deployCode("VaultV2Factory.sol:VaultV2Factory"))
                .createVaultV2(owner, address(loanToken), bytes32(0))
        );
        vm.prank(owner);
        vault.setCurator(curator);
        IMidnightAdapterFactory factory = IMidnightAdapterFactory(
            deployCode("MidnightAdapterFactory.sol:MidnightAdapterFactory", abi.encode(address(midnight)))
        );
        adapter =
            IMidnightAdapter(factory.createMidnightAdapter(address(vault), new uint256[](0), address(0), bytes32(0)));

        vm.startPrank(curator);
        adapter.submit(abi.encodeCall(IMidnightAdapterBase.increaseMaxTtm, (365 days)));
        adapter.increaseMaxTtm(365 days);
        adapter.submit(abi.encodeCall(IMidnightAdapterBase.increaseMaxMarkets, (1)));
        adapter.increaseMaxMarkets(1);
        adapter.submit(abi.encodeCall(IMidnightAdapterBase.increaseMaxNetSellRate, (1e10)));
        adapter.increaseMaxNetSellRate(1e10);
        _submitAndSet(abi.encodeCall(IVaultV2.addAdapter, (address(adapter))));
        _submitAndSet(abi.encodeCall(IVaultV2.setIsAllocator, (address(adapter), true)));
        _submitAndSet(abi.encodeCall(IVaultV2.setIsAllocator, (allocator, true)));
        _submitAndSet(abi.encodeCall(IVaultV2.setIsAllocator, (address(bundles), true)));
        _increaseCaps(abi.encode("this", address(adapter)));
        _increaseCaps(abi.encode("collateralToken", address(collateralToken)));
        _increaseCaps(
            abi.encode(
                "collateralParams/rcfThreshold/liquidatorGate/enterGate",
                market.collateralParams,
                market.rcfThreshold,
                market.liquidatorGate,
                market.enterGate
            )
        );
        vm.stopPrank();

        vm.startPrank(depositor);
        deal(address(loanToken), depositor, VAULT_ASSETS);
        safeApprove(loanToken, address(vault), VAULT_ASSETS);
        vault.deposit(VAULT_ASSETS, depositor);
        vm.stopPrank();

        vm.startPrank(borrower);
        midnight.setIsAuthorized(address(priceRatifier), true, borrower);
        deal(address(collateralToken), borrower, 2 * UNITS);
        safeApprove(collateralToken, address(midnight), 2 * UNITS);
        midnight.supplyCollateral(market, 0, 2 * UNITS, borrower);
        vm.stopPrank();

        vm.startPrank(lender);
        midnight.setIsAuthorized(address(priceRatifier), true, lender);
        deal(address(loanToken), lender, UNITS);
        safeApprove(loanToken, address(midnight), UNITS);
        vm.stopPrank();
    }

    /// @dev The allocator cancels an old group and posts a new buy offer that the borrower takes.
    function testCancelAndMake() public {
        address subRatifier = deployCode("MidnightAdapterPriceRatifierV1");
        Offer memory offer = _lendOffer();
        offer.maker = address(adapter);
        offer.callback = address(adapter);
        offer.callbackData = abi.encode(address(0), bytes(""), address(0));
        offer.ratifier = address(adapter);
        bytes32 root = HashLib.hashPriceRatifierV1Offer(offer, address(0));
        bytes memory ratifierData = abi.encode(subRatifier, _proof(root));
        GroupCancellation[] memory groups = new GroupCancellation[](1);
        groups[0] = GroupCancellation(keccak256("old"), 0);

        vm.startPrank(allocator);
        adapter.setIsSubRatifier(subRatifier, true);
        bundles.midnightAdapterBundlesV1CancelAndMake({
            adapter: address(adapter),
            subRatifier: subRatifier,
            newRoot: root,
            groupsToCancel: groups,
            payload: abi.encode(offer, ratifierData),
            deadline: block.timestamp
        });
        vm.stopPrank();

        vm.prank(borrower);
        midnight.take(offer, ratifierData, UNITS, borrower, borrower, address(0), "");
    }

    function testBuyWithUnitsTarget() public {
        OfferFill[] memory offerFills = _fills(_borrowOffer());
        bytes[] memory takerCallbackData = new bytes[](1);
        takerCallbackData[0] = abi.encode(address(0), bytes(""), address(0));
        vm.prank(allocator);
        bundles.midnightAdapterBundlesV1BuyWithUnitsTarget({
            adapter: address(adapter),
            market: market,
            targetUnits: UNITS,
            maxUnfilledUnits: 0,
            maxBuyerPrice: 1e18,
            offerFills: offerFills,
            takerCallbackData: takerCallbackData,
            maxContinuousFee: type(uint256).max,
            deadline: block.timestamp
        });
    }

    function testBuyWithAssetsTarget() public {
        OfferFill[] memory offerFills = _fills(_borrowOffer());
        bytes[] memory takerCallbackData = new bytes[](1);
        takerCallbackData[0] = abi.encode(address(0), bytes(""), address(0));
        vm.prank(allocator);
        bundles.midnightAdapterBundlesV1BuyWithAssetsTarget({
            adapter: address(adapter),
            market: market,
            targetBuyerAssets: 50e18,
            maxUnfilledBuyerAssets: 0,
            maxBuyerPrice: 1e18,
            offerFills: offerFills,
            takerCallbackData: takerCallbackData,
            maxContinuousFee: type(uint256).max,
            deadline: block.timestamp
        });
    }

    function testSellWithUnitsTarget() public {
        testBuyWithUnitsTarget();
        OfferFill[] memory offerFills = _fills(_lendOffer());
        vm.prank(allocator);
        bundles.midnightAdapterBundlesV1SellWithUnitsTarget({
            adapter: address(adapter),
            market: market,
            targetUnits: UNITS,
            maxUnfilledUnits: 0,
            minSellerPrice: 0.99e18,
            offerFills: offerFills,
            deadline: block.timestamp
        });
    }

    function testSellWithAssetsTarget() public {
        testBuyWithUnitsTarget();
        OfferFill[] memory offerFills = _fills(_lendOffer());
        vm.prank(allocator);
        bundles.midnightAdapterBundlesV1SellWithAssetsTarget({
            adapter: address(adapter),
            market: market,
            targetSellerAssets: 50e18,
            maxUnfilledSellerAssets: 0,
            minSellerPrice: 0.99e18,
            offerFills: offerFills,
            deadline: block.timestamp
        });
    }

    function _lendOffer() internal view returns (Offer memory offer) {
        offer.market = market;
        offer.buy = true;
        offer.maker = lender;
        offer.start = block.timestamp;
        offer.expiry = block.timestamp + 1 days;
        // About 0.996 assets per unit. Selling above the purchase price covers rounding in the adapter's amortized value.
        offer.tick = 4500;
        offer.group = keccak256("lend");
        offer.ratifier = address(priceRatifier);
        offer.maxUnits = UNITS;
        offer.continuousFeeCap = type(uint256).max;
    }

    function _borrowOffer() internal view returns (Offer memory offer) {
        offer.market = market;
        offer.maker = borrower;
        offer.start = block.timestamp;
        offer.expiry = block.timestamp + 1 days;
        offer.tick = 4400; // About 0.994 assets per unit.
        offer.group = keccak256("borrow");
        offer.receiverIfMakerIsSeller = borrower;
        offer.ratifier = address(priceRatifier);
        offer.maxUnits = UNITS;
        offer.continuousFeeCap = type(uint256).max;
    }

    function _fills(Offer memory offer) internal returns (OfferFill[] memory offerFills) {
        bytes32 root = HashLib.hashPriceRatifierV1Offer(offer, address(0));
        vm.prank(offer.maker);
        priceRatifier.setIsRootRatified(offer.maker, root, true);
        offerFills = new OfferFill[](1);
        offerFills[0] = OfferFill({offer: offer, ratifierData: _proof(root), units: UNITS});
    }

    function _proof(bytes32 root) internal pure returns (bytes memory) {
        return abi.encode(root, uint256(0), new bytes32[](0), address(0));
    }

    function _submitAndSet(bytes memory data) internal {
        vault.submit(data);
        (bool success,) = address(vault).call(data);
        require(success);
    }

    function _increaseCaps(bytes memory idData) internal {
        _submitAndSet(abi.encodeCall(IVaultV2.increaseAbsoluteCap, (idData, type(uint128).max)));
        _submitAndSet(abi.encodeCall(IVaultV2.increaseRelativeCap, (idData, 1e18)));
    }
}
