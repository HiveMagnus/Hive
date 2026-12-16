fn main() {
    // Bookworm unwind needs lzma. Wolfi provides the GCC unwinder ABI
    // separately, so retain libgcc_s even when the build host can omit it.
    println!("cargo:rustc-link-arg-bin=qdrant=-llzma");
    println!("cargo:rustc-link-arg-bin=qdrant=-Wl,--no-as-needed,-lgcc_s,--as-needed");
}
