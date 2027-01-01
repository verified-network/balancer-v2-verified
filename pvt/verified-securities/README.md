# Verified security token in the pool tests

The Foundry tests `pkg/pool-*/test/foundry/*VerifiedSecurity.t.sol` run the primary, secondary and margin trading pools with the real Verified security token. The token is made of `Security`, `SecuritiesFactory` and `Client` from verified-securities. `VerifiedSecurityTest.sol` issues the token the way production does:

- the issuer issues it through the factory, with a DP as its issue manager;
- the issuer mints it with `addBalance`;
- the DP whitelists the issue manager, and the issue manager whitelists the Vault.

## Rebuilding the bytecode

`VerifiedSecurities.sol` holds the token's bytecode, compiled with solc 0.5.7. Regenerate it after verified-securities changes:

```sh
# in verified-products: compile verified-securities into test/fixtures/verified-securities
node scripts/build-verified-securities.cjs
# here: write pvt/verified-securities/VerifiedSecurities.sol (or pass another directory of compiled contracts)
node pvt/verified-securities/build.js
```

## Running the tests

Run forge from the repository root, so that `pvt/` sits inside the project. The factories don't compile against the current `BasePoolFactory`, so they are skipped. The mocks are skipped too. Example for the primary pool:

```sh
PKG=pool-primary-issues
FOUNDRY_TEST=pkg/$PKG/test FOUNDRY_LIBS='[]' forge test --root . --contracts pkg/$PKG/contracts --use 0.7.1 \
  --optimize --optimizer-runs 9999 --ignored-error-codes 8261 --ignored-error-codes 5574 \
  --remappings @balancer-labs/v2-interfaces/=pkg/interfaces/ --remappings @balancer-labs/v2-solidity-utils/=pkg/solidity-utils/ \
  --remappings @balancer-labs/v2-vault/=pkg/vault/ --remappings @balancer-labs/v2-pool-utils/=pkg/pool-utils/ \
  --skip "*Factory.sol" --skip "*/test/Mock*" --match-path "pkg/$PKG/test/foundry/*"
```

Run forge from the repository root, not from the package. Run from the package, it compiles the Vault as a library and asks solc 0.7.1 for only some of the bytecode. That makes solc 0.7.1 crash ("Compiled contract not found").
