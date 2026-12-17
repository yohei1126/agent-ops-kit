#[test]
fn alpha() {
    assert_eq!(1, 1);
}

#[tokio::test]
async fn beta() {
    assert_eq!(2, 2);
}

#[rstest]
fn gamma() {
    assert_eq!(3, 3);
}
