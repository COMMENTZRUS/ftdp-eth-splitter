const assert = require("assert");
const { parseEther, parseUnits, ZeroAddress } = require("ethers");
const { createTestEnv, expectRevert } = require("./lib/vm-harness");

async function main() {
  const env = await createTestEnv(6);
  const [owner, admin, alice, bob] = env.wallets;
  let passed = 0;

  async function runTest(name, fn) {
    await fn();
    console.log(`  PASS  ${name}`);
    passed++;
  }

  await runTest("AdminControlledSplitter: multi-token 1e27 RPS + zero-share holding & releaseUnallocated", async () => {
    const usdc = await env.deploy(owner, "MockERC20", ["USD Coin", "USDC", 6]);
    const splitter = await env.deploy(owner, "AdminControlledSplitter", [ZeroAddress]);
    await splitter.tx(owner, "init", [admin.address, [ZeroAddress, usdc.address], ZeroAddress, 0]);

    // Pre-fund 1000 USDC while totalShares == 0 -> held in unallocated
    const preFund = parseUnits("1000", 6);
    await usdc.tx(owner, "mint", [splitter.address, preFund]);
    await splitter.tx(admin, "setSharesMulti", [
      [
        { shareholder: alice.address, shares: 750 },
        { shareholder: bob.address, shares: 250 },
      ],
    ]);

    assert.strictEqual(await splitter.call("availableAllotment", alice.address, usdc.address), 0n);
    await expectRevert(splitter.tx(alice, "releaseUnallocated", []), "NotOwner", splitter.iface);
    await splitter.tx(admin, "releaseUnallocated", []);

    assert.strictEqual(await splitter.call("availableAllotment", alice.address, usdc.address), parseUnits("750", 6));
    assert.strictEqual(await splitter.call("availableAllotment", bob.address, usdc.address), parseUnits("250", 6));

    await splitter.tx(alice, "withdrawAll", [alice.address, usdc.address]);
    await splitter.tx(bob, "withdrawAll", [bob.address, usdc.address]);
    assert.strictEqual(await usdc.call("balanceOf", alice.address), parseUnits("750", 6));
    assert.strictEqual(await usdc.call("balanceOf", bob.address), parseUnits("250", 6));
  });

  await runTest("AutoPullSplitter: 2-tier cascading on-demand pull during withdrawAll", async () => {
    const usdc = await env.deploy(owner, "MockERC20", ["USD Coin", "USDC", 6]);
    const root = await env.deploy(owner, "AdminControlledSplitter", [ZeroAddress]);
    await root.tx(owner, "init", [admin.address, [usdc.address], ZeroAddress, 0]);

    const sub = await env.deploy(owner, "AdminControlledSplitter", [ZeroAddress]);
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
    const splitter = await env.deploy(owner, "AdminControlledSplitter", [ZeroAddress]);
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

  await runTest("ERC20SharesSplitter: initWithAdmin enables releaseUnallocated & recoverFrozenTokens", async () => {
    const usdc = await env.deploy(owner, "MockERC20", ["USD Coin", "USDC", 6]);
    const bonus = await env.deploy(owner, "MockERC20", ["Bonus", "BON", 18]);
    const splitter = await env.deploy(owner, "ERC20SharesSplitter", []);
    const share = await env.deploy(owner, "DynamicSplitterShare", []);

    await splitter.tx(owner, "initWithAdmin", [share.address, admin.address, [usdc.address], ZeroAddress, 0]);
    await share.tx(owner, "init", [splitter.address, "Union Share", "USH", 0, alice.address, admin.address]);

    await usdc.tx(owner, "mint", [splitter.address, parseUnits("400", 6)]);
    await bonus.tx(owner, "mint", [splitter.address, parseEther("25")]);

    await share.tx(admin, "mint", [alice.address, parseEther("100")]);
    await share.tx(admin, "mint", [bob.address, parseEther("100")]);

    await expectRevert(splitter.tx(alice, "releaseUnallocated", []), "NotOwner", splitter.iface);
    await splitter.tx(admin, "releaseUnallocated", []);
    assert.strictEqual(await splitter.call("availableAllotment", alice.address, usdc.address), parseUnits("200", 6));
    assert.strictEqual(await splitter.call("availableAllotment", bob.address, usdc.address), parseUnits("200", 6));

    await expectRevert(
      splitter.tx(alice, "recoverFrozenTokens", [bonus.address, alice.address, parseEther("25")]),
      "NotOwner",
      splitter.iface
    );
    await splitter.tx(admin, "recoverFrozenTokens", [bonus.address, admin.address, parseEther("25")]);
    assert.strictEqual(await bonus.call("balanceOf", admin.address), parseEther("25"));
  });

  console.log(`\nETH Splitter Test Summary: ${passed} passed, 0 failed`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
