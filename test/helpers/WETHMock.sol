// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Morpho Association
pragma solidity ^0.8.0;

import {ERC20} from "../../lib/midnight/test/erc20s/ERC20.sol";

/// @dev Minimal wrapped-native token: deposit() mints 1:1 for the native tokens sent.
contract WETHMock is ERC20 {
    constructor() ERC20("Wrapped Ether", "WETH") {}

    function decimals() external pure returns (uint8) {
        return 18;
    }

    function deposit() external payable {
        balanceOf[msg.sender] += msg.value;
    }

    function withdraw(uint256 amount) external {
        balanceOf[msg.sender] -= amount;
        (bool success,) = payable(msg.sender).call{value: amount}("");
        require(success);
    }
}
