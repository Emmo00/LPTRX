// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import { ERC20 } from "solady/tokens/ERC20.sol";
import { IRateSource } from "../../src/interfaces/IRateSource.sol";

contract Mintable is ERC20 {
    string private _name;
    uint8 private _dec;

    constructor(string memory n, uint8 d) {
        _name = n;
        _dec = d;
    }

    function name() public view override returns (string memory) {
        return _name;
    }

    function symbol() public view override returns (string memory) {
        return _name;
    }

    function decimals() public view override returns (uint8) {
        return _dec;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockRate is IRateSource {
    uint256 public annualRateWad;
    bool public fail;

    constructor(uint256 r) {
        annualRateWad = r;
    }

    function set(uint256 r) external {
        annualRateWad = r;
        fail = false;
    }

    function setFail(bool f) external {
        fail = f;
    }

    function currentRate() external view returns (uint256) {
        if (fail) revert("rate");
        return annualRateWad;
    }
}
