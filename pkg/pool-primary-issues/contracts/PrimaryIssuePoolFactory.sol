// Factory to create pools of new issues for security token offerings
// (c) Kallol Borah, 2022
//"SPDX-License-Identifier: BUSL1.1"

pragma solidity ^0.7.0;
pragma experimental ABIEncoderV2;

import "@balancer-labs/v2-interfaces/contracts/vault/IVault.sol";

import "@balancer-labs/v2-pool-utils/contracts/factories/BasePoolFactory.sol";
import "@balancer-labs/v2-pool-utils/contracts/factories/FactoryWidePauseWindow.sol";

import "./PrimaryIssuePool.sol";
import "./interfaces/IPrimaryIssuePoolFactory.sol";

contract PrimaryIssuePoolFactory is BasePoolFactory {
    constructor(IVault vault, IProtocolFeePercentagesProvider protocolFeeProvider) 
        BasePoolFactory(
            vault,
            protocolFeeProvider,
            _INITIAL_PAUSE_WINDOW_DURATION,
            _BUFFER_PERIOD_DURATION,
            type(PrimaryIssuePool).creationCode
        )
    {
        // solhint-disable-previous-line no-empty-blocks
    }

    // the pause window and buffer period of the factories before they were configurable
    uint256 private constant _INITIAL_PAUSE_WINDOW_DURATION = 90 days;
    uint256 private constant _BUFFER_PERIOD_DURATION = 30 days;

    // pools are created with create2: a salt per pool, so that pools of the same parameters do not collide
    uint256 private _nonce;

    function _nextSalt() private returns (bytes32) {
        return keccak256(abi.encode(msg.sender, _nonce++));
    }

    function create(IPrimaryIssuePoolFactory.FactoryPoolParams memory factoryPoolParams
                    ) external returns (address){

        (uint256 pauseWindowDuration, uint256 bufferPeriodDuration) = getPauseConfiguration();
        
        return
            _create(
                abi.encode(
                    getVault(),
                    factoryPoolParams,
                    pauseWindowDuration,
                    bufferPeriodDuration,
                    msg.sender
                ),
            _nextSalt()
            );
    }

}