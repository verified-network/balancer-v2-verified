//"SPDX-License-Identifier: BUSL1.1"
pragma solidity ^0.7.0;
pragma experimental ABIEncoderV2;

// Binary heaps of orders. The buy order book is a max heap as sellers want the best (highest) price,
// the sell order book is a min heap as buyers want the best (lowest) price.
// Each heap keeps the position of every order in it, so that any order can be edited or removed.
abstract contract Heap {

    struct Node {
        uint256 price;
        bytes32 ref;
    }

    Node[] internal _buyOrderbook;
    // position + 1 of an order in the buy order book, 0 if the order is not in it
    mapping(bytes32 => uint256) private _buyIndex;

    Node[] internal _sellOrderbook;
    // position + 1 of an order in the sell order book, 0 if the order is not in it
    mapping(bytes32 => uint256) private _sellIndex;

    function insertBuyOrder(uint256 _value, bytes32 _ref) internal {
        _insert(_buyOrderbook, _buyIndex, _value, _ref, true);
    }

    function insertSellOrder(uint256 _value, bytes32 _ref) internal {
        _insert(_sellOrderbook, _sellIndex, _value, _ref, false);
    }

    // pops off the root of the max heap, used to find the max buy price for a new sell order
    function removeBuyOrder() internal returns (Node memory) {
        require(_buyOrderbook.length > 0, "Orderbook is empty");
        return _removeAt(_buyOrderbook, _buyIndex, 0, true);
    }

    // pops off the root of the min heap, used to find the min sell price for a new buy order
    function removeSellOrder() internal returns (Node memory) {
        require(_sellOrderbook.length > 0, "Orderbook is empty");
        return _removeAt(_sellOrderbook, _sellIndex, 0, false);
    }

    function editOrderbook(uint256 price, bytes32 ref, bool buy) internal {
        if (buy) _edit(_buyOrderbook, _buyIndex, price, ref, true);
        else _edit(_sellOrderbook, _sellIndex, price, ref, false);
    }

    // removes an order from its order book, if it is in it
    function cancelOrderbook(bytes32 ref, bool buy) internal {
        if (buy) {
            if (_buyIndex[ref] != 0) _removeAt(_buyOrderbook, _buyIndex, _buyIndex[ref] - 1, true);
        } else {
            if (_sellIndex[ref] != 0) _removeAt(_sellOrderbook, _sellIndex, _sellIndex[ref] - 1, false);
        }
    }

    function inOrderbook(bytes32 ref, bool buy) internal view returns (bool) {
        return buy ? _buyIndex[ref] != 0 : _sellIndex[ref] != 0;
    }

    function getSellOrderbook() internal view returns (Node[] memory) {
        return _sellOrderbook;
    }

    function getBuyOrderbook() internal view returns (Node[] memory) {
        return _buyOrderbook;
    }

    function getBestSellPrice() internal view returns (uint256) {
        return _sellOrderbook[0].price;
    }

    function getBestBuyPrice() internal view returns (uint256) {
        return _buyOrderbook[0].price;
    }

    function _insert(
        Node[] storage heap,
        mapping(bytes32 => uint256) storage index,
        uint256 price,
        bytes32 ref,
        bool max
    ) private {
        require(index[ref] == 0, "Order already in orderbook");
        heap.push(Node(price, ref));
        index[ref] = heap.length;
        _siftUp(heap, index, heap.length - 1, max);
    }

    function _edit(
        Node[] storage heap,
        mapping(bytes32 => uint256) storage index,
        uint256 price,
        bytes32 ref,
        bool max
    ) private {
        require(index[ref] != 0, "Order not in orderbook");
        heap[index[ref] - 1].price = price;
        _siftDown(heap, index, index[ref] - 1, max);
        _siftUp(heap, index, index[ref] - 1, max);
    }

    function _removeAt(
        Node[] storage heap,
        mapping(bytes32 => uint256) storage index,
        uint256 position,
        bool max
    ) private returns (Node memory removed) {
        removed = heap[position];
        uint256 last = heap.length - 1;
        if (position != last) {
            heap[position] = heap[last];
            index[heap[position].ref] = position + 1;
        }
        heap.pop();
        delete index[removed.ref];
        if (position < heap.length) {
            _siftDown(heap, index, position, max);
            _siftUp(heap, index, position, max);
        }
    }

    // true if a should be nearer the root than b
    function _before(Node storage a, Node storage b, bool max) private view returns (bool) {
        return max ? a.price > b.price : a.price < b.price;
    }

    function _swapNodes(
        Node[] storage heap,
        mapping(bytes32 => uint256) storage index,
        uint256 i,
        uint256 j
    ) private {
        Node memory temp = heap[i];
        heap[i] = heap[j];
        heap[j] = temp;
        index[heap[i].ref] = i + 1;
        index[heap[j].ref] = j + 1;
    }

    function _siftUp(
        Node[] storage heap,
        mapping(bytes32 => uint256) storage index,
        uint256 position,
        bool max
    ) private {
        while (position > 0) {
            uint256 parent = (position - 1) / 2;
            if (!_before(heap[position], heap[parent], max)) break;
            _swapNodes(heap, index, position, parent);
            position = parent;
        }
    }

    function _siftDown(
        Node[] storage heap,
        mapping(bytes32 => uint256) storage index,
        uint256 position,
        bool max
    ) private {
        uint256 length = heap.length;
        while (true) {
            uint256 child = 2 * position + 1;
            if (child >= length) break;
            if (child + 1 < length && _before(heap[child + 1], heap[child], max)) child = child + 1;
            if (!_before(heap[child], heap[position], max)) break;
            _swapNodes(heap, index, position, child);
            position = child;
        }
    }

}
