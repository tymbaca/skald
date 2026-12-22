# skald

Generate Odin `foreign` bindings from C headers. One binary, no config files.

## Build

Requirements: Odin in `PATH`, libclang development files (`libclang-21-dev` on Ubuntu).

```bash
make
```

## Usage

```
skald <header> <out.odin> [options] [-- <compiler flags>]
```

Options:

- `--compile-commands` — take compiler, include paths and defines from `build/compile_commands.json`, searching upwards from the current directory
- `--compile-commands=PATH` — same, with an explicit path
- `--all` — also emit declarations from included headers
- `--package=NAME` — package name for the output; by default taken from another `.odin` file in the output directory, or from the directory name if there is none
- `-v`, `--verbose` — print chosen flags, skipped declarations and dependency count
- `-h`, `--help`

Without `--compile-commands`, no search is performed: only flags given after `--` are used.
Direct mode lays types out for `riscv32-unknown-elf` (ILP32) by default; override the target
with clang flags after `--` (for example `-- -target x86_64-linux-gnu`).

### ESP-IDF

Run inside an ESP-IDF project that has been configured/built at least once:

```bash
skald driver/gpio.h gpio.odin --compile-commands
skald driver/i2c_master.h i2c_master.odin --compile-commands
skald freertos/task.h task.odin --compile-commands -- -include freertos/FreeRTOS.h
```

`skald` picks the compile command whose include paths contain the header (preferring
the `.c` file with the same basename), preprocesses with the same GCC the IDF build
uses, and parses the result with libclang for the rv32 ILP32 target.

### Plain C headers

```bash
skald foo.h foo.odin
skald foo.h foo.odin -- -Iinclude -DFOO=1
```

## What gets generated

- declarations from the requested header, plus the transitive closure of types they reference
- structs/unions/enums/typedefs/constants; functions in a `@(default_calling_convention="c") foreign` block
- bitfields, anonymous structs/unions, packed structs (`__attribute__((packed))` and `#pragma pack(1)`);
  layouts follow clang's field offsets, bit offsets and record alignment
- `static inline` functions and internal-linkage functions have no linkable symbol and are skipped
  (listed with `-v`)
- preprocessor macros (`#define`) are not parsed or emitted in this version; write the needed
  constants by hand or wrap them in an `enum`/`static const` in a small C shim
- C names that collide with Odin keywords, the `core:c` import alias or other declarations get
  a suffix (`in_`, `stat_2`); renamed foreign procs keep their linker symbol via `@(link_name=...)`

## Third party

`src/libclang` is copied from [karl-zylinski/odin-c-bindgen](https://github.com/karl-zylinski/odin-c-bindgen)
(zlib license, see `third_party/odin-c-bindgen.LICENSE`).
