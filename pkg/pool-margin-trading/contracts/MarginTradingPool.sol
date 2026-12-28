// Implementation of pool for margin traded security tokens
// (c) Kallol Borah, 2022
//"SPDX-License-Identifier: BUSL1.1"

pragma solidity ^0.7.0;
pragma experimental ABIEncoderV2;

import "./interfaces/ITrade.sol";
import "./interfaces/IMarginOrder.sol";
import "./interfaces/IMarginTradingPoolFactory.sol";
import "./utilities/StringUtils.sol";
import "./Orderbook.sol";

import "@balancer-labs/v2-pool-utils/contracts/BasePool.sol";

import "@balancer-labs/v2-solidity-utils/contracts/math/FixedPoint.sol";
import "@balancer-labs/v2-solidity-utils/contracts/helpers/ERC20Helpers.sol";
import "@balancer-labs/v2-solidity-utils/contracts/openzeppelin/SafeERC20.sol";

import "@balancer-labs/v2-interfaces/contracts/vault/IGeneralPool.sol";
import "@balancer-labs/v2-interfaces/contracts/pool-margin/MarginPoolUserData.sol";
import "@balancer-labs/v2-interfaces/contracts/solidity-utils/helpers/BalancerErrors.sol";

contract MarginTradingPool is BasePool, IGeneralPool {
    using MarginPoolUserData for bytes;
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

    uint256 private immutable _margin;
    uint256 private immutable _collateral;
    uint256 private immutable _minOrderSize;
    uint256 private immutable _swapFee;

    uint256 private immutable _bptIndex;
    uint256 private immutable _securityIndex;
    uint256 private immutable _currencyIndex;

    address payable immutable private _balancerManager;
    IVault _vault;

    //security and currency held for traders (open orders and unclaimed trades), in token decimals:
    //margin and collateral are taken from traders' collateral in the margin issue manager, and not from what they pay in here
    mapping(address => uint256) private _escrowed;

    //set when the balancer manager exits the pool, after which no new orders are taken
    bool private _closed;
    
    event MarginTradeReport(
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

    event MarginOffer(address indexed security, bytes32 securityType, uint256 minOrderSize, address currency, uint256 margin, uint256 collateral, bytes32 CfiCode, address orderBook, address issueManager);  

    event MarginOrderBook(address creator, address tokenIn, address tokenOut, uint256 amountOffered, uint256 priceOffered, uint256 stoplossPrice, uint256 timestamp, bytes32 orderRef);
    
    constructor(
        IVault vault,
        IMarginTradingPoolFactory.FactoryPoolParams memory factoryPoolParams,
        uint256 pauseWindowDuration,
        uint256 bufferPeriodDuration,
        address owner
    )
        BasePool(
            vault,
            IVault.PoolSpecialization.GENERAL,
            factoryPoolParams.name,
            factoryPoolParams.symbol,
            _sortTokens(IERC20(factoryPoolParams.security), IERC20(factoryPoolParams.currency), IERC20(this)),
            new address[](_TOTAL_TOKENS),
            factoryPoolParams.tradeFeePercentage,
            pauseWindowDuration,
            bufferPeriodDuration,
            owner
        )
    {
        // set tokens
        _security = factoryPoolParams.security;
        _currency = factoryPoolParams.currency;

        _vault = vault;

        // Set token indexes
        (uint256 securityIndex, uint256 currencyIndex, uint256 bptIndex) = _getSortedTokenIndexes(
            IERC20(factoryPoolParams.security),
            IERC20(factoryPoolParams.currency),
            IERC20(this)
        );
        _bptIndex = bptIndex;
        _securityIndex = securityIndex;
        _currencyIndex = currencyIndex;

        // set scaling factors
        _scalingFactorSecurity = _computeScalingFactor(IERC20(factoryPoolParams.security));
        _scalingFactorCurrency = _computeScalingFactor(IERC20(factoryPoolParams.currency));

        _margin = factoryPoolParams.margin;
        _collateral = factoryPoolParams.collateral;
        _minOrderSize = factoryPoolParams.minOrderSize;

        //swap fee
        _swapFee = factoryPoolParams.tradeFeePercentage;

        _balancerManager = payable(owner);

        _orderbook = new Orderbook(payable(owner), factoryPoolParams.security, factoryPoolParams.currency, address(this));

        emit MarginOffer(factoryPoolParams.security, factoryPoolParams.securityType, factoryPoolParams.minOrderSize, factoryPoolParams.currency, factoryPoolParams.margin, factoryPoolParams.collateral, factoryPoolParams.cficode, address(_orderbook), owner);
    }

    function getFee() external view returns(uint256){
        return _swapFee;
    }

    function getMargin() external view returns(uint256){
        return _margin;
    }

    function getCollateral() external view returns(uint256){
        return _collateral;
    }

    function getOrderbook() external view returns (address) {
        return address(_orderbook);
    }

    function getSecurity() external view returns (address) {
        return _security;
    }

    function getCurrency() external view returns (address) {
        return _currency;
    }

    function getMinOrderSize() external view returns (uint256) {
        return _minOrderSize;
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
        request.amount = _upscale(request.amount, scalingFactors[indexIn]);

        if(request.tokenIn==IERC20(_currency))
            require(balances[_currencyIndex]>=request.amount, "Insufficient currency balance");
        else if(request.tokenIn==IERC20(_security))
            require(balances[_securityIndex]>=request.amount, "Insufficient security balance");
        else if(request.tokenIn==IERC20(this))
            require(balances[_bptIndex]>=request.amount, "Insufficient pool token balance");

        _require(request.userData.length != 0, Errors.UNHANDLED_BY_SECONDARY_POOL);
        (bytes32 otype, uint256 tp) = abi.decode(request.userData, (bytes32, uint256));
        if(otype == "")
            //claim of a trade
            return _claim(request, tp, scalingFactors[indexOut]);
        else if(otype == keccak256(abi.encodePacked("Limit")) && tp!=0)
            //in a limit order, price is specified by the user
            return _newOrder(request, balances, IMarginOrder.Params({ trade: IMarginOrder.OrderType.Limit, price: tp }), scalingFactors[indexOut]);
        else if(otype == keccak256(abi.encodePacked("Market")))
            //market orders carry the last settled price from the Dapp 
            return _newOrder(request, balances, IMarginOrder.Params({ trade: IMarginOrder.OrderType.Market, price: tp }), scalingFactors[indexOut]);
        else if(tp == 0)
            //cancel order with otype having order ref [hash value]
            return _cancel(request, otype, scalingFactors[indexOut]);
        else
            //edit order with otype having order ref [hash value]
            return _edit(request, balances, otype, tp, scalingFactors[indexOut]);
    }

    //stop loss price with constraints of margin and collateral obligation
    function _stoploss(uint256 price) private view returns (uint256) {
        return FixedPoint.sub(price, FixedPoint.mulDown(price, FixedPoint.add(_margin, _collateral)));
    }

    function _newOrder(
        SwapRequest memory request,
        uint256[] memory balances,
        IMarginOrder.Params memory params,
        uint256 scalingFactorOut
    ) private returns (uint256) {
        require(request.amount >= _minOrderSize, "Order below minimum size");
        // requested tokens can either be security or cash but token out always need to be bpt 
        _require((request.tokenIn == IERC20(_security) || request.tokenIn == IERC20(_currency)) 
                    && request.tokenOut == IERC20(this), Errors.UNHANDLED_BY_SECONDARY_POOL);
        _require(balances[_bptIndex] > request.amount, Errors.INSUFFICIENT_INTERNAL_BALANCE);
        //the whole amount paid in is ordered
        uint256 paidIn = request.amount;
        bytes32 ref = _orderbook.newOrder(request, params);
        emit MarginOrderBook(request.from, address(request.tokenIn), address(request.tokenOut), paidIn, params.price, _stoploss(params.price), block.timestamp, ref);
        // bpt tokens equivalent to amount paid in are exiting the Pool, so we round down.
        return _downscaleDown(paidIn, scalingFactorOut);
    }

    function _claim(SwapRequest memory request, uint256 tp, uint256 scalingFactorOut) private returns (uint256) {
        _require(request.tokenIn == IERC20(this), Errors.UNHANDLED_BY_SECONDARY_POOL);
        require(_orderbook.hasClaim(request.from, tp), "No trade to claim");
        (ITrade.trade memory tradeToReport, Orderbook.Claim memory claim) = _orderbook.claimTrade(request.from, tp);
        require(address(request.tokenOut) == claim.token, "Trade can not be claimed in this token");
        require(request.amount == claim.bptIn, "Insufficient pool tokens swapped in");
        bool sell = claim.token == _currency;
        emit MarginTradeReport(
            _security,
            claim.orderRef,
            sell ? request.from : claim.counterparty,
            sell ? claim.counterparty : request.from,
            sell ? bytes32("Sell") : bytes32("Buy"),
            tradeToReport.currencyTraded.divDown(tradeToReport.securityTraded),
            _currency,
            claim.amount,
            tradeToReport.dt
        );
        // The amount given is for token out, the amount calculated is for token in
        return _downscaleDown(claim.amount, scalingFactorOut);
    }

    function _cancel(SwapRequest memory request, bytes32 ref, uint256 scalingFactorOut) private returns (uint256) {
        _require((request.tokenOut == IERC20(_security) || request.tokenOut == IERC20(_currency)) 
                    && request.tokenIn == IERC20(this), Errors.UNHANDLED_BY_SECONDARY_POOL);
        uint256 amount = _orderbook.cancelOrder(ref, request.from, address(request.tokenOut));
        require(amount==request.amount, "Insufficient pool tokens swapped in");
        emit MarginOrderBook(request.from, address(request.tokenIn), address(request.tokenOut), request.amount, 0, amount, block.timestamp, ref);
        // The amount given is for token out, the amount calculated is for token in
        return _downscaleDown(amount, scalingFactorOut);
    }

    function _edit(
        SwapRequest memory request,
        uint256[] memory balances,
        bytes32 ref,
        uint256 tp,
        uint256 scalingFactorOut
    ) private returns (uint256) {
        if (request.tokenIn == IERC20(this)) {
            //order is reduced by the pool tokens paid in, and as much of the order's token is paid out
            _orderbook.editOrder(ref, tp, request);
            emit MarginOrderBook(request.from, address(request.tokenIn), address(request.tokenOut), request.amount, tp, _stoploss(tp), block.timestamp, ref);
            return _downscaleDown(request.amount, scalingFactorOut);
        }
        _require(request.tokenOut == IERC20(this), Errors.UNHANDLED_BY_SECONDARY_POOL);
        require(balances[_bptIndex] >= request.amount, "INSUFFICIENT_INTERNAL_BALANCE");
        //the whole amount paid in is added to the order
        uint256 paidIn = request.amount;
        _orderbook.editOrder(ref, tp, request);
        emit MarginOrderBook(request.from, address(request.tokenIn), address(request.tokenOut), paidIn, tp, _stoploss(tp), block.timestamp, ref);
        // bpt tokens equivalent to amount paid in are exiting the Pool, so we round down.
        return _downscaleDown(paidIn, scalingFactorOut);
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
        MarginPoolUserData.ExitKind kind = userData.exitKind();
        if (kind != MarginPoolUserData.ExitKind.EXACT_BPT_IN_FOR_TOKENS_OUT) {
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
