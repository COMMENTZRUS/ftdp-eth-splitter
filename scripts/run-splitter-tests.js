const assert = require("assert");
const { parseEther, parseUnits, ZeroAddress, keccak256, toUtf8Bytes } = require("ethers");
const { createTestEnv, expectRevert } = require("./lib/vm-harness");

async function main() {
  const env = await createTestEnv(8);
  const [owner, admin, alice, bob, treasury, nextAdmin] = env.wallets;
  let passed = 0;

  async function runTest(name, fn) {
    await fn();
    console.log(`  PASS  ${name}`);
    passed++;
  }

  await runTest("FtdpAdminSplitter: multi-token 1e30 RPS + activeShareholders + sweep & releaseUnallocated", async () => {
    const usdc = await env.deploy(owner, "MockERC20", ["USD Coin", "USDC", 6]);
    const splitter = await env.deploy(owner, "FtdpAdminSplitter", [false, "FTDPDataUnion"]);
    await splitter.tx(owner, "init", [admin.address, [ZeroAddress, usdc.address], ZeroAddress, 0]);

    const preFund = parseUnits("1000", 6);
    await usdc.tx(owner, "mint", [splitter.address, preFund]);
    await splitter.tx(admin, "setSharesMulti", [
      [
        { shareholder: alice.address, shares: 750 },
        { shareholder: bob.address, shares: 250 },
      ],
    ]);

    assert.strictEqual(await splitter.call("activeShareholders"), 2n);
    assert.strictEqual(await splitter.call("availableAllotment", alice.address, usdc.address), 0n);
    await expectRevert(splitter.tx(alice, "releaseUnallocated()", []), "NotOwner", splitter.iface);

    await splitter.tx(admin, "sweepUnallocated", [usdc.address, treasury.address, parseUnits("200", 6)]);
    assert.strictEqual(await usdc.call("balanceOf", treasury.address), parseUnits("200", 6));

    await splitter.tx(admin, "releaseUnallocated(address)", [usdc.address]);
    assert.strictEqual(await splitter.call("availableAllotment", alice.address, usdc.address), parseUnits("600", 6));
    assert.strictEqual(await splitter.call("availableAllotment", bob.address, usdc.address), parseUnits("200", 6));

    await splitter.tx(alice, "withdrawAll", [alice.address, usdc.address]);
    await splitter.tx(bob, "withdrawAll", [bob.address, usdc.address]);
    assert.strictEqual(await usdc.call("balanceOf", alice.address), parseUnits("600", 6));
    assert.strictEqual(await usdc.call("balanceOf", bob.address), parseUnits("200", 6));
  });

  await runTest("FtdpAdminSplitter: 2-tier cascading auto-pull during withdrawAll", async () => {
    const usdc = await env.deploy(owner, "MockERC20", ["USD Coin", "USDC", 6]);
    const root = await env.deploy(owner, "FtdpAdminSplitter", [false, "FTDPDataUnion"]);
    await root.tx(owner, "init", [admin.address, [usdc.address], ZeroAddress, 0]);

    const sub = await env.deploy(owner, "FtdpAdminSplitter", [false, "FTDPDataUnion"]);
    await sub.tx(owner, "init", [admin.address, [usdc.address], root.address, 0]);

    await root.tx(admin, "setShares", [sub.address, 100]);
    await sub.tx(admin, "setSharesMulti", [
      [
        { shareholder: alice.address, shares: 60 },
        { shareholder: bob.address, shares: 40 },
      ],
    ]);

    await usdc.tx(owner, "mint", [root.address, parseUnits("500", 6)]);
    await sub.tx(alice, "withdrawAll", [alice.address, usdc.address]);
    await sub.tx(bob, "withdrawAll", [bob.address, usdc.address]);
    assert.strictEqual(await usdc.call("balanceOf", alice.address), parseUnits("300", 6));
    assert.strictEqual(await usdc.call("balanceOf", bob.address), parseUnits("200", 6));
  });

  await runTest("ReentrancyGuard: blocks native ETH reentrancy on withdrawAll", async () => {
    const splitter = await env.deploy(owner, "FtdpAdminSplitter", [false, "FTDPDataUnion"]);
    await splitter.tx(owner, "init", [admin.address, [ZeroAddress], ZeroAddress, 0]);
    const attacker = await env.deploy(owner, "ReentrantReceiver", [splitter.address]);

    await splitter.tx(admin, "setSharesMulti", [
      [
        { shareholder: attacker.address, shares: 50 },
        { shareholder: bob.address, shares: 50 },
      ],
    ]);
    await env.sendTx(owner, { to: splitter.address, value: parseEther("2") });
    await attacker.tx(owner, "attack", []);
    assert.strictEqual(await env.getBalance(attacker.address), parseEther("1"));
    assert.strictEqual(await splitter.call("availableAllotment", bob.address, ZeroAddress), parseEther("1"));
  });

  await runTest("FtdpERC20Splitter + VotesSplitterShare + FtdpSplitterFactory: CREATE2, 2-step admin & recoverNonSplitToken", async () => {
    const usdc = await env.deploy(owner, "MockERC20", ["USD Coin", "USDC", 6]);
    const bonus = await env.deploy(owner, "MockERC20", ["Bonus", "BON", 18]);
    const adminImpl = await env.deploy(owner, "FtdpAdminSplitter", [true, "FTDPDataUnion"]);
    const ercImpl = await env.deploy(owner, "FtdpERC20Splitter", [true, "FTDPDataUnion"]);
    const factory = await env.deploy(owner, "FtdpSplitterFactory", [adminImpl.address, ercImpl.address]);

    const salt = keccak256(toUtf8Bytes("erc20-votes-evm-js"));
    const predicted = await factory.call("predictERC20SplitterAddress", owner.address, salt);
    const share = await env.deploy(owner, "VotesSplitterShare", [false]);
    await share.tx(owner, "init", [predicted, "Union Share", "USH", 0, alice.address, admin.address]);
    await factory.tx(owner, "deployERC20Splitter", [salt, admin.address, share.address, [usdc.address], ZeroAddress, 0]);
    const splitter = env.bind(predicted, "FtdpERC20Splitter");

    await usdc.tx(owner, "mint", [predicted, parseUnits("400", 6)]);
    await bonus.tx(owner, "mint", [predicted, parseEther("25")]);

    await share.tx(admin, "mint", [alice.address, parseEther("100")]);
    await share.tx(admin, "mint", [bob.address, parseEther("100")]);

    await expectRevert(splitter.tx(alice, "releaseUnallocated()", []), "NotAdmin", splitter.iface);
    await splitter.tx(admin, "releaseUnallocated()", []);
    assert.strictEqual(await splitter.call("availableAllotment", alice.address, usdc.address), parseUnits("200", 6));
    assert.strictEqual(await splitter.call("availableAllotment", bob.address, usdc.address), parseUnits("200", 6));

    await expectRevert(
      splitter.tx(alice, "recoverNonSplitToken", [bonus.address, alice.address, parseEther("25")]),
      "NotAdmin",
      splitter.iface
    );
    await splitter.tx(admin, "recoverNonSplitToken", [bonus.address, admin.address, parseEther("25")]);
    assert.strictEqual(await bonus.call("balanceOf", admin.address), parseEther("25"));

    await splitter.tx(admin, "transferAdmin", [nextAdmin.address]);
    assert.strictEqual(await splitter.call("admin"), admin.address);
    await splitter.tx(nextAdmin, "acceptAdmin", []);
    assert.strictEqual(await splitter.call("admin"), nextAdmin.address);
  });

  await runTest("M-4: public saveAccrual pulls upstream and never bricks withdrawAllIgnoreUpstream", async () => {
    const usdc = await env.deploy(owner, "MockERC20", ["USD Coin", "USDC", 6]);
    const root = await env.deploy(owner, "FtdpAdminSplitter", [false, "FTDPDataUnion"]);
    await root.tx(owner, "init", [admin.address, [usdc.address], ZeroAddress, 0]);
    const sub = await env.deploy(owner, "FtdpAdminSplitter", [false, "FTDPDataUnion"]);
    await sub.tx(owner, "init", [admin.address, [usdc.address], root.address, 0]);

    await root.tx(admin, "setShares", [sub.address, 100]);
    await sub.tx(admin, "setSharesMulti", [
      [
        { shareholder: alice.address, shares: 60 },
        { shareholder: bob.address, shares: 40 },
      ],
    ]);

    await usdc.tx(owner, "mint", [root.address, parseUnits("500", 6)]);
    await usdc.tx(owner, "mint", [sub.address, parseUnits("100", 6)]);
    // Anyone calling public saveAccrual(alice) must pull upstream first via saveRPS()
    await sub.tx(bob, "saveAccrual", [alice.address]);
    await usdc.tx(owner, "mint", [sub.address, parseUnits("100", 6)]);
    await sub.tx(alice, "withdrawAllIgnoreUpstream", [alice.address, usdc.address]);
    assert.strictEqual(await usdc.call("balanceOf", alice.address), parseUnits("420", 6));
    assert.strictEqual((await sub.call("upstreamSplitter")).toLowerCase(), root.address.toLowerCase());
  });

  await runTest("H-1/H-2/M-2/L-13/L-14: upstream cycle & disconnect, scoped CREATE2, short EIP-712, 2-step minter & init guard", async () => {
    const usdc = await env.deploy(owner, "MockERC20", ["USD Coin", "USDC", 6]);
    const a = await env.deploy(owner, "FtdpAdminSplitter", [false, "FTDPDataUnion"]);
    await a.tx(owner, "init", [admin.address, [usdc.address], ZeroAddress, 0]);
    const b = await env.deploy(owner, "FtdpAdminSplitter", [false, "FTDPDataUnion"]);
    await b.tx(owner, "init", [admin.address, [usdc.address], a.address, 0]);

    // EOA upstream rejected, 2-node cycle A->B->A rejected, disconnect to ZeroAddress works
    await expectRevert(a.tx(admin, "setUpstreamSplitter", [alice.address]), "InvalidUpstream", a.iface);
    await expectRevert(a.tx(admin, "setUpstreamSplitter", [b.address]), "InvalidUpstream", a.iface);
    await b.tx(admin, "setUpstreamSplitter", [ZeroAddress]);
    assert.strictEqual((await b.call("upstreamSplitter")).toLowerCase(), ZeroAddress.toLowerCase());

    // saveRPSForToken checkpoints a single token
    await a.tx(admin, "setShares", [alice.address, 100]);
    await usdc.tx(owner, "mint", [a.address, parseUnits("50", 6)]);
    await a.tx(bob, "saveRPSForToken", [usdc.address]);
    assert.strictEqual(await a.call("availableAllotment", alice.address, usdc.address), parseUnits("50", 6));

    // EIP-712 name >= 32 bytes rejected
    await expectRevert(
      env.deploy(owner, "FtdpAdminSplitter", [false, "ThisEip712DomainNameIsDefinitelyTooLongForShortStrings"]),
      "ShortStringTooLong",
      a.iface
    );

    // Factory rejects uninitialized implementation
    const badImpl = await env.deploy(owner, "FtdpAdminSplitter", [false, "FTDPDataUnion"]);
    const goodErcImpl = await env.deploy(owner, "FtdpERC20Splitter", [true, "FTDPDataUnion"]);
    const goodAdminImpl = await env.deploy(owner, "FtdpAdminSplitter", [true, "FTDPDataUnion"]);
    await expectRevert(
      env.deploy(owner, "FtdpSplitterFactory", [badImpl.address, goodErcImpl.address]),
      "UninitializedImplementation"
    );

    // Scoped CREATE2 differs across deployers for same salt
    const factory = await env.deploy(owner, "FtdpSplitterFactory", [goodAdminImpl.address, goodErcImpl.address]);
    const salt = keccak256(toUtf8Bytes("shared-salt"));
    const predOwner = await factory.call("predictAdminSplitterAddress", owner.address, salt);
    const predAlice = await factory.call("predictAdminSplitterAddress", alice.address, salt);
    assert.notStrictEqual(predOwner.toLowerCase(), predAlice.toLowerCase());

    // 2-step minter transfer on FtdpShareToken & VotesSplitterShare
    const share = await env.deploy(owner, "VotesSplitterShare", [false]);
    await share.tx(owner, "init", [a.address, "Vote", "VT", 0, alice.address, admin.address]);
    await share.tx(admin, "proposeMinter", [nextAdmin.address]);
    assert.strictEqual((await share.call("minter")).toLowerCase(), admin.address.toLowerCase());
    await expectRevert(share.tx(alice, "acceptMinter", []), "NotPendingMinter", share.iface);
    await share.tx(nextAdmin, "acceptMinter", []);
    assert.strictEqual((await share.call("minter")).toLowerCase(), nextAdmin.address.toLowerCase());
  });

  console.log(`\nETH Splitter Test Summary: ${passed} passed, 0 failed`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
