// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { ExecBucketData } from "../../src/UniPoolTypes.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";

library ExecBucketReplay {
    function potSnapshot(bytes memory data) internal pure returns (ExecBucketData memory d_) {
        (bool inputIsToken0, uint256 potNorm) = abi.decode(data, (bool, uint256));
        d_.inputIsToken0 = inputIsToken0;
        d_.remainingFactor = potNorm == 0 ? 0 : RAY;
        (d_.orderFixedNorm, d_.filledYieldValue, d_.potNorm) = (potNorm, potNorm, potNorm);
    }
}
