// Exploit and regression tests for the primary issue pool
//"SPDX-License-Identifier: BUSL1.1"

pragma solidity ^0.7.0;
pragma experimental ABIEncoderV2;

import "./TestUtils.sol";

import "@balancer-labs/v2-vault/contracts/Vault.sol";
import "@balancer-labs/v2-interfaces/contracts/solidity-utils/misc/IWETH.sol";

import "../../contracts/PrimaryIssuePool.sol";

contract PrimaryIssuePoolTest {
    Vm private constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    uint256 private constant _INITIAL_BPT_SUPPLY = 2**(112) - 1;
    uint256 private constant _DEFAULT_MINIMUM_BPT = 1e6;

    Vault private vault;
    TestToken private sec;
    TestToken private cur;
    PrimaryIssuePool private pool;
    bytes32 private poolId;

    address private constant bob = address(0xB0B);
    address private constant mallory = address(0xBAD);

    uint256 public subscriptions;

    // the test contract is the pool's balancer manager, which is told of every subscription
    function subscribe(bytes32, address, address, uint256, address, uint256, bool) external {
        subscriptions++;
    }

    function setUp() public {
        vault = new Vault(new AllowAllAuthorizer(), IWETH(address(0)), 0, 0);
        sec = new TestToken("Security", "SEC");
        cur = new TestToken("Currency", "USD");
        pool = new PrimaryIssuePool(
            vault,
            IPrimaryIssuePoolFactory.FactoryPoolParams({
                name: "Pool",
                symbol: "BPT",
                security: address(sec),
                currency: address(cur),
                minimumPrice: 1e18,
                minimumOrderSize: 1,
                maxAmountsIn: 1000e18,
                swapFeePercentage: 1e12,
                cutOffTime: 1 days,
                offeringDocs: ""
            }),
            0,
            0,
            address(this)
        );
        poolId = pool.getPoolId();

        sec.mint(address(this), 1000e18);
        cur.mint(address(this), 10e18);
        sec.approve(address(vault), uint256(-1));
        cur.approve(address(vault), uint256(-1));
        (IERC20[] memory tokens, , ) = vault.getPoolTokens(poolId);
        uint256[] memory maxAmountsIn = new uint256[](tokens.length);
        for (uint256 i = 0; i < tokens.length; i++) {
            if (address(tokens[i]) == address(sec)) maxAmountsIn[i] = 1000e18;
            else if (address(tokens[i]) == address(cur)) maxAmountsIn[i] = 10e18;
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

        cur.mint(bob, 100e18);
        vm.prank(bob);
        cur.approve(address(vault), uint256(-1));
        vm.prank(bob);
        vault.swap(
            IVault.SingleSwap({
                poolId: poolId,
                kind: IVault.SwapKind.GIVEN_IN,
                assetIn: IAsset(address(cur)),
                assetOut: IAsset(address(sec)),
                amount: 10e18,
                userData: ""
            }),
            IVault.FundManagement({ sender: bob, fromInternalBalance: false, recipient: payable(bob), toInternalBalance: false }),
            0,
            uint256(-1)
        );
        require(subscriptions == 1, "subscription not reported");
    }

    function _assets(IERC20[] memory tokens) private pure returns (IAsset[] memory assets) {
        assets = new IAsset[](tokens.length);
        for (uint256 i = 0; i < tokens.length; i++) assets[i] = IAsset(address(tokens[i]));
    }

    function _exitRequest() private view returns (IVault.ExitPoolRequest memory) {
        (IERC20[] memory tokens, , ) = vault.getPoolTokens(poolId);
        return
            IVault.ExitPoolRequest({
                assets: _assets(tokens),
                minAmountsOut: new uint256[](tokens.length),
                userData: abi.encode(PrimaryPoolUserData.ExitKind.EXACT_BPT_IN_FOR_TOKENS_OUT, uint256(0)),
                toInternalBalance: false
            });
    }

    // Anyone could exit the pool with no pool tokens and take the subscriptions and the unsold securities
    function testStrangerCannotExit() public {
        IVault.ExitPoolRequest memory request = _exitRequest();
        vm.prank(mallory);
        vm.expectRevert();
        vault.exitPool(poolId, mallory, payable(mallory), request);
    }

    function testIssuerCanExit() public {
        IVault.ExitPoolRequest memory request = _exitRequest();
        uint256 before = cur.balanceOf(address(this));
        vault.exitPool(poolId, address(this), payable(address(this)), request);
        require(cur.balanceOf(address(this)) == before + 20e18, "issuer gets the seed and the subscription");
        require(sec.balanceOf(address(this)) > 0, "issuer gets back unsold securities");
    }
}
