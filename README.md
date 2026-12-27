# skald

Generate Odin `foreign` bindings from C headers. One binary, no config files.

> SLOP WARNING: this tool is entirely vibe-coded, with big influence from [karl-zylinski/odin-c-bindgen](https://github.com/karl-zylinski/odin-c-bindgen)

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
- `--strip-prefix=PREFIX` — strip PREFIX from generated function names (e.g. `--strip-prefix=ig` turns `igBegin` into `Begin`)
- `-v`, `--verbose` — print chosen flags, skipped declarations and dependency count
- `-h`, `--help`

Without `--compile-commands`, no search is performed: only flags given after `--` are used.
Direct mode lays types out for the current machine's target triple by default; override the
target with clang flags after `--` (for example `-- -target x86_64-linux-gnu` or
`-- -target riscv32-unknown-elf -mabi=ilp32`).

### Plain C headers

```bash
skald foo.h foo.odin
skald foo.h foo.odin -- -Iinclude -DFOO=1
```

## Third party

`src/libclang` is copied from [karl-zylinski/odin-c-bindgen](https://github.com/karl-zylinski/odin-c-bindgen)
(zlib license, see `third_party/odin-c-bindgen.LICENSE`).
