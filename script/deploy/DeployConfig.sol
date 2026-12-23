// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Script} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {Artifacts} from "../olo/Artifacts.sol";
import {MarketLib} from "olobook/src/types/Market.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";
import {Config, MarketSpec, Prior, Recorded} from "./DeployTypes.sol";

/// @notice DeployOlo's configuration: read from the environment (docs/DEPLOY_OLO.md, section 2), checked where it
/// needs no book (the chain's native currency, the sentinel's terms), and the record of an earlier deployment a run
/// continues. Nothing here reads a book or sends a transaction.
abstract contract DeployConfig is Script {
    /// The highest fee `listMarketQuote` accepts, in ppm (BadMarketConfig above): GLOBAL_FEE_FLOOR's bound too.
    uint256 internal constant MAX_FEE_PPM = MarketLib.MAX_FEE_PPM;
    /// The sentinel's delay bounds (the core's OloSentinel MIN_DELAY, MAX_DELAY: BadDelay outside).
    uint256 internal constant MIN_SENTINEL_DELAY = 1 days;
    uint256 internal constant MAX_SENTINEL_DELAY = 30 days;
    /// The local chain, where SENTINEL_ADMIN and SENTINEL_GUARDIAN need no code.
    uint256 internal constant LOCAL_CHAIN = 31337;

    /// The configuration from the environment (see the contract's notice). forge loads the project's .env into
    /// tests too, so test_run_from_env sets every variable read here: add a new one there.
    function config() public view returns (Config memory cfg) {
        bool live = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) || vm.isContext(VmSafe.ForgeContext.ScriptResume);
        (cfg.pk, cfg.deployer) =
            signer(vm.envOr("DEPLOYER_PRIVATE_KEY", string("")), vm.envOr("DEPLOYER", string("")), live);
        address deployer = cfg.deployer;
        cfg.feeRecipient = vm.envOr("FEE_RECIPIENT", deployer);
        cfg.newOwner = vm.envOr("NEW_OWNER", address(0));
        cfg.artifacts = vm.envOr("OLO_ARTIFACTS", string(Artifacts.CORE_OUT));
        cfg.routerArtifact = vm.envOr("ROUTER_ARTIFACT", string(""));
        if (bytes(cfg.routerArtifact).length == 0 && vm.envOr("ROUTER", uint256(0)) != 0) {
            cfg.routerArtifact = Artifacts.ROUTER_ART;
        }
        cfg.uncross = vm.envOr("UNCROSS", uint256(0)) != 0;
        cfg.factories = vm.envOr("FACTORIES", uint256(0)) != 0;
        cfg.weth = vm.envOr("WETH", address(0));
        cfg.book = vm.envOr("BOOK", address(0));
        cfg.ext = vm.envOr("EXT", address(0));
        uint256 start = vm.envOr("START_BLOCK", type(uint256).max);
        if (start != type(uint256).max) {
            cfg.startGiven = true;
            cfg.startBlock = start;
        }
        uint256 share = vm.envOr("GLOBAL_MAKER_BPS", type(uint256).max);
        if (share != type(uint256).max) {
            require(share <= 10_000, "GLOBAL_MAKER_BPS above 10000");
            cfg.setGlobalShare = true;
            cfg.globalShareBps = uint16(share);
        }
        uint256 floor = vm.envOr("GLOBAL_FEE_FLOOR", type(uint256).max);
        if (floor != type(uint256).max) {
            require(floor <= MAX_FEE_PPM, "GLOBAL_FEE_FLOOR above 1000000");
            cfg.setGlobalFloor = true;
            cfg.globalFloorPpm = uint24(floor);
        }
        cfg.nativeTokenChecked = vm.envOr("NATIVE_TOKEN_CHECKED", uint256(0));
        uint256 fee = vm.envOr("LISTING_FEE", type(uint256).max);
        if (fee != type(uint256).max) {
            require(fee <= type(uint80).max, "LISTING_FEE above 2^80 - 1");
            cfg.setListingFee = true;
            cfg.listingFee = uint80(fee);
        }
        cfg.allowLookAlike = vm.envOr("ALLOW_LOOKALIKE", false);
        cfg.sentinelAdmin = vm.envOr("SENTINEL_ADMIN", address(0));
        string memory guardian = vm.envOr("SENTINEL_GUARDIAN", string(""));
        if (bytes(guardian).length != 0) {
            cfg.sentinelGuardianGiven = true;
            cfg.sentinelGuardian = vm.parseAddress(guardian);
        }
        string memory delay = vm.envOr("SENTINEL_DELAY", string(""));
        if (bytes(delay).length != 0) {
            cfg.sentinelDelayGiven = true;
            cfg.sentinelDelay = vm.parseUint(delay);
        }
        cfg.sentinelEoa = vm.envOr("SENTINEL_EOA", uint256(0));
        cfg.rpcUrl = vm.envOr("PUBLIC_RPC_URL", string(""));
        string memory file = vm.envOr("MARKETS_FILE", string(""));
        MarketSpec[] memory fromFile =
            bytes(file).length == 0 ? new MarketSpec[](0) : marketsFromJson(vm.readFile(file));
        string memory list = vm.envOr("MARKETS", string(""));
        MarketSpec[] memory fromEnv = bytes(list).length == 0 ? new MarketSpec[](0) : marketsFromList(list);
        cfg.markets = new MarketSpec[](fromFile.length + fromEnv.length);
        for (uint256 i; i < fromFile.length; ++i) {
            cfg.markets[i] = fromFile[i];
        }
        for (uint256 i; i < fromEnv.length; ++i) {
            cfg.markets[fromFile.length + i] = fromEnv[i];
        }
        string memory chain = vm.toString(block.chainid);
        // the record a run with BOOK continues: DEPLOYMENTS_OUT, else the environment's (`recordPath`)
        cfg.prior = vm.envOr("DEPLOYMENTS_OUT", recordPath());
        // a dry run writes beside the record (<record>.dry-run.json), never over it: its listings were only simulated.
        // A live run writes the candidate (<record>.pending.json): forge runs the script before it broadcasts, so what
        // it writes is the simulation's, and `promote` puts it in place of the record once the chain shows it. A
        // keyless dry run (DEPLOYER) writes the candidate too: its transactions are the plan a wallet sends
        cfg.out = vm.isContext(VmSafe.ForgeContext.ScriptDryRun)
            ? cfg.pk == 0 ? pendingPath(cfg.prior) : dryRunPath(cfg.prior)
            : live
                ? pendingPath(cfg.prior)
                : vm.envOr("DEPLOYMENTS_OUT", string.concat("deployments/", chain, ".local.json"));
    }

    /// @notice The record's default path, the environment DEPLOY_ENV names (staging or production,
    /// docs/DEPLOY_OLO.md, section 2): `deployments/<env>/<chainId>.json`. With no DEPLOY_ENV,
    /// `deployments/<chainId>.json`, on a local chain alone: on a real chain a run names its environment, or its record
    /// with DEPLOYMENTS_OUT, so that no record lands outside both environments. With DEPLOY_ENV, a DEPLOYMENTS_OUT lies
    /// in that environment's directory. `promote` reads it too.
    function recordPath() public view returns (string memory) {
        return recordPathOf(vm.envOr("DEPLOY_ENV", string("")), vm.envOr("DEPLOYMENTS_OUT", string("")), block.chainid);
    }

    /// @notice `recordPath` for DEPLOY_ENV `env` and DEPLOYMENTS_OUT `out` ("" when not given) on chain `chainId`.
    function recordPathOf(string memory env, string memory out, uint256 chainId) public pure returns (string memory) {
        string memory chain = vm.toString(chainId);
        if (bytes(env).length == 0) {
            require(
                chainId == LOCAL_CHAIN || bytes(out).length != 0,
                string.concat(
                    "chain ",
                    chain,
                    ": set DEPLOY_ENV (staging or production), the environment whose record this is (deployments/<env>/",
                    chain,
                    ".json)"
                )
            );
            return string.concat("deployments/", chain, ".json");
        }
        require(
            keccak256(bytes(env)) == keccak256("staging") || keccak256(bytes(env)) == keccak256("production"),
            "DEPLOY_ENV is staging or production"
        );
        string memory dir = string.concat("deployments/", env, "/");
        require(
            bytes(out).length == 0 || _startsWith(out, dir),
            string.concat("DEPLOYMENTS_OUT is not in ", dir, ": DEPLOY_ENV names the environment whose record it is")
        );
        return string.concat(dir, chain, ".json");
    }

    function _startsWith(string memory s, string memory prefix) internal pure returns (bool) {
        bytes memory a = bytes(s);
        bytes memory b = bytes(prefix);
        if (a.length < b.length) return false;
        for (uint256 i; i < b.length; ++i) {
            if (a[i] != b[i]) return false;
        }
        return true;
    }

    /// @notice The deployer from DEPLOYER_PRIVATE_KEY (`key`) and DEPLOYER (`account`), each "" when not given: the key
    /// and its address, or with no key DEPLOYER alone (pk 0), a dry run whose transactions forge records as that
    /// account's for a wallet to sign (docs/DEPLOY_OLO.md, section 3); never a live run (`live`), which has nothing to
    /// sign with. Both given: DEPLOYER must be the key's address.
    function signer(string memory key, string memory account, bool live)
        public
        pure
        returns (uint256 pk, address deployer)
    {
        if (bytes(key).length != 0) {
            pk = vm.parseUint(key);
            deployer = vm.addr(pk);
            require(
                bytes(account).length == 0 || vm.parseAddress(account) == deployer,
                "DEPLOYER is not DEPLOYER_PRIVATE_KEY's address"
            );
            return (pk, deployer);
        }
        require(
            bytes(account).length != 0,
            "DEPLOYER_PRIVATE_KEY or DEPLOYER is required (DEPLOYER: a dry run whose transactions a wallet signs)"
        );
        deployer = vm.parseAddress(account);
        require(deployer != address(0), "DEPLOYER is the zero address");
        require(
            !live,
            "DEPLOYER without DEPLOYER_PRIVATE_KEY is a dry run only (no --broadcast): a wallet sends its transactions (docs/DEPLOY_OLO.md, section 3)"
        );
    }

    /// The deployer of `cfg`: its key's address, else `cfg.deployer` (a keyless dry run). Both set: the same account.
    function _deployerOf(Config memory cfg) internal pure returns (address deployer) {
        if (cfg.pk == 0) {
            require(
                cfg.deployer != address(0),
                "DEPLOYER_PRIVATE_KEY or DEPLOYER is required (DEPLOYER: a dry run whose transactions a wallet signs)"
            );
            return cfg.deployer;
        }
        deployer = vm.addr(cfg.pk);
        require(
            cfg.deployer == address(0) || cfg.deployer == deployer, "DEPLOYER is not DEPLOYER_PRIVATE_KEY's address"
        );
    }

    /// Reverts unless the chain is one whose native currency is known to be no ERC-20 token as well (Ethereum, BSC,
    /// Base and Arbitrum, each with its testnet, and a local chain) or NATIVE_TOKEN_CHECKED (`checked`) names it: where the
    /// native currency is also a token, a deposit of it is the book's native balance, which collectFees(address(0)),
    /// anyone's call, pays to the fee recipient.
    function _requireNativeTokenChecked(uint256 checked) internal view {
        uint256 id = block.chainid;
        bool known = id == 1 || id == 11155111 || id == 56 || id == 97 || id == 8453 || id == 84532 || id == 42161
            || id == 421614 || id == LOCAL_CHAIN;
        require(
            known || checked == id,
            string.concat(
                "chain ",
                vm.toString(id),
                ": its native currency may also be an ERC-20 token (collectFees(address(0)) would pay its deposits out): check it (docs/DEPLOY_OLO.md), then set NATIVE_TOKEN_CHECKED=",
                vm.toString(id)
            )
        );
    }

    /// The sentinel's configuration, before anything is sent: SENTINEL_GUARDIAN or SENTINEL_DELAY with no
    /// SENTINEL_ADMIN would deploy no sentinel, silently; with it, NEW_OWNER is refused (the book has one owner), both
    /// are required (no protection set by omission) and the delay is the sentinel's (1 to 30 days); the guardian is
    /// not the admin (it cancels the admin's ops). On any chain but a local one the admin, and a guardian, must have
    /// code: a mistyped address, or a multisig that exists only on another chain, would take the book's owner calls
    /// for good. SENTINEL_EOA naming the chain takes accounts without code (a key, a hardware wallet): the admin only
    /// when it is the deployer, whose signature on the run shows that its key exists, and any guardian, which the admin
    /// can replace.
    function _checkSentinel(Config memory cfg) internal view {
        if (cfg.sentinelAdmin == address(0)) {
            require(!cfg.sentinelGuardianGiven, "SENTINEL_GUARDIAN is set, SENTINEL_ADMIN is not");
            require(!cfg.sentinelDelayGiven, "SENTINEL_DELAY is set, SENTINEL_ADMIN is not");
            return;
        }
        require(cfg.newOwner == address(0), "set SENTINEL_ADMIN or NEW_OWNER, not both");
        require(
            cfg.sentinelGuardianGiven,
            "SENTINEL_GUARDIAN is required with SENTINEL_ADMIN (the zero address: no guardian)"
        );
        require(cfg.sentinelDelayGiven, "SENTINEL_DELAY is required with SENTINEL_ADMIN (seconds, 1 to 30 days)");
        require(
            cfg.sentinelDelay >= MIN_SENTINEL_DELAY && cfg.sentinelDelay <= MAX_SENTINEL_DELAY,
            "SENTINEL_DELAY is 1 to 30 days"
        );
        require(
            cfg.sentinelGuardian != cfg.sentinelAdmin,
            "SENTINEL_GUARDIAN is SENTINEL_ADMIN: the guardian cancels the admin's ops, so it is another multisig"
        );
        if (block.chainid == LOCAL_CHAIN) return;
        string memory chain = vm.toString(block.chainid);
        bool eoa = cfg.sentinelEoa == block.chainid;
        if (cfg.sentinelAdmin.code.length == 0) {
            require(
                eoa,
                string.concat(
                    "SENTINEL_ADMIN has no code on chain ",
                    chain,
                    ": the admin is a multisig on this chain; the deployer's own account only with SENTINEL_EOA=",
                    chain,
                    " (docs/DEPLOY_OLO.md)"
                )
            );
            require(
                cfg.sentinelAdmin == _deployerOf(cfg),
                string.concat(
                    "SENTINEL_ADMIN has no code on chain ",
                    chain,
                    " and is not the deployer: with SENTINEL_EOA an admin without code is the deployer's own account (docs/DEPLOY_OLO.md)"
                )
            );
        }
        require(
            eoa || cfg.sentinelGuardian == address(0) || cfg.sentinelGuardian.code.length != 0,
            string.concat(
                "SENTINEL_GUARDIAN has no code on chain ",
                chain,
                ": the guardian is a multisig on this chain, or the zero address for none; an account without code only with SENTINEL_EOA=",
                chain,
                " (docs/DEPLOY_OLO.md)"
            )
        );
    }

    /// The chain's own block number, the one START_BLOCK, the record's blocks and an indexer count in. On an Arbitrum
    /// Nitro chain (Arbitrum One and other Nitro chains) the NUMBER opcode, `block.number`, is the L1 block's, and forge's fork
    /// gives the same: a run on a fork asks its node (`eth_blockNumber`). With no fork (the tests) the call reverts and
    /// `block.number` is the chain's own.
    function _chainHead() internal returns (uint256 head) {
        head = block.number;
        try vm.rpc("eth_blockNumber", "[]") returns (bytes memory n) {
            head = 0;
            for (uint256 i; i < n.length; ++i) {
                head = (head << 8) | uint8(n[i]);
            }
        } catch {}
    }

    /// With BOOK and a file to write: the record of the book's deployment, read before anything is sent. From the
    /// file `cfg.prior` when there is one, which must be this book's on this chain (a run never overwrites another
    /// deployment's record); START_BLOCK lowers its startBlock. Without one, START_BLOCK is required: this run
    /// cannot know when the book was deployed, nor its router or deployer (null). `head` is the chain's (`_chainHead`).
    function _prior(Config memory cfg, uint256 head) internal view returns (Prior memory p) {
        if (cfg.book == address(0) || bytes(cfg.out).length == 0) return p;
        // with no record yet, the candidate of the live run that deployed the book (`promote` not run, or refused)
        string memory path = cfg.prior;
        bool candidate = bytes(path).length != 0 && vm.exists(pendingPath(path));
        if (candidate && !vm.exists(path)) path = pendingPath(path);
        if (bytes(path).length != 0 && vm.exists(path)) {
            string memory json = vm.readFile(path);
            require(
                _jsonAddr(json, ".book") == cfg.book && vm.parseJsonUint(json, ".chainId") == block.chainid,
                string.concat(path, " records another deployment: set DEPLOYMENTS_OUT for this book's record")
            );
            p.startBlock = vm.parseJsonUint(json, ".startBlock");
            p.router = _jsonAddr(json, ".router");
            try vm.parseJsonBytes32(json, ".routerCodeHash") returns (bytes32 h) {
                p.routerCodeHash = h;
            } catch {}
            p.weth = _jsonAddr(json, ".weth");
            (p.uncross, p.brokerFactory, p.flipFactory) = _periphery(json);
            // beside a record, this book's candidate: its router may have landed while the rest of its run did not
            if (candidate && !Artifacts.endsWith(path, ".pending.json")) {
                string memory pending = vm.readFile(pendingPath(path));
                if (_jsonAddr(pending, ".book") == cfg.book && vm.parseJsonUint(pending, ".chainId") == block.chainid) {
                    p.pendingRouter = _jsonAddr(pending, ".router");
                    try vm.parseJsonBytes32(pending, ".routerCodeHash") returns (bytes32 h) {
                        p.pendingRouterCodeHash = h;
                    } catch {}
                    p.pendingWeth = _jsonAddr(pending, ".weth");
                    (p.pendingUncross, p.pendingBrokerFactory, p.pendingFlipFactory) = _periphery(pending);
                }
            }
            p.deployer = _jsonAddr(json, ".accounts.deployer");
            try vm.parseJsonString(json, ".rpcUrl") returns (string memory u) {
                p.rpcUrl = u;
            } catch {}
            if (cfg.startGiven && cfg.startBlock < p.startBlock) p.startBlock = cfg.startBlock;
        } else {
            require(
                cfg.startGiven,
                string.concat(
                    "BOOK: no record of the book's deployment (",
                    bytes(cfg.prior).length == 0 ? "none given" : cfg.prior,
                    "): set START_BLOCK to a block at or before it"
                )
            );
            p.startBlock = cfg.startBlock;
        }
        require(p.startBlock <= head, "START_BLOCK after the chain head");
    }

    /// The record's OloFlashUncross and its two factories, each with the code hash it is recorded with.
    function _periphery(string memory json)
        internal
        pure
        returns (Recorded memory uncross, Recorded memory brokerFactory, Recorded memory flipFactory)
    {
        uncross = _recorded(json, ".uncross", ".uncrossCodeHash");
        brokerFactory = _recorded(json, ".ftm.brokerFactory", ".ftm.brokerFactoryCodeHash");
        flipFactory = _recorded(json, ".ftm.flipStrategyFactory", ".ftm.flipStrategyFactoryCodeHash");
    }

    /// An address member and its code hash member, each 0 when null or missing.
    function _recorded(string memory json, string memory key, string memory hashKey)
        internal
        pure
        returns (Recorded memory r)
    {
        r.addr = _jsonAddr(json, key);
        try vm.parseJsonBytes32(json, hashKey) returns (bytes32 h) {
            r.codeHash = h;
        } catch {}
    }

    /// An address member, address(0) when it is null or missing.
    function _jsonAddr(string memory json, string memory key) internal pure returns (address a) {
        try vm.parseJsonAddress(json, key) returns (address v) {
            a = v;
        } catch {}
    }

    // ----------------------------------------------------------------- inputs

    /// `{ "markets": [ ... ] }`: base, quote, feePpm and minQuote (a number or a decimal string) required; sigFigs (6)
    /// and positionsToWarm (0) optional.
    function marketsFromJson(string memory json) public view returns (MarketSpec[] memory out) {
        uint256 n;
        while (vm.keyExistsJson(json, string.concat(".markets[", vm.toString(n), "]"))) ++n;
        out = new MarketSpec[](n);
        for (uint256 i; i < n; ++i) {
            string memory k = string.concat(".markets[", vm.toString(i), "].");
            MarketSpec memory m = out[i];
            m.base = vm.parseJsonAddress(json, string.concat(k, "base"));
            m.quote = vm.parseJsonAddress(json, string.concat(k, "quote"));
            m.feePpm = vm.parseJsonUint(json, string.concat(k, "feePpm"));
            m.sigFigs = _uintOr(json, string.concat(k, "sigFigs"), PriceGrid.MAX_SIG_FIGS);
            m.minQuote = vm.parseJsonUint(json, string.concat(k, "minQuote"));
            m.positionsToWarm = _uintOr(json, string.concat(k, "positionsToWarm"), 0);
        }
    }

    /// `base,quote,feePpm,sigFigs,minQuote[,warm]` per market, markets separated by `;` (listMarketQuote's order;
    /// warm 0 when left out).
    function marketsFromList(string memory list) public pure returns (MarketSpec[] memory out) {
        string[] memory items = vm.split(list, ";");
        out = new MarketSpec[](items.length);
        for (uint256 i; i < items.length; ++i) {
            string[] memory f = vm.split(items[i], ",");
            require(f.length == 5 || f.length == 6, "MARKETS: base,quote,feePpm,sigFigs,minQuote[,warm]");
            MarketSpec memory m = out[i];
            m.base = vm.parseAddress(vm.trim(f[0]));
            m.quote = vm.parseAddress(vm.trim(f[1]));
            m.feePpm = vm.parseUint(vm.trim(f[2]));
            m.sigFigs = vm.parseUint(vm.trim(f[3]));
            m.minQuote = vm.parseUint(vm.trim(f[4]));
            if (f.length == 6) m.positionsToWarm = vm.parseUint(vm.trim(f[5]));
        }
    }

    function _uintOr(string memory json, string memory key, uint256 dflt) internal view returns (uint256) {
        return vm.keyExistsJson(json, key) ? vm.parseJsonUint(json, key) : dflt;
    }

    /// @notice Where a dry run writes for the record at `record`: `record` with ".json" replaced by ".dry-run.json"
    /// (".dry-run.json" appended when it has no ".json").
    function dryRunPath(string memory record) public pure returns (string memory) {
        return string.concat(_stem(record), ".dry-run.json");
    }

    /// @notice Where a live run writes for the record at `record`, its candidate: `record` with ".json" replaced by
    /// ".pending.json" (appended when it has no ".json"). `promote` checks it against the chain, then moves it to
    /// `record`.
    function pendingPath(string memory record) public pure returns (string memory) {
        return string.concat(_stem(record), ".pending.json");
    }

    /// @notice `path` without a trailing ".json" (the whole path when it has none).
    function _stem(string memory path) internal pure returns (string memory) {
        if (!Artifacts.endsWith(path, ".json")) return path;
        bytes memory b = bytes(path);
        bytes memory out = new bytes(b.length - 5);
        for (uint256 i; i < out.length; ++i) {
            out[i] = b[i];
        }
        return string(out);
    }
}
