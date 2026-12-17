// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ERC1967Utils } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Utils.sol";
import { OwnableUpgradeable } from "@openzeppelin-contracts-upgradeable-5/access/OwnableUpgradeable.sol";
import { Initializable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/Initializable.sol";
import { UUPSUpgradeable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/UUPSUpgradeable.sol";

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolQuoter } from "../../src/interfaces/IUniPoolQuoter.sol";
import { deployERC1967Proxy } from "../utils/DeployArtifact.sol";
import { deployQuoter, deployUniPoolQuoter } from "../utils/QuoterProxy.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolQuoterUupsTest is UniPoolPairFillFixture {
    address internal stranger = address(0x5EED);
    UniPoolQuoter internal quoter;

    function setUp() public override {
        super.setUp();
        quoter = deployQuoter(owner, address(factory));
    }

    function test_initialize_wiresTheFactoryAndTheOwner() public view {
        assertEq(quoter.owner(), owner, "owner");
        assertEq(address(quoter.getFactory()), address(factory), "factory");
    }

    function test_initialize_cannotRunTwice_norOnTheImplementation_norWithAZeroFactory() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        quoter.initialize(owner, IUniPoolFactory(address(factory)));

        UniPoolQuoter implementation = deployUniPoolQuoter();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(owner, IUniPoolFactory(address(factory)));

        bytes memory zeroFactoryInit = abi.encodeCall(IUniPoolQuoter.initialize, (owner, IUniPoolFactory(address(0))));
        vm.expectRevert(IUniPoolQuoter.UniPoolQuoterZeroAddress.selector);
        deployERC1967Proxy(address(implementation), zeroFactoryInit);
    }

    function test_upgrade_ownerOnly_keepsTheFactory_andQuotesToTheWei() public {
        uint128 before = quoter.getAmountOut(address(pair), address(token0), 1e18);
        address next = address(deployUniPoolQuoter());

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, stranger));
        UUPSUpgradeable(address(quoter)).upgradeToAndCall(next, "");

        UUPSUpgradeable(address(quoter)).upgradeToAndCall(next, "");

        assertEq(
            address(uint160(uint256(vm.load(address(quoter), ERC1967Utils.IMPLEMENTATION_SLOT)))),
            next,
            "the proxy points at the new implementation"
        );
        assertEq(address(quoter.getFactory()), address(factory), "the factory survives the switch");
        assertEq(
            quoter.getAmountOut(address(pair), address(token0), 1e18),
            before,
            "the quote contracts are untouched: bit-identical across the switch"
        );
    }
}
