// Tests of the trades a secondary issue pool reports to its manager for settlement, with a currency of 6 decimals
//"SPDX-License-Identifier: BUSL1.1"

pragma solidity ^0.7.0;
pragma experimental ABIEncoderV2;

import "./TestUtils.sol";

import "@balancer-labs/v2-vault/contracts/Vault.sol";
import "@balancer-labs/v2-interfaces/contracts/solidity-utils/misc/IWETH.sol";

import "../../contracts/SecondaryIssuePool.sol";

contract TestToken6 is TestToken {
    constructor() TestToken("Currency", "USDC") {
        _setupDecimals(6);
    }
}

contract SecondaryIssuePoolSettlementTest {
    Vm private constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    uint256 private constant _INITIAL_BPT_SUPPLY = 2**(112) - 1;
    uint256 private constant _DEFAULT_MINIMUM_BPT = 1e6;

    bytes32 private constant ORDERBOOK_EVENT =
        keccak256("OrderBook(address,address,address,uint256,uint256,uint256,bytes32)");

    Vault private vault;
    TestToken private sec;
    TestToken6 private cur;
    SecondaryIssuePool private pool;
    Orderbook private book;
    bytes32 private poolId;
    address private bpt;

    address private constant alice = address(0xA11CE);
    address private constant bob = address(0xB0B);

    // the test contract is the pool's balancer manager: it records what the pool reports, and settles the first report of a trade
    // at once, as the manager does for a security without an issue manager
    ITrade.trade[] private reported;
    IOrder[] private reportedBooks;
    bool private settleOnReport;

    function requestSettlement(ITrade.trade memory tradeToReport, IOrder orderbook) external {
        require(msg.sender == address(pool), "only the pool reports trades");
        bool first = true;
        for (uint256 i = 0; i < reported.length; i++) {
            if (reported[i].partyRef == tradeToReport.partyRef && reported[i].dt == tradeToReport.dt) first = false;
        }
        reported.push(tradeToReport);
        reportedBooks.push(orderbook);
        if (first && settleOnReport)
            orderbook.orderFilled(tradeToReport.partyRef, tradeToReport.counterpartyRef, tradeToReport.dt);
    }

    function setUp() public {
        vault = new Vault(new AllowAllAuthorizer(), IWETH(address(0)), 0, 0);
        sec = new TestToken("Security", "SEC");
        cur = new TestToken6();
        pool = new SecondaryIssuePool(vault, "Pool", "BPT", address(sec), address(cur), 1, 1e12, 0, 0, address(this));
        poolId = pool.getPoolId();
        book = pool._orderbook();
        bpt = address(pool);

        sec.mint(address(this), 1000e18);
        cur.mint(address(this), 1000e6);
        sec.approve(address(vault), uint256(-1));
        cur.approve(address(vault), uint256(-1));
        (IERC20[] memory tokens, , ) = vault.getPoolTokens(poolId);
        uint256[] memory maxAmountsIn = new uint256[](tokens.length);
        for (uint256 i = 0; i < tokens.length; i++) {
            if (address(tokens[i]) == address(sec)) maxAmountsIn[i] = 1000e18;
            else if (address(tokens[i]) == address(cur)) maxAmountsIn[i] = 1000e6;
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

        sec.mint(alice, 1000e18);
        cur.mint(bob, 10000e6);
        vm.prank(alice);
        sec.approve(address(vault), uint256(-1));
        vm.prank(bob);
        cur.approve(address(vault), uint256(-1));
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
        vm.prank(from);
        return
            vault.swap(
                IVault.SingleSwap({
                    poolId: poolId,
                    kind: IVault.SwapKind.GIVEN_IN,
                    assetIn: IAsset(tokenIn),
                    assetOut: IAsset(tokenOut),
                    amount: amount,
                    userData: data
                }),
                IVault.FundManagement({
                    sender: from,
                    fromInternalBalance: false,
                    recipient: payable(from),
                    toInternalBalance: false
                }),
                0,
                uint256(-1)
            );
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
                (, , , , , , ref) = abi.decode(
                    logs[i].data,
                    (address, address, address, uint256, uint256, uint256, bytes32)
                );
            }
        }
        require(ref != bytes32(0), "no order ref");
    }

    function _claim(
        address party,
        address tokenOut,
        uint256 bptIn,
        uint256 dt
    ) private returns (uint256) {
        return _swap(party, bpt, tokenOut, bptIn, abi.encode(bytes32(""), dt));
    }

    function _eq(uint256 a, uint256 b, string memory what) private pure {
        require(a == b, what);
    }

    // alice sells 10 SEC at 10 USDC, and bob buys them at market with 100 USDC
    function _trade() private returns (uint256 dt, bytes32 sellRef, bytes32 buyRef) {
        sellRef = _order(alice, address(sec), 10e18, abi.encode(bytes32("Limit"), uint256(10e18)));
        buyRef = _order(bob, address(cur), 100e6, "");
        vm.prank(alice);
        uint256[] memory t = book.getTrades();
        require(t.length == 1, "expected one trade");
        dt = t[0];
    }

    function _checkReport(uint256 i, uint256 dt, bytes32 sellRef, bytes32 buyRef) private view {
        ITrade.trade memory r = reported[i];
        require(address(reportedBooks[i]) == address(book), "reported with the pool's order book");
        _eq(r.dt, dt, "reported at the trade's time");
        require(
            (r.partyRef == sellRef && r.counterpartyRef == buyRef) || (r.partyRef == buyRef && r.counterpartyRef == sellRef),
            "reported with the orders traded"
        );
        // amounts are in the decimals of the tokens: 18 for the security, 6 for the currency
        _eq(r.securityTraded, 10e18, "security reported in its decimals");
        _eq(r.currencyTraded, 100e6, "currency reported in its decimals");
    }

    // ---------------------------------------------------------------- tests

    // each party's claim reports the trade, in the decimals of the tokens traded
    function testEachClaimReportsTheTradeInTokenDecimals() public {
        (uint256 dt, bytes32 sellRef, bytes32 buyRef) = _trade();
        _eq(reported.length, 0, "nothing is reported before a claim");

        _eq(_claim(alice, address(cur), 10e18, dt), 100e6, "seller receives 100 USDC");
        _eq(reported.length, 1, "the seller's claim reports the trade");
        _checkReport(0, dt, sellRef, buyRef);

        _eq(_claim(bob, address(sec), 100e18, dt), 10e18, "buyer receives 10 SEC");
        _eq(reported.length, 2, "the buyer's claim reports the same trade");
        _checkReport(1, dt, sellRef, buyRef);
    }

    // a trade settled when its first party claims it can still be claimed by the other party, which reports the same trade
    function testTradeSettledOnFirstClaimCanBeClaimedByTheOther() public {
        settleOnReport = true;
        (uint256 dt, bytes32 sellRef, bytes32 buyRef) = _trade();

        _eq(_claim(bob, address(sec), 100e18, dt), 10e18, "buyer receives 10 SEC");
        _eq(_claim(alice, address(cur), 10e18, dt), 100e6, "seller receives 100 USDC after the trade was settled");
        _eq(reported.length, 2, "both claims report the trade");
        _checkReport(0, dt, sellRef, buyRef);
        _checkReport(1, dt, sellRef, buyRef);
    }

    // a claim is reported once, and can not be repeated
    function testClaimIsReportedOnce() public {
        (uint256 dt, , ) = _trade();
        _claim(alice, address(cur), 10e18, dt);
        vm.expectRevert();
        _claim(alice, address(cur), 10e18, dt);
        _eq(reported.length, 1, "a failed claim reports nothing");
    }
}
