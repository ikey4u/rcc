include!(concat!(env!("OUT_DIR"), "/bindings.rs"));

fn main() {
    // The linked C fixture takes no arguments and returns an integer.
    assert_eq!(unsafe { rcc_probe() }, 42);
    println!("rcc-release-ok");
}
