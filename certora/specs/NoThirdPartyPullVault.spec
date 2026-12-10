// SPDX-License-Identifier: MIT

// Also proves that the bundler only withdraws or redeems vault shares of msg.sender.

import "NoThirdPartyPull.spec";

methods {
    function _.withdraw(uint256 assets, address receiver, address owner) external => pullFromReturnsUint(owner) expect(uint256);
    function _.redeem(uint256 shares, address receiver, address owner) external => pullFromReturnsUint(owner) expect(uint256);
}

use rule noThirdPartyPull;
