const assert = require("assert");
const fs = require("fs");
const path = require("path");
const { ethers } = require("ethers");
const { createVM, runTx } = require("@ethereumjs/vm");
const { createBlock } = require("@ethereumjs/block");
const { Common, Mainnet, Hardfork } = require("@ethereumjs/common");
const { createLegacyTx } = require("@ethereumjs/tx");
const { Account, createAddressFromString, hexToBytes, bytesToHex } = require("@ethereumjs/util");

const BUILD_DIR = path.resolve(__dirname, "..", "..", "build");
const CHAIN_ID = 1n;

function loadArtifact(name) {
  return JSON.parse(fs.readFileSync(path.join(BUILD_DIR, `${name}.json`), "utf8"));
}

async function createTestEnv(numAccounts = 15, initialEth = "10000") {
  const common = new Common({ chain: Mainnet, hardfork: Hardfork.Cancun });
  const vm = await createVM({ common });

  const wallets = [];
  for (let i = 1; i <= numAccounts; i++) {
    const pk = "0x" + i.toString(16).padStart(64, "0");
    const wallet = new ethers.Wallet(pk);
    const addr = createAddressFromString(wallet.address);
    await vm.stateManager.putAccount(
      addr,
      new Account(0n, ethers.parseEther(initialEth))
    );
    wallets.push({ wallet, pkBytes: hexToBytes(pk), address: wallet.address });
  }

  let blockNumber = 1n;
  let timestamp = BigInt(Math.floor(Date.now() / 1000));

  function makeBlock() {
    blockNumber += 1n;
    timestamp += 12n;
    return createBlock(
      {
        header: {
          number: blockNumber,
          timestamp,
          gasLimit: 30_000_000n,
          baseFeePerGas: 0n,
          coinbase: createAddressFromString(ethers.ZeroAddress),
        },
      },
      { common }
    );
  }

  async function sendTx(signer, { to, data = "0x", value = 0n }) {
    const addr = createAddressFromString(signer.address);
    const acct = await vm.stateManager.getAccount(addr);
    const txData = {
      nonce: acct ? acct.nonce : 0n,
      gasPrice: 0n,
      gasLimit: 15_000_000n,
      to: to ? createAddressFromString(to) : undefined,
      value,
      data: hexToBytes(data),
    };
    const tx = createLegacyTx(txData, { common }).sign(signer.pkBytes);
    const result = await runTx(vm, {
      tx,
      block: makeBlock(),
      skipBlockGasLimitValidation: true,
    });
    if (result.execResult.exceptionError) {
      const retHex = bytesToHex(result.execResult.returnValue);
      const err = new Error(
        `EVM Revert: ${result.execResult.exceptionError.error} (returnData=${retHex})`
      );
      err.returnData = retHex;
      throw err;
    }
    return result;
  }

  async function staticCall(to, abi, fnName, args = []) {
    const iface = new ethers.Interface(abi);
    const data = iface.encodeFunctionData(fnName, args);
    const res = await vm.evm.runCall({
      to: createAddressFromString(to),
      data: hexToBytes(data),
      gasLimit: 10_000_000n,
      block: makeBlock(),
      isStatic: true,
    });
    if (res.execResult.exceptionError) {
      const retHex = bytesToHex(res.execResult.returnValue);
      throw new Error(`StaticCall Revert (${fnName}): ${res.execResult.exceptionError.error} (${retHex})`);
    }
    const decoded = iface.decodeFunctionResult(fnName, bytesToHex(res.execResult.returnValue));
    return decoded.length === 1 ? decoded[0] : decoded;
  }

  async function deploy(signer, contractName, args = []) {
    const artifact = loadArtifact(contractName);
    const iface = new ethers.Interface(artifact.abi);
    const encodedArgs = args.length > 0 ? iface.encodeDeploy(args).slice(2) : "";
    const deployData = artifact.bytecode + encodedArgs;
    const res = await sendTx(signer, { data: deployData });
    const deployedAddress = ethers.getAddress(res.createdAddress.toString());
    return bind(deployedAddress, contractName);
  }

  function bind(address, contractName) {
    const artifact = loadArtifact(contractName);
    const iface = new ethers.Interface(artifact.abi);
    return {
      address,
      abi: artifact.abi,
      iface,
      async call(fnName, ...args) {
        return staticCall(address, artifact.abi, fnName, args);
      },
      async tx(signer, fnName, args = [], value = 0n) {
        const data = iface.encodeFunctionData(fnName, args);
        return sendTx(signer, { to: address, data, value });
      },
    };
  }

  async function getBalance(addr) {
    const acct = await vm.stateManager.getAccount(createAddressFromString(addr));
    return acct ? acct.balance : 0n;
  }

  return { wallets, sendTx, deploy, bind, getBalance, getTimestamp: () => timestamp };
}

function hashConsentLeaf(uid, flags) {
  return ethers.keccak256(
    ethers.keccak256(ethers.AbiCoder.defaultAbiCoder().encode(["bytes32", "uint256"], [uid, flags]))
  );
}

function buildMerkleTree(leaves) {
  const hashPair = (a, b) =>
    BigInt(a) <= BigInt(b)
      ? ethers.solidityPackedKeccak256(["bytes32", "bytes32"], [a, b])
      : ethers.solidityPackedKeccak256(["bytes32", "bytes32"], [b, a]);

  const layers = [leaves.slice()];
  while (layers[layers.length - 1].length > 1) {
    const prev = layers[layers.length - 1];
    const next = [];
    for (let i = 0; i < prev.length; i += 2) {
      next.push(i + 1 < prev.length ? hashPair(prev[i], prev[i + 1]) : prev[i]);
    }
    layers.push(next);
  }
  const root = layers[layers.length - 1][0];
  const getProof = (index) => {
    const proof = [];
    let idx = index;
    for (let level = 0; level < layers.length - 1; level++) {
      const layer = layers[level];
      const pairIdx = idx % 2 === 0 ? idx + 1 : idx - 1;
      if (pairIdx < layer.length) proof.push(layer[pairIdx]);
      idx = Math.floor(idx / 2);
    }
    return proof;
  };
  return { root, getProof };
}

async function expectRevert(promise, customErrorName, iface) {
  try {
    await promise;
    assert.fail(`Expected revert (${customErrorName}), but succeeded`);
  } catch (err) {
    if (customErrorName && iface && err.returnData && err.returnData !== "0x") {
      const parsed = iface.parseError(err.returnData);
      assert.strictEqual(parsed.name, customErrorName, `Expected ${customErrorName}, got ${parsed.name}`);
    }
  }
}

module.exports = {
  BUILD_DIR,
  CHAIN_ID,
  ethers,
  loadArtifact,
  createTestEnv,
  hashConsentLeaf,
  buildMerkleTree,
  expectRevert,
};
