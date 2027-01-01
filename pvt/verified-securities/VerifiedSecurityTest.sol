// Base of the Foundry tests of the Verified pools with the Verified security token (verified-securities)
//"SPDX-License-Identifier: BUSL1.1"

pragma solidity ^0.7.0;

import "./VerifiedSecurities.sol";

interface VerifiedSecuritiesCheats {
    function prank(address sender) external;
}

/**
 * Issues a security token as in production: a client registry with the roles of the issuer and of the DP, the
 * securities factory, and a token issued by the issuer through the factory with the DP as its issue manager.
 * The test contract is the signer of the client registry (it adds the roles).
 */
abstract contract VerifiedSecurityTest {
    VerifiedSecuritiesCheats private constant cheats = VerifiedSecuritiesCheats(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    address internal constant admin = address(0xAD317);
    address internal constant issuer = address(0x155E2);
    // depositary participant: the issue manager of the token, who offers it in pools and enforces its restrictions
    address internal constant dp = address(0xD9);

    IVerifiedClient internal client;
    IVerifiedSecuritiesFactory internal factory;
    IVerifiedSecurity internal security;

    function _issueSecurity(address currency) internal returns (IVerifiedSecurity) {
        (client, factory) = VerifiedSecurities.deployFactory(address(this), admin);
        client.addRole(address(this), issuer, "India", "Issuer", "1");
        client.addRole(address(this), dp, "India", "DP", "2");

        bytes32[] memory noRestrictions = new bytes32[](0);
        cheats.prank(issuer);
        factory.issueSecurity(
            address(0),
            "notes",
            "Verified Note",
            "XS0000000001",
            currency,
            issuer,
            dp,
            abi.encode(noRestrictions),
            "India",
            false
        );
        address[] memory issues = factory.getIssues();
        security = IVerifiedSecurity(issues[issues.length - 1]);
        require(factory.getDP(address(security)) == dp, "DP of the token");
        require(security.fundsToken() == currency, "funds token of the token");
        return security;
    }

    // the issuer mints tokens through the factory
    function _mintSecurity(address to, uint256 amount) internal {
        cheats.prank(issuer);
        factory.addBalance(address(security), address(0), to, amount);
    }

    function _asDP() internal {
        cheats.prank(dp);
    }

    function _reason(string memory message) internal pure returns (bytes memory) {
        return abi.encodeWithSignature("Error(string)", message);
    }

    function _near(
        uint256 a,
        uint256 b,
        uint256 tolerance,
        string memory what
    ) internal pure {
        require(a > b ? a - b <= tolerance : b - a <= tolerance, what);
    }
}
