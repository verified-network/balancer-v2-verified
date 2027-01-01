// Exploit and regression tests for the margin trading pool and its order book
//"SPDX-License-Identifier: BUSL1.1"

pragma solidity ^0.7.0;
pragma experimental ABIEncoderV2;

import "./TestUtils.sol";

import "@balancer-labs/v2-vault/contracts/Vault.sol";
import "@balancer-labs/v2-interfaces/contracts/solidity-utils/misc/IWETH.sol";

import "../../contracts/MarginTradingPool.sol";

contract MarginTradingPoolTest {
    Vm private constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    uint256 private constant _INITIAL_BPT_SUPPLY = 2**(112) - 1;
    uint256 private constant _DEFAULT_MINIMUM_BPT = 1e6;
    uint256 private constant SEED = 1000e18;

    bytes32 private constant ORDERBOOK_EVENT =
        keccak256("MarginOrderBook(address,address,address,uint256,uint256,uint256,uint256,bytes32)");

    Vault private vault;
    TestToken private sec;
    TestToken private cur;
    MarginTradingPool private pool;
    Orderbook private book;
    bytes32 private poolId;
    address private bpt;

    address private constant alice = address(0xA11CE);
    address private constant bob = address(0xB0B);
    address private constant mallory = address(0xBAD);

    function setUp() public {
        vault = new Vault(new AllowAllAuthorizer(), IWETH(address(0)), 0, 0);
        sec = new TestToken("Security", "SEC");
        cur = new TestToken("Currency", "USD");
        // margin and collateral of 10% each, which the margin issue manager takes from traders' collateral: none of what is paid in here is held aside
        pool = new MarginTradingPool(
            vault,
            IMarginTradingPoolFactory.FactoryPoolParams({
                name: "Pool",
                symbol: "BPT",
                security: address(sec),
                securityType: "Equity",
                currency: address(cur),
                cficode: "ESXXXX",
                minOrderSize: 1,
                margin: 0.1e18,
                collateral: 0.1e18,
                tradeFeePercentage: 1e12
            }),
            0,
            0,
            address(this)
        );
        poolId = pool.getPoolId();
        book = pool._orderbook();
        bpt = address(pool);

        // the test contract is the pool's balancer manager, seeds the pool and reports trades matched off chain
        sec.mint(address(this), SEED);
        cur.mint(address(this), SEED);
        sec.approve(address(vault), uint256(-1));
        cur.approve(address(vault), uint256(-1));

        (IERC20[] memory tokens, , ) = vault.getPoolTokens(poolId);
        uint256[] memory maxAmountsIn = new uint256[](tokens.length);
        for (uint256 i = 0; i < tokens.length; i++) {
            if (address(tokens[i]) == address(sec)) maxAmountsIn[i] = SEED;
            else if (address(tokens[i]) == address(cur)) maxAmountsIn[i] = SEED;
            else maxAmountsIn[i] = _INITIAL_BPT_SUPPLY - _DEFAULT_MINIMUM_BPT;
        }
        vault.joinPool(
            poolId,
            address(this),
            address(this),
            IVault.JoinPoolRequest({
                assets: _assets(tokens),
                maxAmountsIn: maxAmountsIn,
                userData: abi.encode(MarginPoolUserData.JoinKind.INIT, maxAmountsIn),
                fromInternalBalance: false
            })
        );

        address[3] memory traders = [alice, bob, mallory];
        for (uint256 i = 0; i < traders.length; i++) {
            sec.mint(traders[i], 1000e18);
            cur.mint(traders[i], 10000e18);
            vm.prank(traders[i]);
            sec.approve(address(vault), uint256(-1));
            vm.prank(traders[i]);
            cur.approve(address(vault), uint256(-1));
        }
    }

    // ---------------------------------------------------------------- helpers

    function _assets(IERC20[] memory tokens) private pure returns (IAsset[] memory assets) {
        assets = new IAsset[](tokens.length);
        for (uint256 i = 0; i < tokens.length; i++) assets[i] = IAsset(address(tokens[i]));
    }

    function _swap(
        address from,
        address tokenIn,
        address tokenOut,
        uint256 amount,
        bytes memory data
    ) private returns (uint256) {
        IVault.SingleSwap memory single = IVault.SingleSwap({
            poolId: poolId,
            kind: IVault.SwapKind.GIVEN_IN,
            assetIn: IAsset(tokenIn),
            assetOut: IAsset(tokenOut),
            amount: amount,
            userData: data
        });
        IVault.FundManagement memory funds = IVault.FundManagement({
            sender: from,
            fromInternalBalance: false,
            recipient: payable(from),
            toInternalBalance: false
        });
        vm.prank(from);
        return vault.swap(single, funds, 0, uint256(-1));
    }

    function _limit(uint256 price) private pure returns (bytes memory) {
        return abi.encode(keccak256(abi.encodePacked("Limit")), price);
    }

    function _market(uint256 lastPrice) private pure returns (bytes memory) {
        return abi.encode(keccak256(abi.encodePacked("Market")), lastPrice);
    }

    function _order(
        address from,
        address tokenIn,
        uint256 amount,
        bytes memory data
    ) private returns (bytes32 ref) {
        vm.recordLogs();
        _swap(from, tokenIn, bpt, amount, data);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(pool) && logs[i].topics[0] == ORDERBOOK_EVENT) {
                (, , , , , , , ref) = abi.decode(
                    logs[i].data,
                    (address, address, address, uint256, uint256, uint256, uint256, bytes32)
                );
            }
        }
        require(ref != bytes32(0), "no order ref");
    }

    // reports a trade as the margin issue manager does, falling back to the order book's original signature
    function _tryReport(
        bytes32 ref,
        bytes32 cref,
        uint256 securityTraded,
        uint256 currencyTraded
    ) private returns (bool ok) {
        (ok, ) = address(book).call(
            abi.encodeWithSignature(
                "reportTrade(bytes32,bytes32,uint256,uint256,uint256)",
                ref,
                cref,
                securityTraded,
                currencyTraded,
                block.timestamp
            )
        );
        if (!ok) {
            (ok, ) = address(book).call(
                abi.encodeWithSignature("reportTrade(bytes32,bytes32,uint256,uint256)", ref, cref, securityTraded, currencyTraded)
            );
        }
    }

    function _report(
        bytes32 ref,
        bytes32 cref,
        uint256 securityTraded,
        uint256 currencyTraded
    ) private {
        require(_tryReport(ref, cref, securityTraded, currencyTraded), "trade report failed");
    }

    function _trades(address party) private returns (uint256[] memory) {
        vm.prank(party);
        return book.getTrades();
    }

    function _claim(
        address party,
        address tokenOut,
        uint256 bptIn,
        uint256 dt
    ) private returns (uint256) {
        return _swap(party, bpt, tokenOut, bptIn, abi.encode(bytes32(""), dt));
    }

    function _cancel(
        address party,
        address tokenOut,
        uint256 bptIn,
        bytes32 ref
    ) private returns (uint256) {
        return _swap(party, bpt, tokenOut, bptIn, abi.encode(ref, uint256(0)));
    }

    function _exitRequest() private view returns (IVault.ExitPoolRequest memory) {
        (IERC20[] memory tokens, , ) = vault.getPoolTokens(poolId);
        return
            IVault.ExitPoolRequest({
                assets: _assets(tokens),
                minAmountsOut: new uint256[](tokens.length),
                userData: abi.encode(MarginPoolUserData.ExitKind.EXACT_BPT_IN_FOR_TOKENS_OUT, uint256(0)),
                toInternalBalance: false
            });
    }

    function _bal(address token, address who) private view returns (uint256) {
        return IERC20(token).balanceOf(who);
    }

    function _eq(uint256 a, uint256 b, string memory what) private pure {
        require(a == b, what);
    }

    // alice offers 10 SEC at 8, bob bids 100 USD at 8, and the manager reports a match of 10 SEC for 80 USD
    function _trade() private returns (bytes32 sellRef, bytes32 buyRef, uint256 dt) {
        sellRef = _order(alice, address(sec), 10e18, _limit(8e18));
        buyRef = _order(bob, address(cur), 100e18, _limit(8e18));
        _report(buyRef, sellRef, 10e18, 80e18);
        dt = _trades(alice)[0];
    }

    // ---------------------------------------------------------------- exploits

    // Exploit 5: pool tokens of any order could be swapped 1:1 for currency by naming a trade that does not exist
    function testCannotTakeCurrencyWithoutATrade() public {
        _order(alice, address(sec), 10e18, _limit(8e18));
        vm.expectRevert();
        _claim(alice, address(cur), 10e18, 0);
    }

    // margin is taken from collateral in the margin issue manager: a buy order is for all the currency paid in, and nothing is held aside to claim
    function testBuyOrderIsForAllCurrencyPaidIn() public {
        bytes32 ref = _order(bob, address(cur), 100e18, _limit(8e18));
        vm.expectRevert();
        _claim(bob, address(cur), 20e18, 0);
        vm.expectRevert();
        _cancel(bob, address(cur), 101e18, ref);
        _eq(_cancel(bob, address(cur), 100e18, ref), 100e18, "cancel returns all 100 USD paid in");
    }

    // the margin issue manager reports trades with an execution time
    function testManagerReportSignature() public {
        bytes32 sellRef = _order(alice, address(sec), 10e18, _limit(8e18));
        bytes32 buyRef = _order(bob, address(cur), 100e18, _limit(8e18));
        (bool ok, ) = address(book).call(
            abi.encodeWithSignature(
                "reportTrade(bytes32,bytes32,uint256,uint256,uint256)",
                buyRef,
                sellRef,
                10e18,
                80e18,
                block.timestamp
            )
        );
        require(ok, "manager's trade report reverts");
    }

    function testStrangerCannotReportTrade() public {
        bytes32 sellRef = _order(alice, address(sec), 10e18, _limit(8e18));
        bytes32 own = _order(mallory, address(cur), 10e18, _limit(8e18));
        vm.prank(mallory);
        (bool ok, ) = address(book).call(
            abi.encodeWithSignature("reportTrade(bytes32,bytes32,uint256,uint256,uint256)", own, sellRef, 10e18, 1e18, block.timestamp)
        );
        require(!ok, "stranger reported a trade");
        vm.prank(mallory);
        (ok, ) = address(book).call(
            abi.encodeWithSignature("reportTrade(bytes32,bytes32,uint256,uint256)", own, sellRef, 10e18, 1e18)
        );
        require(!ok, "stranger reported a trade");
    }

    // Reported trades must stay within the orders' quantities, and pair a buy with a sell
    function testReportedTradeWithinOrderQuantity() public {
        bytes32 sellRef = _order(alice, address(sec), 10e18, _limit(8e18));
        bytes32 buyRef = _order(bob, address(cur), 100e18, _limit(8e18));
        require(!_tryReport(buyRef, sellRef, 10e18, 101e18), "trade over the buy order's quantity reported");
        require(!_tryReport(buyRef, sellRef, 11e18, 80e18), "trade over the sell order's quantity reported");
    }

    function testReportedTradeNeedsOppositeOrders() public {
        bytes32 a = _order(alice, address(sec), 10e18, _limit(8e18));
        bytes32 b = _order(bob, address(sec), 10e18, _limit(8e18));
        require(!_tryReport(a, b, 10e18, 80e18), "trade between two sell orders reported");
    }

    function testTradeCannotBeClaimedTwice() public {
        (, , uint256 dt) = _trade();
        _eq(_claim(alice, address(cur), 10e18, dt), 80e18, "first claim pays 80 USD");
        _order(alice, address(sec), 10e18, _limit(1000e18));
        vm.expectRevert();
        _claim(alice, address(cur), 10e18, dt);
    }

    function testBuyerCannotClaimCurrency() public {
        (, bytes32 buyRef, uint256 dt) = _trade();
        vm.expectRevert();
        _claim(bob, address(cur), 10e18, dt);
        _eq(_claim(bob, address(sec), 80e18, dt), 10e18, "buyer receives 10 SEC");
        _eq(_claim(alice, address(cur), 10e18, dt), 80e18, "seller receives 80 USD");
        _eq(_cancel(bob, address(cur), 20e18, buyRef), 20e18, "buyer cancels the 20 USD not traded");
    }

    // Cancelling checked the order's creator against the pool, so no order could ever be cancelled
    function testOrderCanBeCancelled() public {
        bytes32 ref = _order(alice, address(sec), 10e18, _limit(8e18));
        vm.expectRevert();
        _cancel(alice, address(cur), 10e18, ref);
        vm.expectRevert();
        _cancel(mallory, address(sec), 10e18, ref);
        _eq(_cancel(alice, address(sec), 10e18, ref), 10e18, "cancel returns 10 SEC");
    }

    function testBuyOrderCanBeCancelled() public {
        bytes32 ref = _order(bob, address(cur), 100e18, _market(8e18));
        _eq(_cancel(bob, address(cur), 100e18, ref), 100e18, "cancel returns the 100 USD ordered");
    }

    function testEditDownPaysAmountReduced() public {
        bytes32 ref = _order(alice, address(sec), 10e18, _limit(8e18));
        _eq(_swap(alice, bpt, address(sec), 4e18, abi.encode(ref, uint256(8e18))), 4e18, "edit down pays 4 SEC");
        _eq(_cancel(alice, address(sec), 6e18, ref), 6e18, "cancel returns the remaining 6 SEC");
    }

    function testEditUpRequiresOrderToken() public {
        bytes32 ref = _order(alice, address(sec), 10e18, _limit(8e18));
        vm.expectRevert();
        _swap(alice, address(cur), bpt, 10e18, abi.encode(ref, uint256(8e18)));
        _swap(alice, address(sec), bpt, 5e18, abi.encode(ref, uint256(8e18)));
        _eq(_cancel(alice, address(sec), 15e18, ref), 15e18, "cancel returns 15 SEC");
    }

    function testPartlyFilledOrderCanBeCancelled() public {
        bytes32 sellRef = _order(alice, address(sec), 10e18, _limit(8e18));
        bytes32 buyRef = _order(bob, address(cur), 50e18, _limit(8e18));
        _report(buyRef, sellRef, 5e18, 40e18);
        uint256 dt = _trades(alice)[0];
        _eq(_claim(alice, address(cur), 5e18, dt), 40e18, "alice claims 40 USD for 5 SEC sold");
        _eq(_cancel(alice, address(sec), 5e18, sellRef), 5e18, "alice cancels the unfilled 5 SEC");
    }

    function testOrderRefsAreNotReused() public {
        bytes32 first = _order(bob, address(sec), 10e18, _limit(5e18));
        _order(alice, address(sec), 10e18, _limit(10e18));
        bytes32 second = _order(bob, address(sec), 10e18, _limit(50e18));
        require(first != second, "order reference reused");
        _eq(_cancel(bob, address(sec), 10e18, first), 10e18, "bob's first order is intact");
        _eq(_cancel(bob, address(sec), 10e18, second), 10e18, "bob's second order is intact");
    }

    function testStrangerCannotExit() public {
        _order(alice, address(sec), 10e18, _limit(8e18));
        IVault.ExitPoolRequest memory request = _exitRequest();
        vm.prank(mallory);
        vm.expectRevert();
        vault.exitPool(poolId, mallory, payable(mallory), request);
    }

    function testIssuerExitLeavesTradersFunds() public {
        bytes32 openRef = _order(alice, address(sec), 7e18, _limit(8e18));
        (, bytes32 buyRef, uint256 dt) = _trade();

        uint256 secBefore = _bal(address(sec), address(this));
        uint256 curBefore = _bal(address(cur), address(this));
        IVault.ExitPoolRequest memory request = _exitRequest();
        vault.exitPool(poolId, address(this), payable(address(this)), request);
        _eq(_bal(address(sec), address(this)) - secBefore, SEED, "issuer gets back only its SEC seed");
        _eq(_bal(address(cur), address(this)) - curBefore, SEED, "issuer gets back only its USD seed");
        _eq(_bal(bpt, address(this)), 0, "issuer takes no pool tokens");

        _eq(_cancel(alice, address(sec), 7e18, openRef), 7e18, "alice cancels after close");
        _eq(_claim(alice, address(cur), 10e18, dt), 80e18, "alice claims after close");
        _eq(_claim(bob, address(sec), 80e18, dt), 10e18, "bob claims after close");
        _eq(_cancel(bob, address(cur), 20e18, buyRef), 20e18, "bob cancels the USD not traded after close");

        vm.expectRevert();
        _swap(alice, address(sec), bpt, 1e18, _limit(8e18));
    }
}
