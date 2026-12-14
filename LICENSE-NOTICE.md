# Licensing & Attribution Notice

## Open-Source License
The `@ftdp/eth-splitter` standalone package (`contracts/splitter/`, `contracts/interfaces/`, `scripts/`, and `test/`) is licensed under **MIT** (see [LICENSE](./LICENSE)).

## Upstream Component Attributions
- **OpenZeppelin Contracts v5**: MIT-licensed security primitives (`ReentrancyGuard`, `SafeERC20`, `EIP712`, `ECDSA`, `Nonces`, `ERC20Permit`, `ERC20Votes`).
- **v1 Legacy Attribution & v2 Clean-Room Migration**: Selected v1 splitter base files carry upstream CTS attribution headers (`Copyright 2022-2025 Dingbat Soy LLC`, MIT). The `@ftdp/eth-splitter` v2 roadmap re-bases onto clean-room MIT `streamy-eth-splitter` with: (1) OpenZeppelin `Math.mulDiv` + `received > recorded` guard, (2) batched `saveRPS()` + `activeShareholders` counter, (3) clean-room `VotesSplitterShare` (`ERC20Votes`) + EIP-712 `setBeneficiaryMeta`, and (4) configurable EIP-712 domain names.
