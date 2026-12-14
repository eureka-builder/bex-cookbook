//! Simulate classification: what the builder's answers mean for the operator.
use bex_liquidation::simulate::*;

#[test]
fn test_no_profit_decodes() {
    // 0xe39aafee is NoProfit(); a quiet market must read as a correct refusal, not an error
    assert!(explain_revert("0xe39aafee00ff").contains("NoProfit()"));
    assert!(explain_revert("0x011e88af00ff").contains("RepayImpossible()"));
    assert!(explain_revert("0xdeadbeef00ff").contains("unknown"));
}

#[test]
fn test_selector_is_execute_plan() {
    use alloy::primitives::keccak256;
    let sig_text: &[u8] = b"execute((address,address,bool,uint256,uint160,(address,uint256)[],uint256,uint256,address,bytes32))";
    let expect: [u8; 4] = keccak256(sig_text)[..4].try_into().unwrap();
    assert_eq!(selector(), expect);
}
