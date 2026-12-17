// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ERC1967Utils } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Utils.sol";
import { Ownable2StepUpgradeable } from "@openzeppelin-contracts-upgradeable-5/access/Ownable2StepUpgradeable.sol";
import { OwnableUpgradeable } from "@openzeppelin-contracts-upgradeable-5/access/OwnableUpgradeable.sol";
import { UUPSUpgradeable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/UUPSUpgradeable.sol";

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { deployQuoter, deployUniPoolQuoter } from "../utils/QuoterProxy.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

contract UniPoolQuoterOwnershipTest is UniPoolPairFillFixture {
    address internal nominee = address(0x4E87);
    address internal other = address(0x07E2);
    address internal stranger = address(0x57A6);

    UniPoolQuoter internal quoter;
    address internal first;
    address internal second;

    function setUp() public override {
        super.setUp();
        quoter = deployQuoter(owner, address(factory));
        first = _implementation();
        second = address(deployUniPoolQuoter());
    }

    function _implementation() internal view returns (address implementation_) {
        implementation_ = address(uint160(uint256(vm.load(address(quoter), ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    function _expectUnauthorized(address caller) internal {
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, caller));
    }

    function _switchAs(address caller) internal {
        vm.prank(caller);
        UUPSUpgradeable(address(quoter)).upgradeToAndCall(second, "");
    }

    function _assertNobodySwitches(address caller) internal {
        _expectUnauthorized(caller);
        _switchAs(caller);
        assertEq(_implementation(), first, "the implementation moved");
    }

    function test_transferOwnership_namesANomineeAndLeavesTheOwnerInPlace() public {
        vm.expectEmit(true, true, true, true, address(quoter));
        emit Ownable2StepUpgradeable.OwnershipTransferStarted(owner, nominee);
        quoter.transferOwnership(nominee);

        assertEq(quoter.owner(), owner, "the owner");
        assertEq(quoter.pendingOwner(), nominee, "the nominee");
    }

    function test_transferOwnership_theNomineeCannotSwitchTheImplementationBeforeAccepting() public {
        quoter.transferOwnership(nominee);

        _assertNobodySwitches(nominee);

        _switchAs(owner);
        assertEq(_implementation(), second, "the owner still switches it");
    }

    function test_transferOwnership_revertsForAnyoneButTheOwner() public {
        vm.prank(stranger);
        _expectUnauthorized(stranger);
        quoter.transferOwnership(stranger);

        quoter.transferOwnership(nominee);
        vm.prank(nominee);
        _expectUnauthorized(nominee);
        quoter.transferOwnership(other);
        assertEq(quoter.pendingOwner(), nominee, "the nominee names no one");
    }

    function test_acceptOwnership_movesTheRightToSwitchTheImplementationToTheNewOwner() public {
        quoter.transferOwnership(nominee);
        vm.expectEmit(true, true, true, true, address(quoter));
        emit OwnableUpgradeable.OwnershipTransferred(owner, nominee);
        vm.prank(nominee);
        quoter.acceptOwnership();

        assertEq(quoter.owner(), nominee, "the new owner");
        assertEq(quoter.pendingOwner(), address(0), "no nominee is left");
        _assertNobodySwitches(owner);

        _switchAs(nominee);
        assertEq(_implementation(), second, "the new owner switches it");
        assertEq(address(quoter.getFactory()), address(factory), "the factory survives both changes");
    }

    function test_acceptOwnership_revertsForAnyoneButTheNominee() public {
        quoter.transferOwnership(nominee);

        vm.prank(stranger);
        _expectUnauthorized(stranger);
        quoter.acceptOwnership();
        _expectUnauthorized(owner);
        quoter.acceptOwnership();

        assertEq(quoter.owner(), owner, "the owner");
        assertEq(quoter.pendingOwner(), nominee, "the nominee");
    }

    function test_transferOwnership_aSecondNominationReplacesTheFirst() public {
        quoter.transferOwnership(nominee);
        quoter.transferOwnership(other);

        vm.prank(nominee);
        _expectUnauthorized(nominee);
        quoter.acceptOwnership();

        vm.prank(other);
        quoter.acceptOwnership();
        assertEq(quoter.owner(), other, "the second nominee owns it");
        _assertNobodySwitches(nominee);
    }

    function test_renounceOwnership_freezesTheImplementationAndDropsTheNominee() public {
        uint128 quoteBefore = quoter.getAmountOut(address(pair), address(token0), 1e18);
        quoter.transferOwnership(nominee);

        quoter.renounceOwnership();

        assertEq(quoter.owner(), address(0), "nobody owns it");
        assertEq(quoter.pendingOwner(), address(0), "the nomination is dropped");
        _assertNobodySwitches(owner);
        _assertNobodySwitches(nominee);
        _assertNobodySwitches(stranger);
        vm.prank(nominee);
        _expectUnauthorized(nominee);
        quoter.acceptOwnership();
        assertEq(quoter.getAmountOut(address(pair), address(token0), 1e18), quoteBefore, "the quotes still answer");
    }

    function test_renounceOwnership_revertsForAnyoneButTheOwner() public {
        quoter.transferOwnership(nominee);
        vm.prank(nominee);
        _expectUnauthorized(nominee);
        quoter.renounceOwnership();
        vm.prank(stranger);
        _expectUnauthorized(stranger);
        quoter.renounceOwnership();
        assertEq(quoter.owner(), owner, "the owner");
    }

    function test_upgradeToAndCall_revertsOnATargetThatIsNotAUupsImplementation() public {
        vm.expectRevert(abi.encodeWithSelector(ERC1967Utils.ERC1967InvalidImplementation.selector, address(token0)));
        UUPSUpgradeable(address(quoter)).upgradeToAndCall(address(token0), "");

        vm.expectRevert(abi.encodeWithSelector(ERC1967Utils.ERC1967InvalidImplementation.selector, address(pair)));
        UUPSUpgradeable(address(quoter)).upgradeToAndCall(address(pair), "");
        assertEq(_implementation(), first, "the implementation moved");
    }

    function test_upgradeToAndCall_revertsWhenCalledOnTheImplementationItself() public {
        vm.expectRevert(UUPSUpgradeable.UUPSUnauthorizedCallContext.selector);
        UUPSUpgradeable(first).upgradeToAndCall(second, "");
        vm.expectRevert(UUPSUpgradeable.UUPSUnauthorizedCallContext.selector);
        UUPSUpgradeable(second).upgradeToAndCall(first, "");
    }
}
