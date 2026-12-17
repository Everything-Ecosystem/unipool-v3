// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { deployUniPoolLPToken, deployUpgradeableBeacon } from "./DeployArtifact.sol";

function deployLPTokenBeacon(address owner) returns (address beacon_) {
    beacon_ = address(deployUpgradeableBeacon(address(deployUniPoolLPToken()), owner));
}

function lpOf(address pair) view returns (IERC20 lp_) {
    lp_ = IERC20(IUniPoolPair(pair).getLPToken());
}

function lpHeldBy(address pair, address[] memory holders) view returns (uint256 held_) {
    IERC20 lp = lpOf(pair);
    for (uint256 i; i < holders.length; ++i) {
        held_ += lp.balanceOf(holders[i]);
    }
}
