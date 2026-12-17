// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolQuoter } from "../../src/interfaces/IUniPoolQuoter.sol";
import { deployArtifact, deployERC1967Proxy } from "./DeployArtifact.sol";

function deployUniPoolQuoter() returns (UniPoolQuoter quoter_) {
    quoter_ = UniPoolQuoter(deployArtifact("src/UniPoolQuoter.sol:UniPoolQuoter", ""));
}

function deployQuoter(address owner, address factory) returns (UniPoolQuoter quoter_) {
    quoter_ = UniPoolQuoter(
        address(
            deployERC1967Proxy(
                address(deployUniPoolQuoter()),
                abi.encodeCall(IUniPoolQuoter.initialize, (owner, IUniPoolFactory(factory)))
            )
        )
    );
}
