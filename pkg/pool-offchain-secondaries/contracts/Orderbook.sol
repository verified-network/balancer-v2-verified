// Implementation of order book for secondary issues of security tokens that support multiple order types
// (c) Kallol Borah, 2022
//"SPDX-License-Identifier: BUSL1.1"

pragma solidity ^0.7.0;
pragma experimental ABIEncoderV2;

import "./interfaces/IOrder.sol";
import "./interfaces/ITrade.sol";
import "./interfaces/ISecondaryIssuePool.sol";

import "@balancer-labs/v2-solidity-utils/contracts/math/Math.sol";
import "@balancer-labs/v2-solidity-utils/contracts/math/FixedPoint.sol";
import "@balancer-labs/v2-solidity-utils/contracts/openzeppelin/Ownable.sol";
import "@balancer-labs/v2-interfaces/contracts/vault/IPoolSwapStructs.sol";

contract Orderbook is IOrder, ITrade, Ownable{
    using FixedPoint for uint256;

    //counter for block timestamp nonce for creating unique order references
    uint256 private _previousTs = 0;

    //mapping order reference to order
    mapping(bytes32 => IOrder.order) private _orders;

    //limit price of orders, 0 for market orders
    mapping(bytes32 => uint256) private _prices;

    //order references
    bytes32[] private _orderbook;

    //position + 1 of an order reference in the order book, 0 if the order is not in it
    mapping(bytes32 => uint256) private _orderIndex;

    //order references from party to order timestamp
    mapping(address => mapping(uint256 => ITrade.trade)) private _tradeRefs;

    //mapping parties to trade time stamps
    mapping(address => uint256[]) private _trades;

    //what a party is owed for a trade, and the pool tokens it must pay in to claim it
    struct Claim {
        address token;
        uint256 amount;
        uint256 bptIn;
        bytes32 orderRef;
        address counterparty;
    }

    //mapping party to trade time stamp to what the party can claim, deleted when claimed
    mapping(address => mapping(uint256 => Claim)) private _claims;

    address private _security;
    address private _currency;
    address payable private _balancerManager;
    address private _pool;

    constructor(address balancerManager, address security, address currency, address pool){
        _balancerManager = payable(balancerManager);
        _security = security;
        _currency = currency;
        _pool = pool;
    }

    function getPoolId() external override view returns(bytes32){
        bytes32 _poolId = ISecondaryIssuePool(_pool).getPoolId();
        return _poolId;
    }

    function getSecurity() external override view returns (address) {
        return _security;
    }

    function getCurrency() external override view returns (address) {
        return _currency;
    }

    function newOrder(
        IPoolSwapStructs.SwapRequest memory _request,
        IOrder.Params memory _params
    ) public onlyOwner returns(bytes32){
        require(_params.trade == IOrder.OrderType.Market || _params.trade == IOrder.OrderType.Limit);
        //the nonce only ever increases, so order references and trade time stamps are never reused
        _previousTs = block.timestamp > _previousTs ? block.timestamp : _previousTs + 1;
        bytes32 ref = keccak256(abi.encodePacked(_request.from, _previousTs));
        //fill up order details
        IOrder.order memory nOrder = IOrder.order({
            tokenIn: address(_request.tokenIn),
            otype: _params.trade,
            status: IOrder.OrderStatus.Open,
            party: _request.from,
            qty: _request.amount
        });
        _orders[ref] = nOrder;
        _prices[ref] = _params.price;
        _addToOrderbook(ref);
        return ref;
    }

    function getOrderRef() external view override returns (bytes32[] memory) {
        bytes32[] memory refs = new bytes32[](_orderbook.length);
        uint256 i;
        for(uint256 j=0; j<_orderbook.length; j++){
            if(_orders[_orderbook[j]].party==msg.sender){
                refs[i] = _orderbook[j];
                i++;
            }
        }
        return refs;
    }

    function editOrder(
        bytes32 ref,
        uint256 _price,
        IPoolSwapStructs.SwapRequest memory _request
    ) public onlyOwner returns(uint256){
        require (_orders[ref].otype != IOrder.OrderType.Market, "Market order can not be changed");
        require(_isLive(ref), "Order is already filled");
        require(_orders[ref].party == _request.from, "Sender is not order creator");
        uint256 qty = _orders[ref].qty;
        if(address(_request.tokenIn)==_security || address(_request.tokenIn)==_currency){
            //more of the order's own token is paid in
            require(address(_request.tokenIn)==_orders[ref].tokenIn, "Order token mismatch");
            qty = Math.add(qty, _request.amount);
        }
        else{
            //pool tokens are paid in for some of the order's own token
            require(address(_request.tokenOut)==_orders[ref].tokenIn, "Order token mismatch");
            require(_request.amount <= qty, "Edit exceeds order quantity");
            qty = Math.sub(qty, _request.amount);
        }
        _orders[ref].qty = qty;
        _prices[ref] = _price;
        if(qty == 0)
            _close(ref);
        return qty;
    }

    function cancelOrder(bytes32 ref, address sender, address tokenOut) public onlyOwner returns(uint256){
        require(_isLive(ref), "Order is already filled");
        require(_orders[ref].party == sender, "Sender is not order creator");
        require(_orders[ref].tokenIn == tokenOut, "Order token mismatch");
        uint256 qty = _orders[ref].qty;
        _close(ref);
        return qty;
    }

    //trades are matched off chain and reported by the balancer manager, within the orders' quantities and limit prices
    function reportTrade(bytes32 _ref, bytes32 _cref, uint256 securityTraded, uint256 currencyTraded) public {
        require(msg.sender==_balancerManager || msg.sender==owner(), "Unauthorized access");
        require(_isLive(_ref) && _isLive(_cref), "Order is not open");
        require(_orders[_ref].party != _orders[_cref].party, "Orders are from the same party");
        require(securityTraded != 0 && currencyTraded != 0, "Nothing traded");
        (bytes32 sellRef, bytes32 buyRef) = _orders[_ref].tokenIn==_security ? (_ref, _cref) : (_cref, _ref);
        require(_orders[sellRef].tokenIn==_security && _orders[buyRef].tokenIn==_currency, "Orders are on the same side");
        //sellers get at least their limit price, buyers pay at most theirs
        require(_prices[sellRef]==0 || currencyTraded >= securityTraded.mulUp(_prices[sellRef]), "Below seller's limit price");
        require(_prices[buyRef]==0 || currencyTraded <= securityTraded.mulDown(_prices[buyRef]), "Above buyer's limit price");
        _fill(sellRef, securityTraded);
        _fill(buyRef, currencyTraded);

        _previousTs = _previousTs + 1;
        uint256 oIndex = _previousTs;
        ITrade.trade memory tradeToReport = ITrade.trade({
            partyRef: _ref,
            partyAddress:  _orders[_ref].party,
            counterpartyRef: _cref,
            dt: oIndex,
            securityTraded: securityTraded,
            currencyTraded: currencyTraded
        });
        address seller = _orders[sellRef].party;
        address buyer = _orders[buyRef].party;
        _tradeRefs[seller][oIndex] = tradeToReport;
        _tradeRefs[buyer][oIndex] = tradeToReport;
        _trades[seller].push(oIndex);
        _trades[buyer].push(oIndex);
        //the seller is owed currency for the security sold, the buyer security for the currency paid
        _claims[seller][oIndex] = Claim({
            token: _currency,
            amount: currencyTraded,
            bptIn: securityTraded,
            orderRef: sellRef,
            counterparty: buyer
        });
        _claims[buyer][oIndex] = Claim({
            token: _security,
            amount: securityTraded,
            bptIn: currencyTraded,
            orderRef: buyRef,
            counterparty: seller
        });
    }

    //claims what a party is owed for a trade, which can be done only once
    function claimTrade(address _party, uint256 _timestamp) external onlyOwner returns(ITrade.trade memory tradeToReport, Claim memory claim){
        claim = _claims[_party][_timestamp];
        require(claim.token != address(0), "No trade to claim");
        tradeToReport = _tradeRefs[_party][_timestamp];
        delete _claims[_party][_timestamp];
        delete _tradeRefs[_party][_timestamp];
        removeTrade(_party, _timestamp);
    }

    function getOrder(bytes32 _ref) external view returns(IOrder.order memory){
        require(msg.sender==owner() || msg.sender==_balancerManager || msg.sender==_orders[_ref].party, "Unauthorized access to orders");
        return _orders[_ref];
    }

    function getTrade(address _party, uint256 _timestamp) external view returns(ITrade.trade memory){
        require(msg.sender==owner() || msg.sender==_party, "Unauthorized access to trades");
        return _tradeRefs[_party][_timestamp];
    }

    function getTrades() external view returns(uint256[] memory){
        return _trades[msg.sender];
    }

    function removeTrade(address _party, uint256 _timestamp) public onlyOwner {
        uint256[] storage trades = _trades[_party];
        for(uint256 i=0; i<trades.length; i++){
            if(trades[i]==_timestamp){
                trades[i] = trades[trades.length - 1];
                trades.pop();
                return;
            }
        }
    }

    function revertTrade(
        bytes32 _orderRef
    ) external override {
        require(msg.sender==_balancerManager || msg.sender==owner(), "Unauthorized access");
        require(_orders[_orderRef].party != address(0), "Order does not exist");
        _orders[_orderRef].status = OrderStatus.Open;
        //push to order book
        if (_orderIndex[_orderRef] == 0)
            _addToOrderbook(_orderRef);
    }

    function orderFilled(bytes32 partyRef, bytes32 counterpartyRef, uint256 executionDate) external override {
        require(msg.sender==_balancerManager || msg.sender==owner(), "Unauthorized access");
        //read the parties before the orders are deleted
        delete _tradeRefs[_orders[partyRef].party][executionDate];
        delete _tradeRefs[_orders[counterpartyRef].party][executionDate];
        //partly filled orders still hold unfilled quantities that can be traded or cancelled
        if(_orders[partyRef].status == IOrder.OrderStatus.Filled)
            delete _orders[partyRef];
        if(_orders[counterpartyRef].status == IOrder.OrderStatus.Filled)
            delete _orders[counterpartyRef];
    }

    //open and partly filled orders can be edited, cancelled and traded
    function _isLive(bytes32 ref) private view returns (bool) {
        return _orders[ref].status == IOrder.OrderStatus.Open || _orders[ref].status == IOrder.OrderStatus.PartlyFilled;
    }

    function _fill(bytes32 ref, uint256 traded) private {
        require(traded <= _orders[ref].qty, "Trade exceeds order quantity");
        _orders[ref].qty = Math.sub(_orders[ref].qty, traded);
        if(_orders[ref].qty == 0){
            _orders[ref].status = IOrder.OrderStatus.Filled;
            _removeFromOrderbook(ref);
        }
        else
            _orders[ref].status = IOrder.OrderStatus.PartlyFilled;
    }

    function _close(bytes32 ref) private {
        _removeFromOrderbook(ref);
        delete _orders[ref];
        delete _prices[ref];
    }

    function _addToOrderbook(bytes32 ref) private {
        _orderbook.push(ref);
        _orderIndex[ref] = _orderbook.length;
    }

    function _removeFromOrderbook(bytes32 ref) private {
        uint256 position = _orderIndex[ref];
        if (position == 0) return;
        uint256 last = _orderbook.length;
        if (position != last) {
            bytes32 moved = _orderbook[last - 1];
            _orderbook[position - 1] = moved;
            _orderIndex[moved] = position;
        }
        _orderbook.pop();
        delete _orderIndex[ref];
    }

}
