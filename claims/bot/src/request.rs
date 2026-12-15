//! The BEX request body and its `X-Flashbots-Signature` header - the same wire the backrun
//! and liquidation recipes speak, with the claims compute in place of theirs:
//!
//! ```text
//! { "targetBlock": N + 1,
//!   "replacementUuid": uuid5(signer, shard name), "replacementSeqNumber": N + 1,
//!   "bex": {
//!     "compute": { "to": solver or code target, "calldata": solve(params),
//!                  "code": solver runtime code (code mode only) },
//!     "execute": { "to": executor, "selector": execute(ClaimPlan), "prefixArgs": "0x",
//!                  "appendComputeResult": true } } }
//! ```
//!
//! The builder `staticcall`s the compute on its block state. `solve` returns the `ClaimPlan`
//! itself, so `selector || return data` is exactly `execute(plan)`. The builder signs that
//! execute with its own key and keeps it only if the coinbase gains more than its gas.
use crate::abi::{IClaimsExecutor, IClaimsSolver, SolveParams};
use crate::config::BotConfig;
use crate::watchset::{SplitEntry, WatchSet};
use alloy::primitives::{keccak256, Address, Bytes, FixedBytes, B256, U256};
use alloy::signers::{local::PrivateKeySigner, SignerSync};
use alloy::sol_types::SolCall;
use serde::Serialize;
use uuid::Uuid;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BexRequest {
    pub target_block: u64,
    pub replacement_uuid: String,
    pub replacement_seq_number: u64,
    pub bex: Bex,
    /// `bex_simulate` only: a state override map (address -> `{code, balance, ...}`), a top-level
    /// sibling of the bundle fields.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub state_overrides: Option<serde_json::Value>,
}

#[derive(Debug, Clone, Serialize)]
pub struct Bex {
    pub compute: Compute,
    pub execute: Execute,
}

#[derive(Debug, Clone, Serialize)]
pub struct Compute {
    pub to: Address,
    pub calldata: Bytes,
    /// Runtime code the builder installs at `to` for the compute call (code mode).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code: Option<Bytes>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Execute {
    pub to: Address,
    pub selector: FixedBytes<4>,
    pub prefix_args: Bytes,
    pub append_compute_result: bool,
}

/// `execute(ClaimPlan)`'s selector. The builder puts it before the compute's return data.
pub fn execute_selector() -> [u8; 4] {
    IClaimsExecutor::executeCall::SELECTOR
}

/// The bot's tag: the signer address, left-padded to 32 bytes. The solver echoes it into the
/// plan and the executor emits it in `Claimed`. Self-declared, for stats only.
pub fn tag(signer: Address) -> B256 {
    signer.into_word()
}

/// `solve(params)` for one shard of the watch set.
pub fn solve_calldata(
    ws: &WatchSet,
    splits: &[SplitEntry],
    min_profit: U256,
    share: u16,
    recipient: Address,
    tag: B256,
) -> Bytes {
    IClaimsSolver::solveCall {
        params: SolveParams {
            splits: splits.iter().map(SplitEntry::claim_split).collect(),
            minProfitWei: min_profit,
            weiPerGas: ws.wei_per_gas,
            executeGas: ws.execute_gas,
            builderShareBps: U256::from(share),
            recipient,
            tag,
        },
    }
    .abi_encode()
    .into()
}

/// `uuid5(signer, shard name)`. With `seq = target_block`, each block's request replaces the
/// one before instead of piling up against the pending cap.
pub fn replacement_uuid(signer: Address, shard_name: &str) -> Uuid {
    Uuid::new_v5(
        &Uuid::NAMESPACE_OID,
        format!("{signer:#x}:{shard_name}").as_bytes(),
    )
}

/// Code mode: the compute target of one request, fresh per (signer, shard, block):
/// `address(keccak256(abi.encode("bex-claims", signer, shard_name, target_block)))`.
/// The builder drops a code request whose target has code, a nonce or a balance, so a fixed
/// target is killed by anyone sending it 1 wei.
pub fn code_target(signer: Address, shard_name: &str, target_block: u64) -> Address {
    use alloy::sol_types::SolValue;
    let enc = (
        "bex-claims".to_string(),
        signer,
        shard_name.to_string(),
        U256::from(target_block),
    )
        .abi_encode_params();
    Address::from_slice(&keccak256(enc)[12..])
}

/// One request for one shard, keyed (uuid, code target) by the shard index.
pub fn build_request(
    cfg: &BotConfig,
    ws: &WatchSet,
    shard_index: usize,
    splits: &[SplitEntry],
    target_block: u64,
    signer: Address,
    solver_code: Option<Bytes>,
) -> BexRequest {
    let recipient = cfg.payout_address.unwrap_or(signer);
    let shard_name = format!("claim-{shard_index}");
    let calldata = solve_calldata(
        ws,
        splits,
        cfg.min_profit_wei,
        cfg.builder_share_bps,
        recipient,
        tag(signer),
    );
    BexRequest {
        target_block,
        replacement_uuid: replacement_uuid(signer, &shard_name).to_string(),
        replacement_seq_number: target_block,
        state_overrides: None,
        bex: Bex {
            compute: Compute {
                to: match solver_code {
                    Some(_) => code_target(signer, &shard_name, target_block),
                    None => cfg.solver.expect("a solver address in non-code mode"),
                },
                calldata,
                code: solver_code,
            },
            execute: Execute {
                to: cfg.executor,
                selector: execute_selector().into(),
                prefix_args: Bytes::new(),
                append_compute_result: true,
            },
        },
    }
}

/// `<signer address>:<0x sig>`: EIP-191 `personal_sign` over the hex string of keccak256(body).
pub fn flashbots_signature(signer: &PrivateKeySigner, body: &[u8]) -> String {
    let digest = format!("{:#x}", keccak256(body));
    let sig = signer
        .sign_message_sync(digest.as_bytes())
        .expect("a local key signs any message");
    format!(
        "{}:{}",
        signer.address(),
        alloy::hex::encode_prefixed(sig.as_bytes())
    )
}
