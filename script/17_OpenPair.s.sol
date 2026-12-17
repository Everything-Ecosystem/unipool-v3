// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";

import { IUniPoolFactory } from "../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairConstants as PairConstants } from "../src/libraries/UniPoolPairConstants.sol";

/**
 * @title OpenPair
 * @notice Opens a pair its creation left fully paused ({CreatePair}): unpauses every entry point through the factory.
 * The last step of a pair's launch, after the factory setters completed its configuration.
 */
contract OpenPair is Script {
    /// @notice The address is not a pair of the factory.
    error NotAPair(address pair);

    /// @notice The pair is not fully paused: it is open already, or a pause was set on it in part.
    error NotFullyPaused(address pair, uint64 pausedMask);

    /**
     * @notice Unpauses every entry point of `pair`.
     * @dev The broadcaster must hold the factory's `UNPAUSER_ROLE`. Refuses a pair that is not fully paused: lifting
     * a pause set on a live pair goes through {IUniPoolFactory.unpause} with the flags that pause names.
     * @param factory The existing {UniPoolFactory} proxy.
     * @param pair The pair to open.
     */
    function run(IUniPoolFactory factory, IUniPoolPair pair) external {
        require(factory.isPair(address(pair)), NotAPair(address(pair)));
        uint64 pausedMask = pair.getPausedMask();
        require(pausedMask == PairConstants.PAUSE_ALL, NotFullyPaused(address(pair), pausedMask));

        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;

        vm.startBroadcast(msg.sender);
        factory.unpause(PairConstants.PAUSE_ALL, pairs);
        vm.stopBroadcast();
    }
}
