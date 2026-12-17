// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolQuoter } from "../../src/interfaces/IUniPoolQuoter.sol";
import { deployERC1967Proxy } from "../utils/DeployArtifact.sol";
import { deployUniPoolQuoter } from "../utils/QuoterProxy.sol";

contract UniPoolQuoterZeroFactoryTest is Test {
    address internal owner = makeAddr("owner");

    function test_initialize_zeroFactoryOnAnUninitializedProxy_revertsAndLeavesItToInitializeOnce() public {
        UniPoolQuoter proxy = UniPoolQuoter(address(deployERC1967Proxy(address(deployUniPoolQuoter()), "")));

        vm.expectRevert(IUniPoolQuoter.UniPoolQuoterZeroAddress.selector);
        proxy.initialize(owner, IUniPoolFactory(address(0)));

        IUniPoolFactory lowest = IUniPoolFactory(address(1));
        proxy.initialize(owner, lowest);
        assertEq(address(proxy.getFactory()), address(lowest), "the lowest non-zero factory is taken");
        assertEq(proxy.owner(), owner, "the owner is wired by the one initialize that ran");
    }
}
