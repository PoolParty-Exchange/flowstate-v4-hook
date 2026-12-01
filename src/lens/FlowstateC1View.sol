// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Currency, CurrencyLibrary} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {TransientStateLibrary} from "@uniswap/v4-core/src/libraries/TransientStateLibrary.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FlowstateC1Hook} from "../FlowstateC1Hook.sol";

/// @notice The rate the settlement prices a hook buy at. The listing settlement calls this same
///         market function when the hook asks (C1ListingSettlementV2._price, hookPricing = true).
interface IFlowstateHookRate {
    function previewHookRate(address pool, address asset) external view returns (bool ok, uint256 rate);
}

/// @title FlowstateC1View
/// @notice Read-only answers about the FlowState C1 hook's pools, for routers that price the hook
///         off chain (Tycho's FlowState client first). Amounts come from simulating the hook's own
///         exact-input buy through the PoolManager, so they follow the hook's walk, listing checks,
///         gas use and limits instead of a copy of them.
/// @dev    No owner, no storage, no funds. The answering functions are not `view` because each
///         simulation runs inside `PoolManager.unlock` and always reverts; call them with `eth_call`
///         only. Buy direction and exact input only: the hook refuses sells.
///
///         GAS. `simGas` is the gas handed to `PoolManager.unlock` for each simulated buy, and it is
///         required. The hook stops early when gas runs short, so an answer holds only for a real
///         call whose `unlock` gets at least `simGas`. Inside the simulation the swap is given less
///         than the callback holds: POST_SWAP_RESERVE for a router's own settle and take, plus
///         FRAME_RESERVE_64THS/64 of the gas for the extra call frames a router puts between its
///         callback and PoolManager.swap (each keeps 1/64 back; Tycho's V4 path has three). A
///         router deeper than that, or with more post-swap work, must pass a smaller simGas.
///         The eth_call must carry enough gas for every simulation it runs (up to 12 per pool in
///         `answer`: one probe, three confirm sizes, up to BISECT_STEPS halvings; one per size in
///         `quote`; each needing simGas x 64/63 + 50k available), plus PEEK_GAS and up to RATE_GAS
///         per pool for the view's own reads. When a simulation cannot get simGas, `answer` and
///         `quote` revert (OuterGasTooLow) rather than answer for less; `answerAll` marks that pool
///         REASON_ANSWER_FAILED and carries on. simGas above MAX_SIM_GAS is refused.
///         Every simulation runs in a frame that reverts, and every read the view makes for itself
///         runs in a reverting frame too, so nothing is pre-warmed: each simulation starts as cold
///         as a fresh transaction's first touch of the hook, market and listing contracts.
///
///         WHAT IT CANNOT SEE. Another buy in the same block taking the same stock; a listing that
///         expires, or whose seller moves tokens or loses the Permit2 permission, between the read
///         and the fill; a router mapped to a partner fee code (the view itself resolves to the
///         house code); the extra gas of a pool's first fill when its beacon is not yet lit (the
///         beacon is skipped, never blocks, when gas is short); state a router changes earlier in
///         its own transaction. Figures for a hostile token are untrusted: a token controls its
///         own transfers and revert data, so it can make any simulation look as it likes.
contract FlowstateC1View is IUnlockCallback {
    using CurrencyLibrary for Currency;
    using PoolIdLibrary for PoolKey;

    /// @notice `reason` values. 1 to 7 are the hook's own stop codes (FlowstateC1Hook STOP_*):
    ///         1 gas, 2 price read, 3 pool leg, 4 listing leg, 5 stock, 6 closed, 7 attempt cap.
    ///         2 means a price read OR a pool read (queue or maxBuy) failed. A read or leg that runs
    ///         out of gas also shows as 2 or 4: with a small simGas, try more.
    uint8 public constant REASON_NONE = 0;
    uint8 public constant REASON_OTHER_REVERT = 100; // see `otherSelector`
    uint8 public constant REASON_NO_RESERVES = 101; // the PoolManager holds none of the quote asset
    uint8 public constant REASON_UNEXPECTED = 102; // a simulation returned instead of reverting
    uint8 public constant REASON_UNCONFIRMED = 103; // the probe reported stock but no buy confirmed it
    uint8 public constant REASON_ANSWER_FAILED = 104; // answerAll only: this pool's answer reverted (see otherSelector)
    uint8 public constant REASON_PEEK_FAILED = 105; // the pair or the PoolManager's reserves could not be read
    /// @notice probeStop / gateWhy value when no probe or read ran.
    uint8 public constant NOT_RUN = 255;

    /// @notice Gas held back inside the simulation for a router's settle and take after the swap
    ///         (sized above an estimate of about 88k for a Universal Router buy paid through Permit2:
    ///         a trace figure plus a separately measured Permit2 settle).
    uint256 public constant POST_SWAP_RESERVE = 100_000;
    /// @notice Share of the callback's gas, in 64ths, held back for a router's extra call frames.
    uint256 public constant FRAME_RESERVE_64THS = 4;
    /// @notice The most revert data copied back from a simulation (a genuine one is under 400 bytes).
    uint256 public constant MAX_REVERT_BYTES = 1_024;
    /// @notice The confirming buy is sized at this share of the probe's implied ceiling.
    uint16 public constant CONFIRM_BPS = 9_950;
    /// @notice Halvings tried after the three fixed confirm sizes all fail.
    uint256 public constant BISECT_STEPS = 8;
    /// @notice The largest simGas accepted (beyond any block's gas).
    uint256 public constant MAX_SIM_GAS = 50_000_000;
    /// @notice Gas given to the view's own reads, so one slow pool cannot starve the next.
    uint256 public constant PEEK_GAS = 300_000;
    uint256 public constant RATE_GAS = 3_000_000;

    /// @dev `maxAmountIn` is an input CONFIRMED to fill in full, not the largest possible one. Every
    ///      input is also capped at what the PoolManager holds of the quote currency (the hook takes
    ///      the whole input from it first); that is a ceiling of the method, not a stock limit.
    struct PoolAnswer {
        PoolKey key;
        address marketPool; // two keys can share one market pool: take one figure per pool, never a sum
        address marketAsset; // the asset the market is called with (the wrapped asset for a native pair)
        address quoteCurrency; // the V4 currency a buy pays in (address(0) = native ETH)
        bool active; // a confirmed exact-input buy fills now
        uint8 reason; // 0 when active; otherwise why not (a stop code 1-7 or REASON_*)
        uint8 probeStop; // why the large probe stopped (0 = it filled in full; NOT_RUN = no probe ran)
        bool beaconLit; // false: the pool's first fill also lights its beacon (up to ~330k more gas,
        // which the simulation may not have spent); give such a pool more gas than simGas. Only
        // meaningful when the pair was read (reason not 104 or 105)
        bytes4 otherSelector; // the decoded error when reason is REASON_OTHER_REVERT or REASON_ANSWER_FAILED
        uint256 maxAmountIn; // an exact input confirmed to fill in full (0 when inactive)
        uint256 swapGasAtMax; // gas that confirmed buy USED, cold; not a gas limit (see quote())
        uint256 available; // tokens that confirmed buy takes; a lower bound on what one buy can take
        uint256 probeCeiling; // tokens the probe reached before it stopped (unconfirmed upper figure)
        bool availableIsFloor; // the probe itself filled in full at PoolManager reserves
        bool rateOk;
        uint256 rate; // quote units per 1e18 tokens, before the hook's spread (the market's hook rate)
        uint8 gateWhy; // the settlement's gate code as a plain caller (see rateAndRevert); 255 = the price call
        // failed (for example short of gas) or the whole read failed; trust it only with rateOk
        uint16 baseSpreadBps;
    }

    struct Peek {
        address marketPool;
        bool quoteIsCurrency0;
        uint16 baseSpreadBps;
        address marketAsset;
        uint256 reserves;
        bool beaconLit;
    }

    error NotPoolManager();
    error WrongHook(address hooks);
    error SimGasRequired();
    error SimGasTooHigh(uint256 simGas);
    error Simulated(uint256 tokensOut, uint256 swapGas);
    error Peeked(Peek p);
    error Rated(bool ok, uint256 rate, uint8 gateWhy);
    error HookNotSettled(int256 delta0, int256 delta1);
    error OuterGasTooLow(uint256 simGas, uint256 gasLeft);

    IPoolManager public immutable poolManager;
    FlowstateC1Hook public immutable hook;
    IFlowstateHookRate public immutable market;

    constructor(FlowstateC1Hook hook_) {
        hook = hook_;
        poolManager = hook_.poolManager();
        market = IFlowstateHookRate(address(hook_.market()));
    }

    // ---------------------------------------------------------------- answers

    /// @notice One answer per key. A pool whose answer reverts (wrong hook, outer gas too low, ...)
    ///         comes back with reason REASON_ANSWER_FAILED and the error's selector; the rest stand.
    function answerAll(PoolKey[] calldata keys, uint256 simGas) external returns (PoolAnswer[] memory out) {
        out = new PoolAnswer[](keys.length);
        for (uint256 i; i < keys.length; i++) {
            try this.answer(keys[i], simGas) returns (PoolAnswer memory a) {
                out[i] = a;
            } catch (bytes memory err) {
                out[i].key = keys[i];
                out[i].reason = REASON_ANSWER_FAILED;
                out[i].probeStop = NOT_RUN;
                out[i].gateWhy = NOT_RUN;
                out[i].otherSelector = _selector(err);
            }
        }
    }

    function answer(PoolKey calldata key, uint256 simGas) public returns (PoolAnswer memory a) {
        _checkArgs(key, simGas);
        a.key = key;
        a.probeStop = NOT_RUN;
        a.gateWhy = NOT_RUN;

        (bool peeked, Peek memory p) = _peek(key);
        if (!peeked) {
            a.reason = REASON_PEEK_FAILED;
            return a;
        }
        a.marketPool = p.marketPool;
        a.marketAsset = p.marketAsset;
        a.baseSpreadBps = p.baseSpreadBps;
        a.beaconLit = p.beaconLit;
        a.quoteCurrency = Currency.unwrap(p.quoteIsCurrency0 ? key.currency0 : key.currency1);

        if (p.reserves == 0) {
            a.reason = REASON_NO_RESERVES;
        } else {
            // The probe: the largest input the hook accepts (it takes the whole input from the
            // PoolManager first, FlowstateC1Hook._takeChecked). It reports how far one buy walks.
            (uint8 reason, uint256 filled, uint256 wanted, bytes4 sel) =
                _simulate(key, p.quoteIsCurrency0, p.reserves, simGas);
            a.probeStop = reason;
            a.reason = reason;
            a.otherSelector = sel;
            if (reason == REASON_NONE) {
                a.maxAmountIn = p.reserves;
                a.available = filled;
                a.swapGasAtMax = wanted; // on a full fill _simulate's third value is the measured gas, not `wanted`
                a.probeCeiling = filled;
                a.availableIsFloor = true;
            } else if (reason <= 7 && filled != 0) {
                a.probeCeiling = filled;
                _confirm(a, key, p, filled, wanted, simGas);
                if (a.available == 0) a.reason = REASON_UNCONFIRMED;
            }
        }
        a.active = a.available != 0;
        if (a.active) a.reason = REASON_NONE;

        // Reads for the caller's own pricing, after the simulations and in a reverting frame.
        if (p.marketPool != address(0)) (a.rateOk, a.rate, a.gateWhy) = _rate(key, p);
    }

    /// @dev Finds an exact input the simulation fills in full. A pool leg pays the pool's own price and
    ///      a listing leg can settle under its cap, so one buy can take more tokens than the probe's
    ///      `wanted` (budget / hook rate) implies: the implied input is only a first guess. Three
    ///      fixed sizes under it, then halving between 0 and the smallest failed size. Only a buy the
    ///      simulation completes counts, so a forged or misleading shortfall reports nothing.
    function _confirm(PoolAnswer memory a, PoolKey calldata key, Peek memory p, uint256 filled, uint256 wanted, uint256 simGas)
        internal
    {
        uint256 ceilingIn = (wanted == 0 || filled >= wanted) ? p.reserves : Math.mulDiv(p.reserves, filled, wanted);
        uint16[3] memory steps = [CONFIRM_BPS, 9_800, 9_000];
        uint256 failedAt = ceilingIn;
        for (uint256 i; i < 3; i++) {
            uint256 confirmIn = Math.mulDiv(ceilingIn, steps[i], 10_000);
            if (confirmIn == 0) return;
            (uint8 r, uint256 got, uint256 gasUsed,) = _simulate(key, p.quoteIsCurrency0, confirmIn, simGas);
            if (r == REASON_NONE && got != 0) {
                a.maxAmountIn = confirmIn;
                a.available = got;
                a.swapGasAtMax = gasUsed;
                return;
            }
            failedAt = confirmIn;
        }
        uint256 lo;
        uint256 hi = failedAt;
        for (uint256 j; j < BISECT_STEPS && hi - lo > 1; j++) {
            uint256 mid = lo + (hi - lo) / 2;
            (uint8 r, uint256 got, uint256 gasUsed,) = _simulate(key, p.quoteIsCurrency0, mid, simGas);
            if (r == REASON_NONE && got != 0) {
                lo = mid;
                a.maxAmountIn = mid;
                a.available = got;
                a.swapGasAtMax = gasUsed;
            } else {
                hi = mid;
            }
        }
    }

    function _checkArgs(PoolKey calldata key, uint256 simGas) internal view {
        if (address(key.hooks) != address(hook)) revert WrongHook(address(key.hooks));
        if (simGas == 0) revert SimGasRequired();
        if (simGas > MAX_SIM_GAS) revert SimGasTooHigh(simGas);
    }

    /// @notice Exact tokens out for each exact-input size, or why that size would not fill.
    ///         tokensOut is 0 whenever reasons[i] != 0 (an exact-input buy fills in full or reverts).
    ///         swapGas[i] is the gas the simulated fill USED, measured from just before
    ///         PoolManager.swap to just after taking the output, cold (nothing pre-warmed): the hook's
    ///         whole walk, the listing and pool legs, the jar fee, the output transfer to a fresh
    ///         address, and this view's own check that the hook settled (about 3k a router does not
    ///         spend). It leaves out the router's own work (its call frames, settling the input,
    ///         unlock and the transaction base cost). 0 when reasons[i] != 0.
    ///         IT IS NOT A GAS LIMIT. The hook keeps gas in reserve at every step and stops early when
    ///         short, so a call must be GIVEN more than it uses: measured 8.6% to 11.3% more at unlock
    ///         for one to three listings with a two-frame router, plus 1/64 per extra router frame.
    ///         The safe limit is simGas itself: an answer at simGas holds for a call whose
    ///         PoolManager.unlock gets simGas. Use swapGas to rank routes, simGas to set the limit.
    ///         A real fill can cost MORE than swapGas when the pool's beacon is unlit and the real call
    ///         has gas to light it (up to ~330k, measured +149k), or when the router is mapped to a
    ///         partner fee code; LESS when the buyer already holds the token or the route warmed the
    ///         same contracts earlier.
    ///         Reasons: 0, the hook's stop codes 1-7, 100 (other revert), 101 (size above what the
    ///         PoolManager holds of the quote currency), 102, 105. No beacon signal: use answer().
    function quote(PoolKey calldata key, uint256[] calldata amountsIn, uint256 simGas)
        external
        returns (uint256[] memory tokensOut, uint8[] memory reasons, bytes4[] memory otherSelectors, uint256[] memory swapGas)
    {
        _checkArgs(key, simGas);
        (bool peeked, Peek memory p) = _peek(key);
        bool quoteIsCurrency0 = p.quoteIsCurrency0;
        uint256 n = amountsIn.length;
        tokensOut = new uint256[](n);
        reasons = new uint8[](n);
        otherSelectors = new bytes4[](n);
        swapGas = new uint256[](n);
        for (uint256 i; i < n; i++) {
            if (!peeked) {
                reasons[i] = REASON_PEEK_FAILED;
                continue;
            }
            (uint8 reason, uint256 got, uint256 gasUsed, bytes4 sel) = _simulate(key, quoteIsCurrency0, amountsIn[i], simGas);
            reasons[i] = reason;
            otherSelectors[i] = sel;
            if (reason == REASON_NONE) {
                tokensOut[i] = got;
                swapGas[i] = gasUsed;
            }
        }
    }

    /// @notice The hook's total spread for a trade of `quoteNotional` (base plus size rung).
    ///         Reverts when the pair is not ready, as the hook's own function does.
    function spreadBpsFor(PoolKey calldata key, uint256 quoteNotional) external view returns (uint256) {
        (, bool quoteIsCurrency0,,,) = hook.pairs(keccak256(abi.encode(key.currency0, key.currency1)));
        (Currency q, Currency t) = quoteIsCurrency0 ? (key.currency0, key.currency1) : (key.currency1, key.currency0);
        return hook.spreadBpsFor(q, t, quoteNotional);
    }

    /// @notice The hook's size rungs for a market asset (the wrapped asset for a native pair).
    function sizeRungs(Currency marketAsset) external view returns (FlowstateC1Hook.SpreadRung[] memory) {
        return hook.sizeRungs(marketAsset);
    }

    // ------------------------------------------------------- reverting reads

    /// @dev Reads the pair and the PoolManager's reserves in a frame that reverts, so the storage
    ///      it touches is not left warm for the simulation that follows.
    function _peek(PoolKey calldata key) internal returns (bool ok, Peek memory p) {
        try this.peekAndRevert{gas: PEEK_GAS}(key) {} catch (bytes memory err) {
            if (_selector(err) == Peeked.selector && err.length == 4 + 6 * 32) {
                p = abi.decode(_args(err), (Peek));
                ok = true;
            }
        }
    }

    /// @notice Always reverts with `Peeked`. Used by the view on itself; harmless to anyone else.
    function peekAndRevert(PoolKey calldata key) external view {
        (address marketPool, bool quoteIsCurrency0,, uint16 baseSpreadBps, address marketAsset) =
            hook.pairs(keccak256(abi.encode(key.currency0, key.currency1)));
        Currency payIn = quoteIsCurrency0 ? key.currency0 : key.currency1;
        // the beacon flag is read here, in a reverting frame, so the hook account is not left warm
        revert Peeked(
            Peek(marketPool, quoteIsCurrency0, baseSpreadBps, marketAsset, payIn.balanceOf(address(poolManager)), hook.beaconSeeded(key.toId()))
        );
    }

    function _rate(PoolKey calldata key, Peek memory p) internal returns (bool ok, uint256 rate, uint8 why) {
        why = type(uint8).max; // unless the read below answers
        try this.rateAndRevert{gas: RATE_GAS}(key, p.marketPool, p.marketAsset, p.quoteIsCurrency0) {} catch (bytes memory err) {
            if (_selector(err) == Rated.selector && err.length == 4 + 3 * 32) {
                (ok, rate, why) = abi.decode(_args(err), (bool, uint256, uint8));
            }
        }
    }

    /// @notice Always reverts with `Rated`. `gateWhy` is the settlement's own code read as a plain
    ///         caller: 1 no pool, 2 market paused, 3 asset not approved, 4 lane closed or pool paused,
    ///         5 rate unusable (for a plain caller; the hook's rate is `rate`). 0 = gates open.
    function rateAndRevert(PoolKey calldata key, address marketPool, address marketAsset, bool quoteIsCurrency0)
        external
        view
    {
        bool ok;
        uint256 rate;
        uint8 why = type(uint8).max;
        try market.previewHookRate(marketPool, marketAsset) returns (bool o, uint256 r) {
            ok = o && r != 0;
            rate = ok ? r : 0;
        } catch {}
        address token = Currency.unwrap(quoteIsCurrency0 ? key.currency1 : key.currency0);
        try hook.listingSettlement().price(token, marketAsset) returns (uint8 w, uint256) {
            why = w;
        } catch {}
        revert Rated(ok, rate, why);
    }

    // ------------------------------------------------------------- simulation

    /// @dev One exact-input buy inside PoolManager.unlock, read back from the revert.
    ///      (0, tokensOut, swapGas, 0) on a full fill; (stop 1-7, filled, wanted, 0) on the hook's
    ///      ExactInputShortfall; (REASON_OTHER_REVERT, 0, 0, selector) on anything else.
    function _simulate(PoolKey calldata key, bool zeroForOne, uint256 amountIn, uint256 simGas)
        internal
        returns (uint8 reason, uint256 a, uint256 b, bytes4 sel)
    {
        // the call below gets min(simGas, 63/64 of what is left): refuse rather than answer for less
        if (gasleft() < simGas + simGas / 63 + 50_000) revert OuterGasTooLow(simGas, gasleft());
        bytes memory data = abi.encodeCall(IPoolManager.unlock, (abi.encode(key, zeroForOne, amountIn)));
        address pm = address(poolManager);
        uint256 cap = MAX_REVERT_BYTES;
        bool ok;
        bytes memory err;
        assembly ("memory-safe") {
            ok := call(simGas, pm, 0, add(data, 32), mload(data), 0, 0)
            let n := returndatasize()
            if gt(n, cap) { n := cap }
            err := mload(0x40)
            mstore(err, n)
            returndatacopy(add(err, 32), 0, n)
            mstore(0x40, add(add(err, 32), and(add(n, 31), not(31))))
        }
        if (ok) return (REASON_UNEXPECTED, 0, 0, bytes4(0));
        return _decode(err);
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (PoolKey memory key, bool zeroForOne, uint256 amountIn) = abi.decode(data, (PoolKey, bool, uint256));
        uint256 g = gasleft();
        // hold back what a router needs: its extra call frames before the swap, and its settle and
        // take after it
        uint256 reserve = POST_SWAP_RESERVE + g * FRAME_RESERVE_64THS / 64;
        uint256 swapGas = g > reserve ? g - reserve : 0;
        uint256 gasStart = gasleft();
        BalanceDelta delta = poolManager.swap{gas: swapGas}(
            key,
            SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            }),
            ""
        );
        // the hook must leave its own books square, as PoolManager's end-of-unlock check demands
        int256 h0 = TransientStateLibrary.currencyDelta(poolManager, address(hook), key.currency0);
        int256 h1 = TransientStateLibrary.currencyDelta(poolManager, address(hook), key.currency1);
        if (h0 != 0 || h1 != 0) revert HookNotSettled(h0, h1);
        int128 out = zeroForOne ? delta.amount1() : delta.amount0();
        uint256 tokens = out > 0 ? uint256(uint128(out)) : 0;
        // take the output as a router would, so a token that refuses to leave the PoolManager shows here;
        // to a fresh address per call, so nobody can make the figure read low by pre-funding a fixed one
        if (tokens != 0) {
            address sink = address(uint160(uint256(keccak256(abi.encode(key, amountIn, block.number, gasStart)))));
            poolManager.take(zeroForOne ? key.currency1 : key.currency0, sink, tokens);
        }
        revert Simulated(tokens, gasStart - gasleft());
    }

    /// @dev Only an unwrapped `Simulated` raised by this contract's callback counts as a fill. A hook
    ///      shortfall counts only with a stop code from 1 to 7. Anything else, including malformed
    ///      data, is REASON_OTHER_REVERT. Never reverts.
    function _decode(bytes memory err) internal view returns (uint8 reason, uint256 a, uint256 b, bytes4 sel) {
        sel = _selector(err);
        if (sel == Simulated.selector && err.length == 68) {
            (uint256 tokens, uint256 gasUsed) = abi.decode(_args(err), (uint256, uint256));
            return (REASON_NONE, tokens, gasUsed, bytes4(0));
        }
        if (sel == CustomRevert.WrappedError.selector) {
            try this.unwrap(err) returns (address target, bytes4 fn, bytes memory inner) {
                // only the hook's own beforeSwap revert can carry a stop code; v4-core also wraps token
                // transfer failures, whose revert data the token controls
                if (target != address(hook) || fn != IHooks.beforeSwap.selector) return (REASON_OTHER_REVERT, 0, 0, sel);
                err = inner;
                sel = _selector(err);
            } catch {
                return (REASON_OTHER_REVERT, 0, 0, sel);
            }
        } else if (sel == FlowstateC1Hook.ExactInputShortfall.selector) {
            return (REASON_OTHER_REVERT, 0, 0, sel); // an unwrapped shortfall did not come from the hook call
        }
        if (sel == FlowstateC1Hook.ManagerReservesExceeded.selector) return (REASON_NO_RESERVES, 0, 0, bytes4(0));
        if (sel == FlowstateC1Hook.ExactInputShortfall.selector && err.length == 4 + 3 * 32) {
            (uint256 filled, uint256 wanted, uint256 stop) = abi.decode(_args(err), (uint256, uint256, uint256));
            if (stop >= 1 && stop <= 7) return (uint8(stop), filled, wanted, bytes4(0));
        }
        return (REASON_OTHER_REVERT, 0, 0, sel);
    }

    /// @notice Decodes a v4-core WrappedError and returns its inner revert data.
    function unwrap(bytes memory err) external pure returns (address target, bytes4 fn, bytes memory inner) {
        (target, fn, inner,) = abi.decode(_args(err), (address, bytes4, bytes, bytes));
    }

    function _selector(bytes memory b) private pure returns (bytes4 s) {
        if (b.length < 4) return bytes4(0);
        assembly ("memory-safe") {
            s := mload(add(b, 32))
        }
    }

    /// @dev The bytes after a 4-byte selector, without copying: re-points at b + 4 and writes the
    ///      shorter length there. `b` must not be used afterwards.
    function _args(bytes memory b) private pure returns (bytes memory out) {
        if (b.length < 4) return out;
        assembly ("memory-safe") {
            out := add(b, 4)
            mstore(out, sub(mload(b), 4))
        }
    }
}
