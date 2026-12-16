// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";

/// The shipping artifacts (script/build.sh) that DeployOlo, the devnet and the tests deploy with `vm.deployCode`: the
/// book and its extension from the core's own build (CORE_OUT), the sentinel from the core's sentinel build
/// (SENTINEL_ART), the router, OloFlashUncross and the Broker's and FlipStrategy's factories from this repo's
/// (ROUTER_ART, UNCROSS_ART, BROKER_FACTORY_ART, FLIP_FACTORY_ART).
library Artifacts {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    /// The core (limitorder-org/v1-core at the submodule's commit): its sources' paths in an artifact's metadata
    /// are relative to it.
    string internal constant CORE = "lib/v1-core";
    /// The core's shipping build: OloBook.sol/OloBook.json, OloBookExt.sol/OloBookExt.json.
    string internal constant CORE_OUT = "lib/v1-core/out-hirun";
    /// The core's sentinel build (its `sentinel` profile): OloSentinel, the book's owner once a deployment hands the
    /// book to it.
    string internal constant SENTINEL_ART = "lib/v1-core/out-sentinel/OloSentinel.sol/OloSentinel.json";
    /// The router's shipping build (this repo's src/): its sources' paths are relative to this repo.
    string internal constant ROUTER_ART = "out-hirun/OloRouter.sol/OloRouter.json";
    /// OloFlashUncross's shipping build (its own hirun compilation, this repo's src/).
    string internal constant UNCROSS_ART = "out-hirun/OloFlashUncross.sol/OloFlashUncross.json";
    /// The Broker's and FlipStrategy's factories, their shipping build (the broker profile, this repo's src/).
    string internal constant BROKER_FACTORY_ART = "out-broker/BrokerFactory.sol/BrokerFactory.json";
    string internal constant FLIP_FACTORY_ART = "out-broker/FlipStrategyFactory.sol/FlipStrategyFactory.json";
    /// What builds both.
    string internal constant BUILD = "script/build.sh";

    /// Reverts unless every source the artifact at `path` was compiled from still has the keccak256 its metadata
    /// recorded: neither a deployment nor a test may run the build from before an edit. `root` is the project the
    /// artifact was built in ("" for this one, CORE for the book's and the sentinel's), the sources' paths are
    /// relative to it, and they are read under foundry.toml's `./src`, `./lib/v1-core/src` and
    /// `./lib/v1-core/sentinel` permissions.
    function requireFresh(string memory path, string memory root) internal view {
        string memory json = vm.readFile(path);
        string[] memory files = vm.parseJsonKeys(json, ".metadata.sources");
        for (uint256 i; i < files.length; ++i) {
            bytes32 built = vm.parseJsonBytes32(json, string.concat(".metadata.sources['", files[i], "'].keccak256"));
            string memory file = bytes(root).length == 0 ? files[i] : string.concat(root, "/", files[i]);
            require(
                keccak256(bytes(vm.readFile(file))) == built,
                string.concat(path, " is stale (", file, " changed): run `", BUILD, "`")
            );
        }
    }

    /// The book and its extension in `dir` (CORE_OUT, or a copy of it): both exist, and are fresh against the
    /// core's sources.
    function requireBook(string memory dir) internal view returns (string memory bookArt, string memory extArt) {
        bookArt = string.concat(dir, "/OloBook.sol/OloBook.json");
        extArt = string.concat(dir, "/OloBookExt.sol/OloBookExt.json");
        require(
            vm.exists(bookArt) && vm.exists(extArt),
            string.concat("OloBook artifacts missing in ", dir, "/: run `", BUILD, "` first")
        );
        requireFresh(bookArt, CORE);
        requireFresh(extArt, CORE);
    }

    /// The sentinel's artifact at `path` (SENTINEL_ART, or a copy of it): it exists, and is fresh against the core's
    /// sources its metadata names (sentinel/IOloSentinel.sol, sentinel/OloSentinel.sol and the two interfaces it
    /// imports, src/interfaces/IOloBookExt.sol and IOwned2Step.sol: a change to either changes its bytecode).
    function requireSentinel(string memory path) internal view {
        require(vm.exists(path), string.concat("OloSentinel artifact ", path, " missing: run `", BUILD, "` first"));
        requireFresh(path, CORE);
    }

    /// Reverts unless `path` is a `.json` artifact that exists and is fresh against this repo's sources
    /// (requireFresh): the router DeployOlo and the devnet deploy. A `File.sol:Name` is refused: `vm.deployCode`
    /// would take it from the running script's own build (the default profile's), not the shipping bytecode (README's
    /// hashes).
    function requireRouter(string memory path) internal view {
        require(
            endsWith(path, ".json"),
            string.concat(
                "router artifact ",
                path,
                ": a .json artifact of the shipping build (out-hirun/), not this run's own build"
            )
        );
        require(vm.exists(path), string.concat("router artifact ", path, " missing: run `", BUILD, "` first"));
        requireFresh(path, "");
    }

    /// The Broker's and FlipStrategy's factories (BROKER_FACTORY_ART, FLIP_FACTORY_ART), which the devnet and DeployOlo
    /// with FACTORIES deploy:
    /// both exist, and are fresh against this repo's sources (requireFresh).
    function requireFactories() internal view {
        require(
            vm.exists(BROKER_FACTORY_ART) && vm.exists(FLIP_FACTORY_ART),
            string.concat("Broker and FlipStrategy factory artifacts missing in out-broker/: run `", BUILD, "` first")
        );
        requireFresh(BROKER_FACTORY_ART, "");
        requireFresh(FLIP_FACTORY_ART, "");
    }

    /// @return Whether `path` ends with `suffix` (an artifact's ".json", a record's)
    function endsWith(string memory path, string memory suffix) internal pure returns (bool) {
        bytes memory s = bytes(path);
        bytes memory t = bytes(suffix);
        if (s.length < t.length) return false;
        for (uint256 i; i < t.length; ++i) {
            if (s[s.length - t.length + i] != t[i]) return false;
        }
        return true;
    }
}
