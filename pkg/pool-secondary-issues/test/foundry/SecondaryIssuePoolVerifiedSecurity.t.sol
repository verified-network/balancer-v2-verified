// Tests of the secondary issue pool with the Verified security token (verified-securities)
//"SPDX-License-Identifier: BUSL1.1"

pragma solidity ^0.7.0;
pragma experimental ABIEncoderV2;

import "./TestUtils.sol";
import "../../../../pvt/verified-securities/VerifiedSecurityTest.sol";

import "@balancer-labs/v2-vault/contracts/Vault.sol";
import "@balancer-labs/v2-interfaces/contracts/solidity-utils/misc/IWETH.sol";

import "../../contracts/SecondaryIssuePool.sol";

contract SecondaryIssuePoolVerifiedSecurityTest is VerifiedSecurityTest {
    Vm private constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    uint256 private constant _INITIAL_BPT_SUPPLY = 2**(112) - 1;
    uint256 private constant _DEFAULT_MINIMUM_BPT = 1e6;
    uint256 private constant SEED = 1000e18;
    uint256 private constant HOLDING = 1000e18;
    // the most the Vault moves in one transfer, as whitelisted by the issue manager
    uint256 private constant CAP = 1_000_000e18;

    bytes32 private constant ORDERBOOK_EVENT =
        keccak256("OrderBook(address,address,address,uint256,uint256,uint256,bytes32)");

    Vault private vault;
    TestToken private cur;
    IVerifiedSecurity private sec;
    SecondaryIssuePool private pool;
    Orderbook private book;
    bytes32 private poolId;
    address private bpt;

    address private constant alice = address(0xA11CE);
    address private constant bob = address(0xB0B);
    address private constant mallory = address(0xBAD);

    function setUp() public {
        vault = new Vault(new AllowAllAuthorizer(), IWETH(address(0)), 0, 0);
        cur = new TestToken("Currency", "USD");
        sec = _issueSecurity(address(cur));

        // the issue manager (the test contract, the pool's balancer manager) is whitelisted by the DP, whitelists the
        // Vault and seeds the pool, as SecondaryIssueManager.issueSecondary does
        _mintSecurity(address(this), SEED);
        _asDP();
        sec.whiteList(address(this), CAP);
        sec.whiteList(address(vault), CAP);
        sec.approve(address(vault), SEED);

        pool = new SecondaryIssuePool(vault, "Pool", "BPT", address(sec), address(cur), 1, 1e12, 0, 0, address(this));
        poolId = pool.getPoolId();
        book = pool._orderbook();
        bpt = address(pool);

        cur.mint(address(this), SEED);
        cur.approve(address(vault), uint256(-1));
        (IERC20[] memory tokens, , ) = vault.getPoolTokens(poolId);
        uint256[] memory maxAmountsIn = new uint256[](tokens.length);
        for (uint256 i = 0; i < tokens.length; i++) {
            if (address(tokens[i]) == address(sec) || address(tokens[i]) == address(cur)) maxAmountsIn[i] = SEED;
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

        // holders of the token trade it in the pool: they approve the Vault, which the token allows as it is whitelisted
        address[3] memory traders = [alice, bob, mallory];
        for (uint256 i = 0; i < traders.length; i++) {
            _mintSecurity(traders[i], HOLDING);
            cur.mint(traders[i], 10000e18);
            vm.prank(traders[i]);
            sec.approve(address(vault), HOLDING);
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
                IVault.FundManagement({ sender: from, fromInternalBalance: false, recipient: payable(from), toInternalBalance: false }),
                0,
                uint256(-1)
            );
    }

    function _limit(uint256 price) private pure returns (bytes memory) {
        return abi.encode(bytes32("Limit"), price);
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
                (, , , , , , ref) = abi.decode(logs[i].data, (address, address, address, uint256, uint256, uint256, bytes32));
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

    function _cancel(
        address party,
        address tokenOut,
        uint256 bptIn,
        bytes32 ref
    ) private returns (uint256) {
        return _swap(party, bpt, tokenOut, bptIn, abi.encode(ref, uint256(0)));
    }

    // alice sells 10 tokens at 10, bob buys at market with 100 USD
    function _trade() private returns (uint256 dt) {
        _order(alice, address(sec), 10e18, _limit(10e18));
        _order(bob, address(cur), 100e18, "");
        vm.prank(alice);
        uint256[] memory trades = book.getTrades();
        require(trades.length == 1, "expected one trade");
        dt = trades[0];
    }

    // ---------------------------------------------------------------- tests

    function testTradeSettlesInTheToken() public {
        uint256 dt = _trade();
        require(sec.balanceOf(alice) == HOLDING - 10e18, "alice's tokens are escrowed in the Vault");
        require(_claim(bob, address(sec), 100e18, dt) == 10e18, "bob claims 10 tokens");
        require(_claim(alice, address(cur), 10e18, dt) == 100e18, "alice claims 100 USD");
        require(sec.balanceOf(bob) == HOLDING + 10e18, "bob holds the tokens bought");
        require(sec.balanceOf(address(vault)) == SEED, "the Vault holds only the seed");
    }

    function testHoldersCannotTransferOutsideThePool() public {
        vm.prank(alice);
        vm.expectRevert(_reason("Sender wallet not whitelisted"));
        sec.transfer(bob, 1e18);

        // nor approve anyone but a whitelisted spender, such as the Vault
        vm.prank(alice);
        vm.expectRevert(_reason("Sender wallet not whitelisted"));
        sec.approve(mallory, 1e18);
    }

    // a holder approves the Vault only up to its whitelisted cap
    function testApprovalOfTheVaultIsCapped() public {
        vm.prank(alice);
        vm.expectRevert(_reason("Sender wallet not whitelisted"));
        sec.approve(address(vault), CAP + 1);
    }

    // a frozen holder can sell only the tokens over the amount frozen
    function testFrozenHolderCannotSell() public {
        _asDP();
        sec.freeze(alice, HOLDING - 5e18);
        vm.expectRevert(_reason("Funds transfer frozen"));
        _swap(alice, address(sec), bpt, 10e18, _limit(10e18));
        _order(alice, address(sec), 5e18, _limit(10e18));
        require(sec.balanceOf(alice) == HOLDING - 5e18, "the tokens not frozen are sold");
    }

    // the DP can freeze the tokens held by the Vault: trades can not be claimed until they are unfrozen
    function testFrozenVaultHoldsTrades() public {
        uint256 dt = _trade();
        uint256 held = sec.balanceOf(address(vault));
        _asDP();
        sec.freeze(address(vault), held);
        vm.expectRevert(_reason("Funds transfer frozen"));
        _claim(bob, address(sec), 100e18, dt);

        _asDP();
        sec.unfreeze(address(vault));
        require(_claim(bob, address(sec), 100e18, dt) == 10e18, "bob claims once unfrozen");
    }

    function testPausedSecurityStopsTrading() public {
        _asDP();
        sec.pause();
        vm.expectRevert(_reason("Contract paused"));
        _swap(alice, address(sec), bpt, 10e18, _limit(10e18));

        _asDP();
        sec.unpause();
        _order(alice, address(sec), 10e18, _limit(10e18));
    }

    function testStrangerCannotUnlistTheVault() public {
        vm.prank(mallory);
        vm.expectRevert(_reason("Sender wallet not whitelisted"));
        sec.whiteList(address(vault), 0);
        _trade();
    }

    // coupons on the tokens escrowed in orders accrue to the Vault, and are not pushed to it
    function testCouponsOnEscrowedTokensAreNotPushedToTheVault() public {
        bytes32 ref = _order(alice, address(sec), 100e18, _limit(10e18));
        uint256 supply = sec.totalSupply();
        require(supply == SEED + 3 * HOLDING, "supply");
        cur.mint(address(sec), supply); // a coupon of 1 USD per token
        sec.updateFundsReceived();

        _near(sec.withdrawableFundsOf(alice), HOLDING - 100e18, 2, "alice's coupon is on the tokens she holds");
        _near(sec.withdrawableFundsOf(address(vault)), SEED + 100e18, 2, "the Vault's coupon, the seed and alice's order");

        uint256 vaultCurrency = cur.balanceOf(address(vault));
        address[] memory holders = new address[](2);
        holders[0] = address(vault);
        holders[1] = alice;
        uint256 aliceBefore = cur.balanceOf(alice);
        vm.prank(mallory);
        sec.pushFunds(holders);
        _near(cur.balanceOf(alice) - aliceBefore, HOLDING - 100e18, 2, "alice's coupon is pushed to her");
        require(cur.balanceOf(address(vault)) == vaultCurrency, "nothing is pushed to the Vault");
        _near(sec.withdrawableFundsOf(address(vault)), SEED + 100e18, 2, "the Vault's coupon stays in the token");

        // alice gets her order back, and the next coupon on all her tokens
        require(_cancel(alice, address(sec), 100e18, ref) == 100e18, "alice cancels");
        cur.mint(address(sec), supply);
        sec.updateFundsReceived();
        _near(sec.withdrawableFundsOf(alice), HOLDING, 2, "the next coupon is on all of alice's tokens");
    }
}
