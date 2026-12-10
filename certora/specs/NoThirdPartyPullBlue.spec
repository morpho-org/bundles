// SPDX-License-Identifier: MIT

// Also proves that the bundler only borrows and withdraws supplied assets or collateral on behalf of msg.sender on Blue.
// Checks callbacks through the entrypoints, since Blue only calls back the caller of repay or flashLoan with the data it was given.

import "NoThirdPartyPull.spec";

methods {
    function _.borrow(BlueBundlesV1.MarketParams marketParams, uint256 assets, uint256 shares, address onBehalf, address receiver) external => pullFromReturnsUints(onBehalf) expect(uint256, uint256);
    function _.withdraw(BlueBundlesV1.MarketParams marketParams, uint256 assets, uint256 shares, address onBehalf, address receiver) external => pullFromReturnsUints(onBehalf) expect(uint256, uint256);
    function _.withdrawCollateral(BlueBundlesV1.MarketParams marketParams, uint256 assets, address onBehalf, address receiver) external => pullFrom(onBehalf) expect void;
    function _.repay(BlueBundlesV1.MarketParams marketParams, uint256 assets, uint256 shares, address onBehalf, bytes data) external => repayCallback(calledContract, data) expect(uint256, uint256);
    function _.flashLoan(address token, uint256 assets, bytes data) external => flashLoanCallback(calledContract, assets, data) expect void;
}

function repayCallback(address blue, bytes data) returns (uint256, uint256) {
    uint256 assets;
    if (data.length > 0) {
        env callbackEnv;
        require callbackEnv.msg.sender == blue, "Blue calls back";
        onMorphoRepay(callbackEnv, assets, data);
    }
    uint256 shares;
    return (assets, shares);
}

function flashLoanCallback(address blue, uint256 assets, bytes data) {
    env callbackEnv;
    require callbackEnv.msg.sender == blue, "Blue calls back";
    onMorphoFlashLoan(callbackEnv, assets, data);
}

use rule noThirdPartyPull filtered { f -> f.selector != sig:onMorphoRepay(uint256, bytes).selector && f.selector != sig:onMorphoFlashLoan(uint256, bytes).selector }
