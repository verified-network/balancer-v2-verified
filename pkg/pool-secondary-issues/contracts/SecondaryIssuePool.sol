// Implementation of pool for secondary issues of security tokens that support multiple order types
// (c) Kallol Borah, 2022
//"SPDX-License-Identifier: BUSL1.1"

pragma solidity ^0.7.0;
pragma experimental ABIEncoderV2;

import "./Orderbook.sol";

import "./interfaces/IOrder.sol";
import "./interfaces/ITrade.sol";
import "./interfaces/ISettlor.sol";
import "./utilities/StringUtils.sol";

import "@balancer-labs/v2-pool-utils/contracts/BasePool.sol";

import "@balancer-labs/v2-solidity-utils/contracts/helpers/ERC20Helpers.sol";
import "@balancer-labs/v2-solidity-utils/contracts/openzeppelin/SafeERC20.sol";
import "@balancer-labs/v2-solidity-utils/contracts/math/FixedPoint.sol";

import "@balancer-labs/v2-interfaces/contracts/pool-secondary/SecondaryPoolUserData.sol";
import "@balancer-labs/v2-interfaces/contracts/vault/IGeneralPool.sol";
import "@balancer-labs/v2-interfaces/contracts/solidity-utils/helpers/BalancerErrors.sol";

contract SecondaryIssuePool is BasePool, IGeneralPool {
    using SecondaryPoolUserData for bytes;
    using SafeERC20 for IERC20;
    using FixedPoint for uint256;
    using StringUtils for string;

    Orderbook public _orderbook;
    
    address private immutable _security;
    address private immutable _currency;

    uint256 private constant _TOTAL_TOKENS = 3; //Security token, Currency token (ie, paired token), Balancer pool token

    uint256 private constant _INITIAL_BPT_SUPPLY = 2**(112) - 1;
    uint256 private constant _DEFAULT_MINIMUM_BPT = 1e6;

    uint256 private immutable _scalingFactorSecurity;
    uint256 private immutable _scalingFactorCurrency;

    uint256 private immutable _MIN_ORDER_SIZE;

    uint256 private immutable _bptIndex;
    uint256 private immutable _securityIndex;
    uint256 private immutable _currencyIndex;

    address payable immutable private _balancerManager;
    IVault _vault;

    //security and currency held for traders (open orders and unclaimed trades), in token decimals
    mapping(address => uint256) private _escrowed;

    //set when the balancer manager exits the pool, after which no new orders are taken
    bool private _closed;
    
    event TradeReport(
        address indexed security,
        bytes32 orderRef,
        address party,
        address counterparty,
        bytes32 orderType,
        uint256 price,
        address currency,
        uint256 amount,
        uint256 executionDate
    );

    event OrderBook(address creator, address tokenIn, address tokenOut, uint256 amountOffered, uint256 priceOffered, uint256 timestamp, bytes32 orderRef);

    event Offer(address indexed security, uint256 minOrderSize, address currency, address orderBook, address issueManager);  

    constructor(
        IVault vault,
        string memory name,
        string memory symbol,
        address security,
        address currency,
        uint256 minOrderSize,
        uint256 tradeFeePercentage,
        uint256 pauseWindowDuration,
        uint256 bufferPeriodDuration,
        address owner
    )
        BasePool(
            vault,
            IVault.PoolSpecialization.GENERAL,
            name,
            symbol,
            _sortTokens(IERC20(security), IERC20(currency), IERC20(this)),
            new address[](_TOTAL_TOKENS),
            tradeFeePercentage,
            pauseWindowDuration,
            bufferPeriodDuration,
            owner
        )
    {
        // set tokens
        _security = security;
        _currency = currency;
        _vault = vault;
        
        // Set token indexes
        (uint256 securityIndex, uint256 currencyIndex, uint256 bptIndex) = _getSortedTokenIndexes(
            IERC20(security),
            IERC20(currency),
            IERC20(this)
        );
        _bptIndex = bptIndex;
        _securityIndex = securityIndex;
        _currencyIndex = currencyIndex;

        // set scaling factors
        _scalingFactorSecurity = _computeScalingFactor(IERC20(security));
        _scalingFactorCurrency = _computeScalingFactor(IERC20(currency));

        _MIN_ORDER_SIZE = minOrderSize;

        _balancerManager = payable(owner);

        _orderbook = new Orderbook(payable(owner), security, currency, address(this));

        emit Offer(security, minOrderSize, currency, address(_orderbook), owner);
    }

    function getSecurity() external view returns (address) {
        return _security;
    }

    function getCurrency() external view returns (address) {
        return _currency;
    }

    function getMinOrderSize() external view returns (uint256) {
        return _MIN_ORDER_SIZE;
    }

    function getEscrowed(address token) external view returns (uint256) {
        return _escrowed[token];
    }

    function isClosed() external view returns (bool) {
        return _closed;
    }

    function onSwap(
        SwapRequest memory request,
        uint256[] memory balances,
        uint256 indexIn,
        uint256 indexOut
    ) public override onlyVault(request.poolId) whenNotPaused returns (uint256 amountOut) {
        require(request.kind == IVault.SwapKind.GIVEN_IN, "Invalid swap");
        uint256 amountIn = request.amount;
        address tokenIn = address(request.tokenIn);
        address tokenOut = address(request.tokenOut);
        amountOut = _swap(request, balances, indexIn, indexOut);
        //security or currency paid in is held for the trader, and what is paid out must have been held for traders
        if(tokenIn == _security || tokenIn == _currency){
            require(!_closed, "Pool is closed");
            _escrowed[tokenIn] = Math.add(_escrowed[tokenIn], amountIn);
        }
        if(tokenOut == _security || tokenOut == _currency)
            _escrowed[tokenOut] = Math.sub(_escrowed[tokenOut], amountOut);
    }

    function _swap(
        SwapRequest memory request,
        uint256[] memory balances,
        uint256 indexIn,
        uint256 indexOut
    ) private returns (uint256) {
        require(request.tokenOut == IERC20(_currency) ||
                request.tokenOut == IERC20(_security) ||
                request.tokenOut == IERC20(this) ||
                request.tokenIn == IERC20(_currency) ||
                request.tokenIn == IERC20(_security) ||
                request.tokenIn == IERC20(this), "Invalid swapped tokens");

        uint256[] memory scalingFactors = _scalingFactors();
        _upscaleArray(balances, scalingFactors);
        
        IOrder.Params memory params;
        bytes32 otype;
        uint256 tp;
        bytes32 ref;
        uint256 amount;        

        request.amount = _upscale(request.amount, scalingFactors[indexIn]);

        if(request.tokenIn==IERC20(_currency) && request.kind==IVault.SwapKind.GIVEN_IN)
            require(balances[_currencyIndex]>=request.amount, "Insufficient currency balance");
        else if(request.tokenIn==IERC20(_security) && request.kind==IVault.SwapKind.GIVEN_IN)
            require(balances[_securityIndex]>=request.amount, "Insufficient security balance");
        else if(request.tokenIn==IERC20(this) && request.kind==IVault.SwapKind.GIVEN_IN)
            require(balances[_bptIndex]>=request.amount, "Insufficient pool token balance");

        if(request.userData.length!=0){
            (otype, tp) = abi.decode(request.userData, (bytes32, uint256));
            ref = "Limit";    
            if(otype == ""){
                //claim of a trade, with pool tokens paid in for what the party is owed
                return _claimTrade(request, tp, scalingFactors[indexOut]);
            }
            else if(otype == ref && tp!=0){ 
                // is a limit order
                params = IOrder.Params({
                    trade: IOrder.OrderType.Limit,
                    price: tp 
                });                    
            }
            else if(otype.length == 32 && tp == 0){
                //cancel order with otype having order ref [hash value]
                if ((request.tokenOut == IERC20(_security) || request.tokenOut == IERC20(_currency)) 
                        && request.tokenIn == IERC20(this) && request.kind==IVault.SwapKind.GIVEN_IN) {
                    amount = _orderbook.cancelOrder(otype, request.from, address(request.tokenOut));
                    require(amount==request.amount, "Insufficient pool tokens swapped in");
                    emit OrderBook(request.from, address(request.tokenIn), address(request.tokenOut), request.amount, tp, block.timestamp, otype);
                    // The amount given is for token out, the amount calculated is for token in
                    return _downscaleDown(amount, scalingFactors[indexOut]);
                } 
                else
                    _revert(Errors.UNHANDLED_BY_SECONDARY_POOL);
            }
            else if(otype.length == 32 && tp != 0){
                //edit order with otype having order ref [hash value]
                if (request.tokenIn == IERC20(this) && request.kind==IVault.SwapKind.GIVEN_IN) {
                    //order is reduced by the pool tokens paid in, and as much of the order's token is paid out
                    amount = _orderbook.editOrder(otype, tp, request);
                    emit OrderBook(request.from, address(request.tokenOut), address(request.tokenIn), amount, tp, block.timestamp, otype);
                    //security or currency tokens are paid out for bpt to be paid in
                    return _downscaleDown(request.amount, scalingFactors[indexOut]);
                } 
                else if (request.tokenOut == IERC20(this) && request.kind==IVault.SwapKind.GIVEN_IN) {
                    //request amount (security, currency) is more than original amount, so additional BPT is paid out from the pool
                    require(balances[_bptIndex] >= request.amount, "INSUFFICIENT_INTERNAL_BALANCE");
                    amount = _orderbook.editOrder(otype, tp, request);
                    emit OrderBook(request.from, address(request.tokenIn), address(request.tokenOut), amount, tp, block.timestamp, otype);
                    // bpt tokens equivalent to amount requested adjusted to existing amount are exiting the Pool, so we round down.
                    return _downscaleDown(request.amount, scalingFactors[indexOut]);  
                }
                else
                    _revert(Errors.UNHANDLED_BY_SECONDARY_POOL);
            }
            else
                _revert(Errors.UNHANDLED_BY_SECONDARY_POOL);
        }else{ 
            //by default, any order without price specified is a market order
            params = IOrder.Params({
                trade: IOrder.OrderType.Market,
                price: 0
            });
        }  

        require(request.amount >= _MIN_ORDER_SIZE, "Order below minimum size");

        if ((request.tokenIn == IERC20(_security) || request.tokenIn == IERC20(_currency)) 
            && request.tokenOut == IERC20(this) && request.kind == IVault.SwapKind.GIVEN_IN) {
            if(balances[_bptIndex] > request.amount){
                balances[_bptIndex] = Math.sub(balances[_bptIndex], request.amount);
                ref = _orderbook.newOrder(request, params);
            }       
            else
                _revert(Errors.INSUFFICIENT_INTERNAL_BALANCE);
        } 
        else {
            _revert(Errors.UNHANDLED_BY_SECONDARY_POOL);
        }
            
        emit OrderBook(request.from, address(request.tokenIn), address(request.tokenOut), request.amount, params.price, block.timestamp, ref);
        
        // bpt tokens equivalent to amount requested are exiting the Pool, so we round down.
        return _downscaleDown(request.amount, scalingFactors[indexOut]);
    }

    function _claimTrade(SwapRequest memory request, uint256 tp, uint256 scalingFactorOut) private returns (uint256) {
        _require(request.tokenIn == IERC20(this), Errors.UNHANDLED_BY_SECONDARY_POOL);
        (ITrade.trade memory tradeToReport, Orderbook.Claim memory claim) = _orderbook.claimTrade(request.from, tp);
        require(address(request.tokenOut) == claim.token, "Trade can not be claimed in this token");
        require(request.amount == claim.bptIn, "Insufficient pool tokens swapped in");
        bool sell = claim.token == _currency;
        emit TradeReport(
            _security,
            claim.orderRef,
            sell ? request.from : claim.counterparty,
            sell ? claim.counterparty : request.from,
            sell ? bytes32("Sell") : bytes32("Buy"),
            tradeToReport.securityTraded == 0 ? 0 : tradeToReport.currencyTraded.divDown(tradeToReport.securityTraded),
            _currency,
            claim.amount,
            tradeToReport.dt
        );
        // the order book records amounts scaled to 18 decimals, and the manager settles them in the decimals of the tokens
        tradeToReport.securityTraded = _downscaleDown(tradeToReport.securityTraded, _scalingFactorSecurity);
        tradeToReport.currencyTraded = _downscaleDown(tradeToReport.currencyTraded, _scalingFactorCurrency);
        ISettlor(_balancerManager).requestSettlement(tradeToReport, _orderbook);
        // The amount given is for token out, the amount calculated is for token in
        return _downscaleDown(claim.amount, scalingFactorOut);
    }

    function _onInitializePool(
        bytes32,
        address sender,
        address recipient,
        uint256[] memory,
        bytes memory userData
    ) internal view override whenNotPaused returns (uint256, uint256[] memory) {
        //on initialization, pool simply premints max BPT supply possible
        address balancerManager = _balancerManager;
        _require(sender == balancerManager, Errors.INVALID_INITIALIZATION);
        _require(recipient == payable(balancerManager), Errors.INVALID_INITIALIZATION);

        uint256[] memory amountsIn = userData.joinKind();
        amountsIn[_currencyIndex] = _upscale(amountsIn[_currencyIndex], _scalingFactorCurrency);
        uint256 bptAmountOut = _INITIAL_BPT_SUPPLY;
        return (bptAmountOut, amountsIn);
    }

    function _onJoinPool(
        bytes32,
        address,
        address,
        uint256[] memory,
        uint256,
        uint256,
        uint256[] memory,
        bytes memory
    ) internal pure override returns (uint256, uint256[] memory) {
        //joins are not supported as this pool supports an order book only
        _revert(Errors.UNHANDLED_BY_SECONDARY_POOL);
    }

    function _onExitPool(
        bytes32,
        address sender,
        address,
        uint256[] memory balances,
        uint256,
        uint256,
        uint256[] memory,
        bytes memory userData
    ) internal override returns (uint256 bptAmountIn, uint256[] memory amountsOut) {
        //only the balancer manager can close the pool
        _require(sender == _balancerManager, Errors.UNHANDLED_BY_SECONDARY_POOL);
        SecondaryPoolUserData.ExitKind kind = userData.exitKind();
        if (kind != SecondaryPoolUserData.ExitKind.EXACT_BPT_IN_FOR_TOKENS_OUT) {
            //usually exit pool reverts
            _revert(Errors.UNHANDLED_BY_SECONDARY_POOL);
        } else {
            (bptAmountIn, amountsOut) = _exit(balances, userData);
            _closed = true;
        }
    }

    function _exit(uint256[] memory balances, bytes memory userData)
        private
        view
        returns (uint256, uint256[] memory)
    {   
        uint256 bptAmountIn = userData.exactBptInForTokensOut();
        uint256[] memory amountsOut = new uint256[](balances.length);
        //what is held for traders stays in the pool to be claimed or cancelled, and so do the pool tokens
        //that traders pay in to do so. Balances are upscaled, so are the amounts held for traders.
        amountsOut[_securityIndex] = Math.sub(balances[_securityIndex], _upscale(_escrowed[_security], _scalingFactorSecurity));
        amountsOut[_currencyIndex] = Math.sub(balances[_currencyIndex], _upscale(_escrowed[_currency], _scalingFactorCurrency));
        return (bptAmountIn, amountsOut);
    }

    function _getMaxTokens() internal pure override returns (uint256) {
        return _TOTAL_TOKENS;
    }

    function _getTotalTokens() internal view virtual override returns (uint256) {
        return _TOTAL_TOKENS;
    }

    function _scalingFactor(IERC20 token) internal view virtual override returns (uint256) {
        if (token == IERC20(_security)){
            return _scalingFactorSecurity;
        }
        else if(token == IERC20(_currency)){
            return _scalingFactorCurrency;
        }
        else if(token == this){
            return FixedPoint.ONE;
        }
         else {
            _revert(Errors.INVALID_TOKEN);
        }
    }

    function _scalingFactors() internal view virtual override returns (uint256[] memory) {
        uint256 numTokens = _getMaxTokens();
        uint256[] memory scalingFactors = new uint256[](numTokens);
        for(uint256 i = 0; i < numTokens; i++) {
            if(i==_securityIndex){
                scalingFactors[i] = _scalingFactorSecurity;
            }
            else if(i==_currencyIndex){
                scalingFactors[i] = _scalingFactorCurrency;
            }
            else if(i==_bptIndex){
                scalingFactors[i] = FixedPoint.ONE;
            }
        }
        return scalingFactors;
    }

    // Recovery mode exits are not supported: tokens leave the pool only through the manager's exits
    function _doRecoveryModeExit(
        uint256[] memory,
        uint256,
        bytes memory
    ) internal pure override returns (uint256, uint256[] memory) {
        _revert(Errors.UNIMPLEMENTED);
    }
}
