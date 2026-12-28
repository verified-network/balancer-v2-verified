// Exploit and regression tests for the secondary issue pool and its order book
//"SPDX-License-Identifier: BUSL1.1"

pragma solidity ^0.7.0;
pragma experimental ABIEncoderV2;

import "./TestUtils.sol";

import "@balancer-labs/v2-vault/contracts/Vault.sol";
import "@balancer-labs/v2-interfaces/contracts/solidity-utils/misc/IWETH.sol";

import "../../contracts/SecondaryIssuePool.sol";

contract SecondaryIssuePoolTest {
    Vm private constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    uint256 private constant _INITIAL_BPT_SUPPLY = 2**(112) - 1;
    uint256 private constant _DEFAULT_MINIMUM_BPT = 1e6;
    uint256 private constant SEED = 1000e18;

    bytes32 private constant ORDERBOOK_EVENT =
        keccak256("OrderBook(address,address,address,uint256,uint256,uint256,bytes32)");

    Vault private vault;
    TestToken private sec;
    TestToken private cur;
    SecondaryIssuePool private pool;
    Orderbook private book;
    bytes32 private poolId;
    address private bpt;

    address private constant alice = address(0xA11CE);
    address private constant bob = address(0xB0B);
    address private constant carol = address(0xCA201);
    address private constant dave = address(0xDA7E);
    address private constant mallory = address(0xBAD);

    function setUp() public {
        vault = new Vault(new AllowAllAuthorizer(), IWETH(address(0)), 0, 0);
        sec = new TestToken("Security", "SEC");
        cur = new TestToken("Currency", "USD");
        pool = new SecondaryIssuePool(vault, "Pool", "BPT", address(sec), address(cur), 1, 1e12, 0, 0, address(this));
        poolId = pool.getPoolId();
        book = pool._orderbook();
        bpt = address(pool);

        // the test contract is the pool's balancer manager and seeds the pool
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
                userData: abi.encode(SecondaryPoolUserData.JoinKind.INIT, maxAmountsIn),
                fromInternalBalance: false
            })
        );

        address[5] memory traders = [alice, bob, carol, dave, mallory];
        for (uint256 i = 0; i < traders.length; i++) {
            sec.mint(traders[i], 1000e18);
            cur.mint(traders[i], 10000e18);
            vm.prank(traders[i]);
            sec.approve(address(vault), uint256(-1));
            vm.prank(traders[i]);
            cur.approve(address(vault), uint256(-1));
        }
    }

    // the test contract is the pool's balancer manager, which each claim reports its trade to for settlement
    uint256 public settlementRequests;

    function requestSettlement(ITrade.trade memory, IOrder) external {
        settlementRequests++;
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
        return abi.encode(bytes32("Limit"), price);
    }

    // places an order and returns its reference from the OrderBook event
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
                (, , , , , , ref) = abi.decode(
                    logs[i].data,
                    (address, address, address, uint256, uint256, uint256, bytes32)
                );
            }
        }
        require(ref != bytes32(0), "no order ref");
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
                userData: abi.encode(SecondaryPoolUserData.ExitKind.EXACT_BPT_IN_FOR_TOKENS_OUT, uint256(0)),
                toInternalBalance: false
            });
    }

    function _exit(address from) private {
        IVault.ExitPoolRequest memory request = _exitRequest();
        vm.prank(from);
        vault.exitPool(poolId, from, payable(from), request);
    }

    function _bal(address token, address who) private view returns (uint256) {
        return IERC20(token).balanceOf(who);
    }

    function _eq(uint256 a, uint256 b, string memory what) private pure {
        require(a == b, what);
    }

    // alice sells 10 SEC at 10, bob buys at market with 100 USD
    function _trade() private returns (uint256 dt) {
        _order(alice, address(sec), 10e18, _limit(10e18));
        _order(bob, address(cur), 100e18, "");
        uint256[] memory t = _trades(alice);
        require(t.length == 1, "expected one trade");
        dt = t[0];
    }

    // ---------------------------------------------------------------- exploits

    // Exploit 1: a settled trade could be claimed again, paying out of other traders' and the issuer's funds
    function testTradeCannotBeClaimedTwice() public {
        uint256 dt = _trade();
        _eq(_claim(alice, address(cur), 10e18, dt), 100e18, "first claim pays 100 USD");

        // alice gets fresh pool tokens from an order nobody will fill and tries to claim the same trade again
        _order(alice, address(sec), 10e18, _limit(1000e18));
        vm.expectRevert();
        _claim(alice, address(cur), 10e18, dt);
    }

    // Exploit 2: a buyer could claim the currency side of their own trade instead of the security bought
    function testBuyerCannotClaimCurrency() public {
        uint256 dt = _trade();
        vm.expectRevert();
        _claim(bob, address(cur), 10e18, dt);

        // the buyer claims the security bought, by paying in the pool tokens issued for the currency traded
        _eq(_claim(bob, address(sec), 100e18, dt), 10e18, "buyer receives 10 SEC");
        _eq(_claim(alice, address(cur), 10e18, dt), 100e18, "seller receives 100 USD");
    }

    // Exploit 3: cancelling let the caller pick the token paid out, so a security order could be cancelled for currency
    function testCancelPaysOrderToken() public {
        bytes32 ref = _order(alice, address(sec), 10e18, _limit(10e18));
        vm.expectRevert();
        _cancel(alice, address(cur), 10e18, ref);

        uint256 before = _bal(address(sec), alice);
        _eq(_cancel(alice, address(sec), 10e18, ref), 10e18, "cancel returns 10 SEC");
        _eq(_bal(address(sec), alice), before + 10e18, "alice has her SEC back");
    }

    // Exploit 4a: an order could be topped up with the other token, then cancelled for its own token
    function testEditUpRequiresOrderToken() public {
        bytes32 ref = _order(alice, address(sec), 10e18, _limit(10e18));
        vm.expectRevert();
        _swap(alice, address(cur), bpt, 10e18, abi.encode(ref, uint256(10e18)));
    }

    // Exploit 4b: reducing an order paid out the remaining quantity instead of the amount reduced
    function testEditDownPaysAmountReduced() public {
        bytes32 ref = _order(alice, address(sec), 10e18, _limit(10e18));
        _eq(_swap(alice, bpt, address(sec), 4e18, abi.encode(ref, uint256(10e18))), 4e18, "edit down pays 4 SEC");
        _eq(_cancel(alice, address(sec), 6e18, ref), 6e18, "cancel returns the remaining 6 SEC");
    }

    // Exploit 4c: reducing a security order could pay out currency
    function testEditDownPaysOrderToken() public {
        bytes32 ref = _order(alice, address(sec), 10e18, _limit(10e18));
        vm.expectRevert();
        _swap(alice, bpt, address(cur), 4e18, abi.encode(ref, uint256(10e18)));
    }

    // Exploit 7: anyone could exit the pool with no pool tokens and take every balance, escrowed orders included
    function testStrangerCannotExit() public {
        _order(alice, address(sec), 10e18, _limit(10e18));
        IVault.ExitPoolRequest memory request = _exitRequest();
        vm.prank(mallory);
        vm.expectRevert();
        vault.exitPool(poolId, mallory, payable(mallory), request);
    }

    // Order references were made from a nonce that went back to the block time stamp after several orders
    // in a block, so a party's new order could overwrite its earlier one and strand what it escrowed
    function testOrderRefsAreNotReused() public {
        bytes32 first = _order(bob, address(sec), 10e18, _limit(5e18));
        _order(alice, address(sec), 10e18, _limit(10e18));
        bytes32 second = _order(bob, address(sec), 10e18, _limit(50e18));
        require(first != second, "order reference reused");
        _eq(_cancel(bob, address(sec), 10e18, first), 10e18, "bob's first order is intact");
        _eq(_cancel(bob, address(sec), 10e18, second), 10e18, "bob's second order is intact");
    }

    // Exploit 7: the issuer's exit took traders' escrowed orders and the pool token reserve
    function testIssuerExitLeavesTradersFunds() public {
        bytes32 aliceRef = _order(alice, address(sec), 10e18, _limit(10e18));
        bytes32 bobRef = _order(bob, address(cur), 5e18, _limit(1e17));
        uint256 dt;
        {
            // a filled trade whose proceeds are not yet claimed
            _order(carol, address(sec), 1e18, _limit(1e18));
            _order(dave, address(cur), 1e18, "");
            dt = _trades(carol)[0];
        }

        uint256 secBefore = _bal(address(sec), address(this));
        uint256 curBefore = _bal(address(cur), address(this));
        _exit(address(this));
        _eq(_bal(address(sec), address(this)) - secBefore, SEED, "issuer gets back only its SEC seed");
        _eq(_bal(address(cur), address(this)) - curBefore, SEED, "issuer gets back only its USD seed");
        _eq(_bal(bpt, address(this)), 0, "issuer takes no pool tokens");

        // traders can still get their funds out
        _eq(_cancel(alice, address(sec), 10e18, aliceRef), 10e18, "alice cancels after close");
        _eq(_cancel(bob, address(cur), 5e18, bobRef), 5e18, "bob cancels after close");
        _eq(_claim(carol, address(cur), 1e18, dt), 1e18, "carol claims after close");
        _eq(_claim(dave, address(sec), 1e18, dt), 1e18, "dave claims after close");

        // but no new orders are taken
        vm.expectRevert();
        _swap(alice, address(sec), bpt, 1e18, _limit(10e18));
    }

    // Exploit 8: a partly filled order could not be cancelled, so the unfilled part was stuck
    function testPartlyFilledOrderCanBeCancelled() public {
        bytes32 ref = _order(alice, address(sec), 10e18, _limit(10e18));
        _order(bob, address(cur), 50e18, "");
        uint256 dt = _trades(alice)[0];
        _eq(_claim(alice, address(cur), 5e18, dt), 50e18, "alice claims 50 USD for 5 SEC sold");
        _eq(_cancel(alice, address(sec), 5e18, ref), 5e18, "alice cancels the unfilled 5 SEC");
    }

    // Heap: cancelling an order must not take another party's order out of the book
    function testCancelKeepsOtherOrders() public {
        _order(alice, address(sec), 10e18, _limit(20e18));
        bytes32 carolRef = _order(carol, address(sec), 10e18, _limit(30e18));
        _cancel(carol, address(sec), 10e18, carolRef);

        _order(bob, address(cur), 200e18, "");
        _eq(_trades(alice).length, 1, "alice's order is still in the book and trades");
    }

    // Matching: orders looked at but not traded must stay in the book
    function testUntradedOrdersStayInBook() public {
        // bob's own offer is skipped when he buys, as orders can not match their own party
        _order(bob, address(sec), 10e18, _limit(5e18));
        _order(alice, address(sec), 10e18, _limit(10e18));
        _order(bob, address(cur), 100e18, "");
        _eq(_trades(alice).length, 1, "alice's offer trades");

        _order(dave, address(cur), 50e18, "");
        _eq(_trades(dave).length, 1, "bob's offer is still in the book and trades with dave");
    }

    // Order book accounting: every claim and cancel is paid out of the pool, which ends with only the seed
    function testBalancesReconcile() public {
        bytes32 aliceRef = _order(alice, address(sec), 10e18, _limit(10e18));
        _order(bob, address(cur), 40e18, "");
        uint256 dt = _trades(bob)[0];
        _eq(_claim(bob, address(sec), 40e18, dt), 4e18, "bob gets 4 SEC");
        _eq(_claim(alice, address(cur), 4e18, dt), 40e18, "alice gets 40 USD");
        _eq(_cancel(alice, address(sec), 6e18, aliceRef), 6e18, "alice cancels 6 SEC");

        (IERC20[] memory tokens, uint256[] memory balances, ) = vault.getPoolTokens(poolId);
        for (uint256 i = 0; i < tokens.length; i++) {
            if (address(tokens[i]) != bpt) _eq(balances[i], SEED, "pool holds only the seed");
        }
    }
}
