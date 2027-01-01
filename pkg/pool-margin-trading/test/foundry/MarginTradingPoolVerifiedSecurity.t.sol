// Tests of the margin trading pool with the Verified security token (verified-securities)
//"SPDX-License-Identifier: BUSL1.1"

pragma solidity ^0.7.0;
pragma experimental ABIEncoderV2;

import "./TestUtils.sol";
import "../../../../pvt/verified-securities/VerifiedSecurityTest.sol";

import "@balancer-labs/v2-vault/contracts/Vault.sol";
import "@balancer-labs/v2-interfaces/contracts/solidity-utils/misc/IWETH.sol";

import "../../contracts/MarginTradingPool.sol";

contract MarginTradingPoolVerifiedSecurityTest is VerifiedSecurityTest {
    Vm private constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    uint256 private constant _INITIAL_BPT_SUPPLY = 2**(112) - 1;
    uint256 private constant _DEFAULT_MINIMUM_BPT = 1e6;
    uint256 private constant SEED = 1000e18;
    uint256 private constant HOLDING = 1000e18;
    uint256 private constant CAP = 1_000_000e18;

    bytes32 private constant ORDERBOOK_EVENT =
        keccak256("MarginOrderBook(address,address,address,uint256,uint256,uint256,uint256,bytes32)");

    Vault private vault;
    TestToken private cur;
    IVerifiedSecurity private sec;
    MarginTradingPool private pool;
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

        // the issue manager (the test contract, the pool's balancer manager, which reports the trades matched off
        // chain) is whitelisted by the DP, whitelists the Vault and seeds the pool, as MarginIssueManager does
        _mintSecurity(address(this), SEED);
        _asDP();
        sec.whiteList(address(this), CAP);
        sec.whiteList(address(vault), CAP);
        sec.approve(address(vault), SEED);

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
                userData: abi.encode(MarginPoolUserData.JoinKind.INIT, maxAmountsIn),
                fromInternalBalance: false
            })
        );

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
        return abi.encode(keccak256(abi.encodePacked("Limit")), price);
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

    // alice offers 10 tokens at 8, bob bids 100 USD at 8, and the issue manager reports a match of 10 tokens for 80 USD
    function _trade() private returns (bytes32 buyRef, uint256 dt) {
        bytes32 sellRef = _order(alice, address(sec), 10e18, _limit(8e18));
        buyRef = _order(bob, address(cur), 100e18, _limit(8e18));
        book.reportTrade(buyRef, sellRef, 10e18, 80e18, block.timestamp);
        vm.prank(alice);
        dt = book.getTrades()[0];
    }

    // ---------------------------------------------------------------- tests

    function testReportedTradeSettlesInTheToken() public {
        (bytes32 buyRef, uint256 dt) = _trade();
        require(_claim(bob, address(sec), 80e18, dt) == 10e18, "bob claims 10 tokens");
        require(_claim(alice, address(cur), 10e18, dt) == 80e18, "alice claims 80 USD");
        require(_cancel(bob, address(cur), 20e18, buyRef) == 20e18, "bob cancels the 20 USD not traded");
        require(sec.balanceOf(bob) == HOLDING + 10e18, "bob holds the tokens bought");
        require(sec.balanceOf(alice) == HOLDING - 10e18, "alice sold 10 tokens");
        require(sec.balanceOf(address(vault)) == SEED, "the Vault holds only the seed");
    }

    function testHoldersCannotTransferOutsideThePool() public {
        vm.prank(alice);
        vm.expectRevert(_reason("Sender wallet not whitelisted"));
        sec.transfer(bob, 1e18);
    }

    function testFrozenHolderCannotSell() public {
        _asDP();
        sec.freeze(alice, HOLDING - 5e18);
        vm.expectRevert(_reason("Funds transfer frozen"));
        _swap(alice, address(sec), bpt, 10e18, _limit(8e18));
        _order(alice, address(sec), 5e18, _limit(8e18));
    }

    function testFrozenVaultHoldsTrades() public {
        (, uint256 dt) = _trade();
        uint256 held = sec.balanceOf(address(vault));
        _asDP();
        sec.freeze(address(vault), held);
        vm.expectRevert(_reason("Funds transfer frozen"));
        _claim(bob, address(sec), 80e18, dt);

        _asDP();
        sec.unfreeze(address(vault));
        require(_claim(bob, address(sec), 80e18, dt) == 10e18, "bob claims once unfrozen");
    }

    function testPausedSecurityStopsTrading() public {
        _asDP();
        sec.pause();
        vm.expectRevert(_reason("Contract paused"));
        _swap(alice, address(sec), bpt, 10e18, _limit(8e18));

        _asDP();
        sec.unpause();
        _order(alice, address(sec), 10e18, _limit(8e18));
    }

    function testStrangerCannotUnlistTheVault() public {
        vm.prank(mallory);
        vm.expectRevert(_reason("Sender wallet not whitelisted"));
        sec.whiteList(address(vault), 0);
        _trade();
    }

    function testCouponsOnEscrowedTokensAreNotPushedToTheVault() public {
        _order(alice, address(sec), 100e18, _limit(8e18));
        uint256 supply = sec.totalSupply();
        cur.mint(address(sec), supply); // a coupon of 1 USD per token
        sec.updateFundsReceived();

        uint256 vaultCurrency = cur.balanceOf(address(vault));
        address[] memory holders = new address[](1);
        holders[0] = address(vault);
        sec.pushFunds(holders);
        require(cur.balanceOf(address(vault)) == vaultCurrency, "nothing is pushed to the Vault");
        _near(sec.withdrawableFundsOf(address(vault)), SEED + 100e18, 2, "the Vault's coupon stays in the token");
        _near(sec.withdrawableFundsOf(alice), HOLDING - 100e18, 2, "alice's coupon is on the tokens she holds");
    }
}
