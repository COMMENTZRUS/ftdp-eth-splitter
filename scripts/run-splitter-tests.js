const assert = require("assert");
const path = require("path");
const { parseEther, parseUnits, ZeroAddress } = require("ethers");
const { createTestEnv, expectRevert } = require("./lib/vm-harness");

const BUILD_DIR = path.resolve(__dirname, "../build");

async function main() {
  const env = await createTestEnv(BUILD_DIR);
  const [owner, admin, alice, bob] = env.accounts;
  let passed = 0;

  async function runTest(name, fn) {
    await fn();
    console.log(`  PASS  ${name}`);
    passed++;
  }

  await runTest("AdminControlledSplitter: multi-token 1e27 RPS + zero-share holding & releaseUnallocated", async () => {
    const usdc = await env.deploy("MockERC20", ["USD Coin", "USDC", 6], owner);
    const splitter = await env.deploy("AdminControlledSplitter", [owner.address], owner);
    await splitter.send(owner, "init", [admin.address, [ZeroAddress, usdc.address], ZeroAddress, 0]);

    // Pre-fund 1000 USDC while totalShares == 0 -> held in unallocated
    const preFund = parseUnits("1000", 6);
    await usdc.send(owner, "mint", [splitter.address, preFund]);
    await splitter.send(admin, "setSharesMulti", [
      [
        { shareholder: alice.address, shares: 750 },
        { shareholder: bob.address, shares: 250 },
      ],
    ]);

    assert.strictEqual(await splitter.call("availableAllotment", [alice.address, usdc.address]), 0n);
    await expectRevert(splitter.send(alice, "releaseUnallocated", []));
    await splitter.send(admin, "releaseUnallocated", []);

    assert.strictEqual(await splitter.call("availableAllotment", [alice.address, usdc.address]), parseUnits("750", 6));
    assert.strictEqual(await splitter.call("availableAllotment", [bob.address, usdc.address]), parseUnits("250", 6));

    await splitter.send(alice, "withdrawAll", [alice.address, usdc.address]);
    await splitter.send(bob, "withdrawAll", [bob.address, usdc.address]);
    assert.strictEqual(await usdc.call("balanceOf", [alice.address]), parseUnits("750", 6));
    assert.strictEqual(await usdc.call("balanceOf", [bob.address]), parseUnits("250", 6));
  });

  await runTest("AutoPullSplitter: 2-tier cascading on-demand pull during withdrawAll", async () => {
    const usdc = await env.deploy("MockERC20", ["USD Coin", "USDC", 6], owner);
    const root = await env.deploy("AdminControlledSplitter", [owner.address], owner);
    await root.send(owner, "init", [admin.address, [usdc.address], ZeroAddress, 0]);

    const sub = await env.deploy("AdminControlledSplitter", [owner.address], owner);
    await sub.send(owner, "init", [admin.address, [usdc.address], root.address, 0]);

    await root.send(admin, "setShares", [sub.address, 100]);
    await sub.send(admin, "setSharesMulti", [
      [
        { shareholder: alice.address, shares: 60 },
        { shareholder: bob.address, shares: 40 },
      ],
    ]);

    await usdc.send(owner, "mint", [root.address, parseUnits("500", 6)]);
    await sub.send(alice, "withdrawAll", [alice.address, usdc.address]);
    await sub.send(bob, "withdrawAll", [bob.address, usdc.address]);
    assert.strictEqual(await usdc.call("balanceOf", [alice.address]), parseUnits("300", 6));
    assert.strictEqual(await usdc.call("balanceOf", [bob.address]), parseUnits("200", 6));
  });

  await runTest("ReentrancyGuard: blocks native ETH reentrancy on withdrawAll", async () => {
    const splitter = await env.deploy("AdminControlledSplitter", [owner.address], owner);
    await splitter.send(owner, "init", [admin.address, [ZeroAddress], ZeroAddress, 0]);
    const attacker = await env.deploy("ReentrantReceiver", [splitter.address], owner);

    await splitter.send(admin, "setSharesMulti", [
      [
        { shareholder: attacker.address, shares: 50 },
        { shareholder: bob.address, shares: 50 },
      ],
    ]);
    await env.sendEth(owner, splitter.address, parseEther("2"));
    await attacker.send(owner, "attack", []);
    assert.strictEqual(await env.getEthBalance(attacker.address), parseEther("1"));
    assert.strictEqual(await splitter.call("availableAllotment", [bob.address, ZeroAddress]), parseEther("1"));
  });

  await runTest("ERC20SharesSplitter: initWithAdmin enables releaseUnallocated & recoverFrozenTokens", async () => {
    const usdc = await env.deploy("MockERC20", ["USD Coin", "USDC", 6], owner);
    const bonus = await env.deploy("MockERC20", ["Bonus", "BON", 18], owner);
    const splitter = await env.deploy("ERC20SharesSplitter", [], owner);
    const share = await env.deploy("DynamicSplitterShare", [], owner);

    await splitter.send(owner, "initWithAdmin", [share.address, [usdc.address], ZeroAddress, 0, admin.address]);
    await share.send(owner, "init", [splitter.address, "Union Share", "USH", 0, alice.address, admin.address]);

    await usdc.send(owner, "mint", [splitter.address, parseUnits("400", 6)]);
    await bonus.send(owner, "mint", [splitter.address, parseEther("25")]);

    await share.send(admin, "mint", [alice.address, parseEther("100")]);
    await share.send(admin, "mint", [bob.address, parseEther("100")]);

    await expectRevert(splitter.send(alice, "releaseUnallocated", []));
    await splitter.send(admin, "releaseUnallocated", []);
    assert.strictEqual(await splitter.call("availableAllotment", [alice.address, usdc.address]), parseUnits("200", 6));
    assert.strictEqual(await splitter.call("availableAllotment", [bob.address, usdc.address]), parseUnits("200", 6));

    await expectRevert(splitter.send(alice, "recoverFrozenTokens", [bonus.address, alice.address]));
    await splitter.send(admin, "recoverFrozenTokens", [bonus.address, admin.address]);
    assert.strictEqual(await bonus.call("balanceOf", [admin.address]), parseEther("25"));
  });

  console.log(`\nETH Splitter Test Summary: ${passed} passed, 0 failed`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
