// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { OrderBook } from "./OrderBook.sol";

using OrderBook for IUniPoolPair;

struct OrderLists {
    mapping(address => uint256[]) ids;
}

library OrderListsLib {
    function add(OrderLists storage lists, address owner, uint256 id) internal {
        lists.ids[owner].push(id);
    }

    function count(OrderLists storage lists, address owner) internal view returns (uint256 count_) {
        count_ = lists.ids[owner].length;
    }

    function at(OrderLists storage lists, address owner, uint256 index) internal view returns (uint256 id_) {
        id_ = lists.ids[owner][index];
    }

    function sync(OrderLists storage lists, IUniPoolPair pair, address owner, uint256 id) internal {
        address holder = pair.getOrder(id).owner;
        if (holder == owner) return;
        uint256[] storage list = lists.ids[owner];
        uint256 last = list.length - 1;
        for (uint256 i; i <= last; ++i) {
            if (list[i] != id) continue;
            list[i] = list[last];
            list.pop();
            break;
        }
        if (holder != address(0)) lists.ids[holder].push(id);
    }
}
