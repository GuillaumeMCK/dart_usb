Vendored from crates.io usb-gadget 1.3.0 with two changes for Android
(`target_os = "android"`, a Linux kernel with a different std `os` module):

- `src/lib.rs`: the `compile_error!` gate accepts `target_os = "android"`.
- `src/function/util.rs`: `dev_path` uses `std::os::unix::fs::MetadataExt::rdev`
  instead of the Linux-only `std::os::linux::fs::MetadataExt::st_rdev`.
