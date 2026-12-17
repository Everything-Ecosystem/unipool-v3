// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { LoanId } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { LoanBook } from "./LoanBook.sol";

using LoanBook for IUniPoolPairViews;

struct LoanLists {
    mapping(address => LoanId[]) ids;
}

library LoanListsLib {
    function add(LoanLists storage lists, address owner, LoanId id) internal {
        lists.ids[owner].push(id);
    }

    function count(LoanLists storage lists, address owner) internal view returns (uint256 count_) {
        count_ = lists.ids[owner].length;
    }

    function at(LoanLists storage lists, address owner, uint256 index) internal view returns (LoanId id_) {
        id_ = lists.ids[owner][index];
    }

    function indexOf(LoanLists storage lists, address owner, LoanId id) internal view returns (uint256 index_) {
        LoanId[] storage list = lists.ids[owner];
        for (uint256 i; i < list.length; ++i) {
            if (LoanId.unwrap(list[i]) == LoanId.unwrap(id)) return i;
        }
        revert("loan not in the owner's list");
    }

    function sync(LoanLists storage lists, IUniPoolPairViews pair, address owner, LoanId id) internal {
        address holder = pair.getLoan(id).owner;
        if (holder == owner) return;
        LoanId[] storage list = lists.ids[owner];
        uint256 index = indexOf(lists, owner, id);
        list[index] = list[list.length - 1];
        list.pop();
        if (holder != address(0)) lists.ids[holder].push(id);
    }
}

library OwnedLoans {
    function ids(IUniPoolPairViews pair, address owner) internal view returns (LoanId[] memory ids_) {
        uint256 next = LoanId.unwrap(pair.getNextLoanId());
        uint256 n;
        for (uint256 id = 1; id < next; ++id) {
            if (pair.getLoan(LoanId.wrap(id)).owner == owner) ++n;
        }
        ids_ = new LoanId[](n);
        n = 0;
        for (uint256 id = 1; id < next; ++id) {
            if (pair.getLoan(LoanId.wrap(id)).owner == owner) ids_[n++] = LoanId.wrap(id);
        }
    }

    function countActive(IUniPoolPairViews pair, address owner) internal view returns (uint256 count_) {
        uint256 next = LoanId.unwrap(pair.getNextLoanId());
        for (uint256 id = 1; id < next; ++id) {
            LoanId loanId = LoanId.wrap(id);
            if (pair.getLoan(loanId).owner == owner && pair.getIsLoanActive(loanId)) ++count_;
        }
    }
}

library LiveLoans {
    function count(IUniPoolPairViews pair) internal view returns (uint256 live0_, uint256 live1_) {
        uint256 next = LoanId.unwrap(pair.getNextLoanId());
        for (uint256 id = 1; id < next; ++id) {
            LoanId loanId = LoanId.wrap(id);
            if (!pair.getIsLoanActive(loanId)) continue;
            if (pair.getLoan(loanId).isToken0) ++live0_;
            else ++live1_;
        }
    }
}
