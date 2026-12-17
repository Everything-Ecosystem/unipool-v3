// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { A_MULTIPLIER } from "../../src/libraries/CryptoSwapConstants.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";

library BigSign {
    uint256 private constant N = 5;

    function _mul512(uint256 a, uint256 b) private pure returns (uint256 lo, uint256 hi) {
        assembly {
            let mm := mulmod(a, b, not(0))
            lo := mul(a, b)
            hi := sub(sub(mm, lo), lt(mm, lo))
        }
    }

    function _mulSmall(uint256[N] memory a, uint256 b) private pure returns (uint256[N] memory r) {
        uint256 carry;
        for (uint256 i; i < N; ++i) {
            (uint256 lo, uint256 hi) = _mul512(a[i], b);
            unchecked {
                uint256 t = lo + carry;
                if (t < lo) ++hi;
                r[i] = t;
                carry = hi;
            }
        }
        require(carry == 0, "BigSign overflow");
    }

    function _mulBig(uint256[N] memory a, uint256[N] memory b) private pure returns (uint256[N] memory r) {
        for (uint256 i; i < N; ++i) {
            if (a[i] == 0) continue;
            uint256 carry;
            for (uint256 j; i + j < N; ++j) {
                (uint256 lo, uint256 hi) = _mul512(a[i], b[j]);
                unchecked {
                    uint256 t = r[i + j] + lo;
                    if (t < lo) ++hi;
                    uint256 t2 = t + carry;
                    if (t2 < t) ++hi;
                    r[i + j] = t2;
                    carry = hi;
                }
            }
            require(carry == 0, "BigSign overflow");
        }
    }

    function _cmp(uint256[N] memory a, uint256[N] memory b) private pure returns (int256) {
        for (uint256 k = N; k > 0; --k) {
            if (a[k - 1] > b[k - 1]) return 1;
            if (a[k - 1] < b[k - 1]) return -1;
        }
        return 0;
    }

    function _one(uint256 v) private pure returns (uint256[N] memory r) {
        r[0] = v;
    }

    function signF(uint256 ann, uint256 g, uint256 x0, uint256 x1, uint256 d) internal pure returns (int256) {
        uint256 s = x0 + x1;
        uint256 p4 = 4 * x0 * x1;
        uint256 d2 = d * d;
        if (d2 <= p4) return (d2 == p4 && d == s) ? int256(0) : int256(1);
        if (d >= s) return -1;
        uint256[N] memory l = _one(16 * ann * g * g);
        l = _mulSmall(l, p4 / 4);
        l = _mulSmall(l, d);
        l = _mulSmall(l, d);
        l = _mulSmall(l, d);
        l = _mulSmall(l, s - d);
        uint256[N] memory v;
        {
            (uint256 alo, uint256 ahi) = _mul512(WAD + g, d2);
            (uint256 blo, uint256 bhi) = _mul512(p4, WAD);
            unchecked {
                uint256 lo = alo - blo;
                uint256 borrow = alo < blo ? 1 : 0;
                v[0] = lo;
                v[1] = ahi - bhi - borrow;
            }
        }
        uint256[N] memory rr = _mulBig(v, v);
        rr = _mulSmall(rr, d2 - p4);
        rr = _mulSmall(rr, 4 * A_MULTIPLIER);
        return _cmp(l, rr);
    }
}
