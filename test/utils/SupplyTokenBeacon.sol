// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { deployUniPoolSupplyToken, deployUpgradeableBeacon } from "./DeployArtifact.sol";

function deploySupplyTokenBeacon(address owner) returns (address beacon_) {
    beacon_ = address(deployUpgradeableBeacon(address(deployUniPoolSupplyToken()), owner));
}
