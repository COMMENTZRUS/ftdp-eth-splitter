# `@ftdp/eth-splitter` v2.0.0

Clean-room MIT Constant-Time MultiSplitter EVM smart contracts for the [Fair Trade Data Protocol (FTDP)](https://fairtradedata.org), Comment Protocol, Panorama, and Streamy.

## Contracts (`contracts/`)

- `IFtdpSplitter.sol` — Constant-time multi-token revenue splitter interface.
- `FtdpBaseSplitter.sol` — Core 1e30 `Math.mulDiv` remainder-preserving RPS engine, `received > recorded` fee-on-transfer guard, zero-share `unallocatedBalance` parking (`releaseUnallocatedToPool`, `releaseUnallocated`, `sweepUnallocated`), cascading upstream auto-pull, `withdrawAllIgnoreUpstream`, configurable EIP-712 domain, and gasless `setBeneficiaryMeta`.
- `FtdpAdminSplitter.sol` — Contribution-weighted admin splitter with single batched `saveRPS()` in `setSharesMulti`, `activeShareholders` counter, EIP-712 `setSharesMultiMeta`, `lockImplementation`, and 2-step ownership (`transferOwnership` / `acceptOwnership`).
- `FtdpERC20Splitter.sol` — Tokenized ERC-20 share splitter with 2-step admin (`transferAdmin` / `acceptAdmin`) and clone-safe `FtdpShareToken` (`ERC20Permit`).
- `VotesSplitterShare.sol` — Clone-safe OpenZeppelin v5 `ERC20Votes` share token compatible with `DataUnionGovernor`.
- `FtdpSplitterFactory.sol` — Deterministic `CREATE2` EIP-1167 minimal proxy factory.

## Testing

```bash
npm install
npm run test:evm      # solc-js + @ethereumjs/vm suite
npx hardhat test      # Hardhat suite
forge test -vv        # Foundry suite (zero external git submodules required)
```

## License

MIT — see [`LICENSE`](./LICENSE).
