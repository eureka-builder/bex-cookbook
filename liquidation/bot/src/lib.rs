//! The `bex-liquidation` library: the request flow in module order is `config` (bot.toml) and
//! `watchset` (watchset.toml) loaded, `head` yields new heads, `request` builds each request,
//! `sender` posts it, and `simulate`/`run`/`status` are the three commands.
pub mod abi;
pub mod config;
pub mod head;
pub mod request;
pub mod run;
pub mod sender;
pub mod simulate;
pub mod status;
pub mod watchset;

/// Reads a hex file (0x-prefixed or not) into bytes, for the runtime-code extraction artifacts
/// in contracts/out-runtime/.
pub fn load_hex(path: &str) -> Vec<u8> {
    let text = std::fs::read_to_string(path).unwrap_or_else(|e| panic!("read {path}: {e}"));
    let trimmed = text.trim().trim_start_matches("0x");
    alloy::hex::decode(trimmed).unwrap_or_else(|e| panic!("decode {path}: {e}"))
}
