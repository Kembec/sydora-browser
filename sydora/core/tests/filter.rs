use sydora_core::filter::Filter;

#[test]
fn every_word_must_be_there_in_any_order_and_case() {
    let filter = Filter::new("  Pull  SHARED ");
    assert!(filter.matches("shared-workflows · Pull request 12 https://github.example/pull/12"));
    assert!(!filter.matches("shared-workflows https://github.example"));
}

#[test]
fn letters_beyond_ascii_have_two_cases_too() {
    assert!(Filter::new("ÑANDÚ").matches("El ñandú corre"));
    assert!(Filter::new("straße").matches("Lange STRAßE"));
    assert!(!Filter::new("nandu").matches("El ñandú corre"));
}

#[test]
fn nothing_typed_matches_everything() {
    assert!(Filter::new("   ").matches("anything"));
    assert!(Filter::new("").matches(""));
}
