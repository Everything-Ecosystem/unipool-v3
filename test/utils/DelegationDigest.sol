// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Delegation } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";

function delegationDigest(address pair, address signer, Delegation memory delegation) view returns (bytes32 digest_) {
    digest_ = IUniPoolPair(pair).hashDelegation(signer, delegation);
}
