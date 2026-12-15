//! `watchset.toml`: the splits the bot watches, and the gas model every request shares.
//!
//! The watch set is the operator's edge and the operator's responsibility, exactly like the
//! liquidation recipe's positions file: the recipe ships a small example, production means
//! curating your own. Discovery is a data problem - `SplitCreated` events, creation-tx
//! parameter decode, fee>0 filtering - and `watchset/generate.py` does the mechanical part
//! against a bounty-scan database. What the bot needs here is the list itself plus the two
//! numbers the solver's cost floor is built from.
//!
//! Params are not advisory: SplitMain hashes (accounts, percentAllocations, distributorFee)
//! against the split's stored hash on every distribute, so an entry whose params drifted
//! reverts inside the builder's simulation - cheap, but wasted. `accounts` must be strictly
//! ascending; that is the only order SplitMain accepts, and the solver re-emits sorted order
//! regardless, so an unsorted row here is dropped by the solver rather than sent to die.
use alloy::primitives::Address;
use anyhow::{Context, Result};
use serde::Deserialize;
use std::path::Path;

#[derive(Clone, Debug, Deserialize)]
pub struct SplitEntry {
    /// The split address (the counterfactual clone SplitMain knows by hash).
    pub split: Address,
    /// Recipients with ownership in the split, strictly ascending by address.
    pub accounts: Vec<Address>,
    /// Ownership per account in PERCENTAGE_SCALE units (1e6 = 100%), paired with `accounts`.
    pub percent_allocations: Vec<u32>,
    /// The distributor bounty, same units: fee share of the distributed amount.
    pub distributor_fee: u32,
}

#[derive(Clone, Debug, Deserialize)]
pub struct WatchSet {
    /// Modelled execute gas for one distribute+withdraw+payout, operator-measured.
    #[serde(with = "serde_u256")]
    pub execute_gas: alloy::primitives::U256,
    /// Modelled gas price for the cost floor, wei per gas unit.
    #[serde(with = "serde_u256")]
    pub wei_per_gas: alloy::primitives::U256,
    /// The splits, any order: the solver prices every entry and names the best bounty.
    /// Bounded by the solver's own MAX_ENTRIES per request; shard with batch_size.
    pub splits: Vec<SplitEntry>,
}

impl SplitEntry {
    /// The sol! type the request encodes, field for field.
    pub fn claim_split(&self) -> crate::abi::ClaimSplit {
        crate::abi::ClaimSplit {
            split: self.split,
            accounts: self.accounts.clone(),
            percentAllocations: self.percent_allocations.clone(),
            distributorFee: self.distributor_fee,
        }
    }
}

pub fn load_watchset(path: &Path) -> Result<WatchSet> {
    let text = std::fs::read_to_string(path).with_context(|| format!("read {}", path.display()))?;
    let ws: WatchSet =
        toml::from_str(&text).with_context(|| format!("parse {}", path.display()))?;
    if ws.splits.is_empty() {
        anyhow::bail!("{}: splits is empty", path.display());
    }
    if ws.splits.len() > 4096 {
        anyhow::bail!(
            "{}: {} splits is beyond a sane watch set",
            path.display(),
            ws.splits.len()
        );
    }
    for (i, s) in ws.splits.iter().enumerate() {
        if s.accounts.len() != s.percent_allocations.len() {
            anyhow::bail!(
                "{}: splits[{i}] accounts and percent_allocations differ in length",
                path.display()
            );
        }
    }
    Ok(ws)
}

/// Shard the watch set into batches of `size`, preserving order.
pub fn shards(splits: &[SplitEntry], size: usize) -> Vec<Vec<SplitEntry>> {
    splits.chunks(size).map(|c| c.to_vec()).collect()
}

mod serde_u256 {
    use alloy::primitives::U256;
    use serde::{Deserialize, Deserializer};

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<U256, D::Error> {
        let v = toml::Value::deserialize(d)?;
        let s = match v {
            toml::Value::String(s) => s,
            toml::Value::Integer(i) => i.to_string(),
            _ => {
                return Err(serde::de::Error::custom(
                    "gas model fields must be decimal strings",
                ))
            }
        };
        s.parse().map_err(serde::de::Error::custom)
    }
}
