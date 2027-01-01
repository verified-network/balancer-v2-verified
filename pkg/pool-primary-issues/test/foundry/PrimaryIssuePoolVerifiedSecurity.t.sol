// Tests of the primary issue pool with the Verified security token (verified-securities)
//"SPDX-License-Identifier: BUSL1.1"

pragma solidity ^0.7.0;
pragma experimental ABIEncoderV2;

import "./TestUtils.sol";
import "../../../../pvt/verified-securities/VerifiedSecurityTest.sol";

import "@balancer-labs/v2-vault/contracts/Vault.sol";
import "@balancer-labs/v2-interfaces/contracts/solidity-utils/misc/IWETH.sol";

import "../../contracts/PrimaryIssuePool.sol";

contract PrimaryIssuePoolVerifiedSecurityTest is VerifiedSecurityTest {
    Vm private constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    uint256 private constant _INITIAL_BPT_SUPPLY = 2**(112) - 1;
    uint256 private constant _DEFAULT_MINIMUM_BPT = 1e6;
    uint256 private constant OFFER = 1000e18;
    uint256 private constant CURRENCY_SEED = 10e18;

    Vault private vault;
    TestToken private cur;
    IVerifiedSecurity private sec;
    PrimaryIssuePool private pool;
    bytes32 private poolId;

    address private constant bob = address(0xB0B);
    address private constant carol = address(0xCA201);
    address private constant mallory = address(0xBAD);

    uint256 public subscriptions;

    // the test contract is the issue manager (the pool's balancer manager), which is told of every subscription
    function subscribe(bytes32, address, address, uint256, address, uint256, bool) external {
        subscriptions++;
    }

    function setUp() public {
        vault = new Vault(new AllowAllAuthorizer(), IWETH(address(0)), 0, 0);
        cur = new TestToken("Currency", "USD");
        sec = _issueSecurity(address(cur));

        // the issuer mints the offer to the issue manager, which the DP whitelists to offer it; the issue manager
        // whitelists the Vault and approves it to take the offer, as PrimaryIssueManager.createPool does
        _mintSecurity(address(this), OFFER);
        _asDP();
        sec.whiteList(address(this), OFFER);
        sec.whiteList(address(vault), OFFER);
        sec.approve(address(vault), OFFER);

        pool = new PrimaryIssuePool(
            vault,
            IPrimaryIssuePoolFactory.FactoryPoolParams({
                name: "Pool",
                symbol: "BPT",
                security: address(sec),
                currency: address(cur),
                minimumPrice: 1e18,
                minimumOrderSize: 1,
                maxAmountsIn: OFFER,
                swapFeePercentage: 1e12,
                cutOffTime: 1 days,
                offeringDocs: ""
            }),
            0,
            0,
            address(this)
        );
        poolId = pool.getPoolId();

        cur.mint(address(this), CURRENCY_SEED);
        cur.approve(address(vault), uint256(-1));
        (IERC20[] memory tokens, , ) = vault.getPoolTokens(poolId);
        uint256[] memory maxAmountsIn = new uint256[](tokens.length);
        for (uint256 i = 0; i < tokens.length; i++) {
            if (address(tokens[i]) == address(sec)) maxAmountsIn[i] = OFFER;
            else if (address(tokens[i]) == address(cur)) maxAmountsIn[i] = CURRENCY_SEED;
            else maxAmountsIn[i] = _INITIAL_BPT_SUPPLY - _DEFAULT_MINIMUM_BPT;
        }
        vault.joinPool(
            poolId,
            address(this),
            address(this),
            IVault.JoinPoolRequest({
                assets: _assets(tokens),
                maxAmountsIn: maxAmountsIn,
                userData: abi.encode(PrimaryPoolUserData.JoinKind.INIT, maxAmountsIn),
                fromInternalBalance: false
            })
        );
        require(sec.balanceOf(address(vault)) == OFFER, "the Vault holds the offer");

        address[2] memory investors = [bob, carol];
        for (uint256 i = 0; i < investors.length; i++) {
            cur.mint(investors[i], 100e18);
            vm.prank(investors[i]);
            cur.approve(address(vault), uint256(-1));
        }
    }

    // ---------------------------------------------------------------- helpers

    function _assets(IERC20[] memory tokens) private pure returns (IAsset[] memory assets) {
        assets = new IAsset[](tokens.length);
        for (uint256 i = 0; i < tokens.length; i++) assets[i] = IAsset(address(tokens[i]));
    }

    // an investor subscribes with `amount` of currency and gets the security
    function _buy(address investor, uint256 amount) private returns (uint256) {
        vm.prank(investor);
        return
            vault.swap(
                IVault.SingleSwap({
                    poolId: poolId,
                    kind: IVault.SwapKind.GIVEN_IN,
                    assetIn: IAsset(address(cur)),
                    assetOut: IAsset(address(sec)),
                    amount: amount,
                    userData: ""
                }),
                IVault.FundManagement({
                    sender: investor,
                    fromInternalBalance: false,
                    recipient: payable(investor),
                    toInternalBalance: false
                }),
                0,
                uint256(-1)
            );
    }

    function _exit() private {
        (IERC20[] memory tokens, , ) = vault.getPoolTokens(poolId);
        vault.exitPool(
            poolId,
            address(this),
            payable(address(this)),
            IVault.ExitPoolRequest({
                assets: _assets(tokens),
                minAmountsOut: new uint256[](tokens.length),
                userData: abi.encode(PrimaryPoolUserData.ExitKind.EXACT_BPT_IN_FOR_TOKENS_OUT, uint256(0)),
                toInternalBalance: false
            })
        );
    }

    // ---------------------------------------------------------------- tests

    function testInvestorsSubscribe() public {
        // at the minimum price of 1, scaled by the currency paid in over the currency in the pool: 10 / (20 / 10)
        uint256 bought = _buy(bob, 10e18);
        require(bought == 5e18, "5 tokens for 10 USD");
        require(sec.balanceOf(bob) == bought, "bob holds the tokens bought");
        require(sec.balanceOf(address(vault)) == OFFER - bought, "the Vault holds the rest of the offer");
        require(subscriptions == 1, "subscription reported to the issue manager");

        // 10 / (30 / 20): the premium over the minimum price is that of the order over the currency in the pool
        uint256 more = _buy(carol, 10e18);
        require(sec.balanceOf(carol) == more, "carol holds the tokens bought");
        _near(more, 6666666666666666666, 1e3, "6.67 tokens for 10 USD");
        require(subscriptions == 2, "second subscription reported");
    }

    // tokens bought in the pool are restricted: the investor can not transfer them to anyone outside the pools
    function testInvestorsCannotTransferOutsideThePool() public {
        _buy(bob, 10e18);
        vm.prank(bob);
        vm.expectRevert(_reason("Sender wallet not whitelisted"));
        sec.transfer(mallory, 1e18);

        vm.prank(bob);
        vm.expectRevert(_reason("Sender wallet not whitelisted"));
        sec.approve(mallory, 1e18);
    }

    // the Vault pays out only what the DP whitelisted it for, in a single transfer
    function testWhitelistCapsWhatTheVaultPaysOut() public {
        _asDP();
        sec.whiteList(address(vault), 1e18);
        vm.expectRevert(_reason("Sender wallet not whitelisted"));
        _buy(bob, 10e18);
        require(_buy(bob, 1e18) > 0, "a subscription within the cap");

        _asDP();
        sec.whiteList(address(vault), 0);
        vm.expectRevert(_reason("Sender wallet not whitelisted"));
        _buy(carol, 1e18);
    }

    // the DP can freeze the offer held by the Vault
    function testFrozenVaultHoldsTheOffer() public {
        _asDP();
        sec.freeze(address(vault), OFFER);
        vm.expectRevert(_reason("Funds transfer frozen"));
        _buy(bob, 10e18);

        _asDP();
        sec.unfreeze(address(vault));
        require(_buy(bob, 10e18) > 0, "subscriptions resume once unfrozen");
    }

    // the DP can freeze part of the offer: the Vault pays out only the tokens over the amount frozen
    function testPartlyFrozenVaultPaysOutTheRest() public {
        _asDP();
        sec.freeze(address(vault), OFFER - 2e18);
        vm.expectRevert(_reason("Funds transfer frozen"));
        _buy(bob, 10e18); // 5 tokens
        require(_buy(bob, 1e18) > 0, "subscription of the tokens not frozen");
    }

    function testPausedSecurityHoldsTheOffer() public {
        _asDP();
        sec.pause();
        vm.expectRevert(_reason("Contract paused"));
        _buy(bob, 10e18);

        _asDP();
        sec.unpause();
        require(_buy(bob, 10e18) > 0, "subscriptions resume once unpaused");
    }

    // the DP can burn the tokens the Vault holds: the pool then can not sell more than the tokens left
    function testBurntOfferIsNotSold() public {
        _asDP();
        sec.burn(address(vault), OFFER - 2e18);
        require(sec.balanceOf(address(vault)) == 2e18, "2 tokens left in the Vault");

        vm.expectRevert();
        _buy(bob, 10e18); // 5 tokens
        require(_buy(bob, 1e18) > 0, "the tokens left can still be sold");
    }

    // only the DP enforces the token's restrictions
    function testOnlyTheDPEnforcesRestrictions() public {
        vm.prank(mallory);
        vm.expectRevert(_reason("Only issuer managers allowed"));
        sec.freeze(address(vault), OFFER);

        vm.expectRevert(_reason("Only issuer managers allowed"));
        sec.burn(address(vault), 1);

        vm.prank(mallory);
        vm.expectRevert(_reason("Sender wallet not whitelisted"));
        sec.whiteList(mallory, 1e18);
    }

    // whitelisting for nothing passed the check of the caller's cap (0 >= 0), so anyone could take the Vault off
    // the whitelist and stop every pool of the token
    function testStrangerCannotUnlistTheVault() public {
        vm.prank(mallory);
        vm.expectRevert(_reason("Sender wallet not whitelisted"));
        sec.whiteList(address(vault), 0);
        require(_buy(bob, 10e18) == 5e18, "the pool still sells");
    }

    function testIssueManagerExitReturnsUnsoldTokens() public {
        uint256 bought = _buy(bob, 10e18);
        uint256 curBefore = cur.balanceOf(address(this));
        _exit();
        require(sec.balanceOf(address(this)) == OFFER - bought, "the issue manager gets back the tokens not sold");
        require(cur.balanceOf(address(this)) == curBefore + CURRENCY_SEED + 10e18, "and the seed and the subscription");
        require(sec.balanceOf(address(vault)) == 0, "the Vault holds no tokens");
        require(sec.balanceOf(bob) == bought, "bob keeps his tokens");
    }

    // coupons paid to the token accrue to the Vault for the tokens it holds: nobody can push them to the Vault,
    // where they would not be accounted to the pool, so they stay in the token
    function testCouponsOnTheOfferAreNotPushedToTheVault() public {
        uint256 bought = _buy(bob, 10e18);
        uint256 coupon = 100e18;
        cur.mint(address(sec), coupon);
        sec.updateFundsReceived();

        uint256 bobShare = (coupon * bought) / OFFER;
        uint256 vaultShare = (coupon * (OFFER - bought)) / OFFER;
        _near(sec.withdrawableFundsOf(bob), bobShare, 2, "bob's share of the coupon");
        _near(sec.withdrawableFundsOf(address(vault)), vaultShare, 2, "the Vault's share of the coupon");

        uint256 vaultCurrency = cur.balanceOf(address(vault));
        address[] memory holders = new address[](2);
        holders[0] = address(vault);
        holders[1] = bob;
        vm.prank(mallory);
        sec.pushFunds(holders);
        _near(cur.balanceOf(bob), 100e18 - 10e18 + bobShare, 2, "bob's coupon is pushed to him");
        require(cur.balanceOf(address(vault)) == vaultCurrency, "nothing is pushed to the Vault");
        _near(sec.withdrawableFundsOf(address(vault)), vaultShare, 2, "the Vault's share stays in the token");
        _near(cur.balanceOf(address(sec)), vaultShare, 2, "the token holds the Vault's share");

        (, uint256[] memory balances, ) = vault.getPoolTokens(poolId);
        (IERC20[] memory tokens, , ) = vault.getPoolTokens(poolId);
        for (uint256 i = 0; i < tokens.length; i++) {
            if (address(tokens[i]) == address(cur))
                require(balances[i] == CURRENCY_SEED + 10e18, "the pool's currency is only the seed and the subscription");
        }
    }
}
