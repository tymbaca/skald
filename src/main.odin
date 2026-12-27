package skald

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "libclang"

VERSION :: "0.1.0"

USAGE :: `skald - generate Odin foreign bindings from C headers

Usage:
  skald <header> <out.odin> [options] [-- <compiler flags>]

Options:
  --compile-commands[=PATH]  take flags and include paths from a compilation
                             database (auto-discovers build/compile_commands.json
                             upwards when PATH is omitted)
  --all                      also emit declarations from included headers
  --package=NAME             package name for the output (default: package of a
                             neighbouring .odin file, else the output directory name)
  --strip-prefix=PREFIX      strip PREFIX from generated function names
  -v, --verbose              print what skald is doing
  -h, --help                 show this help

Flags after -- are passed to clang as-is.

Examples:
  skald driver/gpio.h gpio.odin --compile-commands
  skald driver/gpio.h gpio.odin --compile-commands=build/compile_commands.json
  skald foo.h foo.odin -- -Iinclude -DFOO=1
`

Options :: struct {
	header:                string,
	out:                   string,
	package_name:          string,
	all:                   bool,
	use_compile_commands:  bool,
	compile_commands_path: string,
	extra_args:            []string,
	strip_prefix:          string,
	verbose:               bool,
}

log_err :: proc(format: string, args: ..any) {
	fmt.eprintf("skald: ")
	fmt.eprintf(format, ..args)
	fmt.eprintln()
}

clang_str :: proc(s: libclang.String) -> string {
	cstr := libclang.getCString(s)
	res := strings.clone_from_cstring(cstr) if cstr != nil else ""
	libclang.disposeString(s)
	return res
}

parse_args :: proc(args: []string) -> (opts: Options, ok: bool) {
	positionals := make([dynamic]string)
	extra := make([dynamic]string)
	i := 0
	for i < len(args) {
		a := args[i]
		if a == "--" {
			for j in i + 1 ..< len(args) {
				append(&extra, args[j])
			}
			break
		}
		switch {
		case a == "-h" || a == "--help":
			fmt.println(USAGE)
			return {}, false
		case a == "-v" || a == "--verbose":
			opts.verbose = true
		case a == "--all":
			opts.all = true
		case a == "--compile-commands":
			opts.use_compile_commands = true
		case strings.has_prefix(a, "--compile-commands="):
			opts.use_compile_commands = true
			opts.compile_commands_path = a[len("--compile-commands="):]
		case strings.has_prefix(a, "--package="):
			opts.package_name = a[len("--package="):]
		case strings.has_prefix(a, "--strip-prefix="):
			opts.strip_prefix = a[len("--strip-prefix="):]
		case strings.has_prefix(a, "-"):
			log_err("unknown option %q (see --help)", a)
			return {}, false
		case:
			append(&positionals, a)
		}
		i += 1
	}
	if len(positionals) != 2 {
		log_err("expected <header> <out.odin>, got %d positional argument(s)", len(positionals))
		fmt.eprintln(USAGE)
		return {}, false
	}
	opts.header = positionals[0]
	opts.out = positionals[1]
	opts.extra_args = extra[:]
	if opts.package_name != "" {
		opts.package_name = sanitize_package_name(opts.package_name)
	}
	return opts, true
}

sanitize_package_name :: proc(name: string) -> string {
	b := strings.builder_make()
	for ch, i in name {
		ok := ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (i > 0 && ch >= '0' && ch <= '9')
		strings.write_rune(&b, ok ? ch : '_')
	}
	if b.buf == nil || len(strings.to_string(b)) == 0 {
		return "bindings"
	}
	return strings.to_string(b)
}

// libclang does not locate clang's builtin headers when the target triple is
// not the host, so ask the clang driver for its resource dir explicitly.
clang_resource_args :: proc() -> []string {
	state, out, _, err := os.process_exec({command = {"clang", "-print-resource-dir"}}, context.allocator)
	if err != nil || state.exit_code != 0 {
		return nil
	}
	dir := strings.trim_space(string(out))
	if dir == "" {
		return nil
	}
	res := make([]string, 1)
	res[0] = strings.concatenate({"-resource-dir=", dir})
	return res
}

read_package_decl :: proc(path: string) -> (name: string, ok: bool) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return "", false
	}
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		t := strings.trim_space(line)
		if !strings.has_prefix(t, "package") || len(t) == len("package") {
			continue
		}
		if t[len("package")] != ' ' && t[len("package")] != '\t' {
			continue
		}
		rest := strings.trim_space(t[len("package"):])
		if i := strings.index(rest, "//"); i >= 0 {
			rest = strings.trim_space(rest[:i])
		}
		end := len(rest)
		for ch, i in rest {
			if ch == ' ' || ch == '\t' || ch == '\r' {
				end = i
				break
			}
		}
		name = rest[:end]
		return name, name != ""
	}
	return "", false
}

// Package name for the generated file: reuse the package of an existing .odin
// file in the output directory if there is one, otherwise the directory name.
detect_package_name :: proc(out_path: string) -> string {
	abs_out, aerr := os.get_absolute_path(out_path, context.allocator)
	dir := os.dir(aerr == nil ? abs_out : out_path)
	if dir == "" {
		dir = "."
	}
	if abs_dir, derr := os.get_absolute_path(dir, context.allocator); derr == nil {
		dir = abs_dir
	}

	best_path := ""
	best_pkg := ""
	if infos, rerr := os.read_all_directory_by_path(dir, context.allocator); rerr == nil {
		for info in infos {
			if info.type == .Directory {
				continue
			}
			path := info.fullpath
			if path == "" {
				path, _ = os.join_path({dir, info.name}, context.allocator)
			}
			if !strings.has_suffix(info.name, ".odin") {
				continue
			}
			if aerr == nil {
				if clean_path, cerr := os.clean_path(path, context.allocator); cerr == nil && clean_path == abs_out {
					continue
				}
			}
			if pkg, pok := read_package_decl(path); pok {
				if best_path == "" || path < best_path {
					best_path = path
					best_pkg = pkg
				}
			}
		}
	}
	if best_pkg != "" {
		return best_pkg
	}
	return sanitize_package_name(os.base(dir))
}

Input :: struct {
	resolved_header: string, // absolute path of the header being bound
	source_file:     string,
	clang_args:      []string,
	tmp_dir:         string,
	display_flags:   string,
}

host_target_triple :: proc() -> string {
	when ODIN_OS == .Darwin {
		when ODIN_ARCH == .arm64 { return "arm64-apple-macos" }
		when ODIN_ARCH == .amd64 { return "x86_64-apple-macos" }
	} else when ODIN_OS == .Linux {
		when ODIN_ARCH == .amd64 { return "x86_64-linux-gnu" }
		when ODIN_ARCH == .arm64 { return "aarch64-linux-gnu" }
	} else when ODIN_OS == .Windows {
		when ODIN_ARCH == .amd64 { return "x86_64-pc-windows-msvc" }
		when ODIN_ARCH == .arm64 { return "aarch64-pc-windows-msvc" }
	}
	return ""
}

has_target_flag :: proc(args: []string) -> bool {
	for a in args {
		if a == "-target" || a == "--target" || a == "-arch" ||
		   strings.has_prefix(a, "-target=") || strings.has_prefix(a, "--target=") {
			return true
		}
	}
	return false
}

has_sysroot_flag :: proc(args: []string) -> bool {
	for a in args {
		if a == "-isysroot" || a == "--sysroot" ||
		   strings.has_prefix(a, "-isysroot=") || strings.has_prefix(a, "--sysroot=") {
			return true
		}
	}
	return false
}

target_is_darwin :: proc(args: []string) -> bool {
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		if a == "-arch" {
			return true
		}
		triple := ""
		if (a == "-target" || a == "--target") && i + 1 < len(args) {
			triple = args[i + 1]
		} else if strings.has_prefix(a, "--target=") {
			triple = a[len("--target="):]
		} else if strings.has_prefix(a, "-target=") {
			triple = a[len("-target="):]
		}
		if triple != "" {
			return strings.contains(triple, "apple") || strings.contains(triple, "darwin") || strings.contains(triple, "macos")
		}
	}
	return false
}

darwin_sysroot_args :: proc(extra_args: []string, default_triple: string) -> []string {
	when ODIN_OS == .Darwin {
		is_darwin := target_is_darwin(extra_args)
		if !has_target_flag(extra_args) && default_triple != "" {
			is_darwin = strings.contains(default_triple, "apple") || strings.contains(default_triple, "darwin") || strings.contains(default_triple, "macos")
		}
		if has_sysroot_flag(extra_args) || !is_darwin {
			return nil
		}
		state, out, _, err := os.process_exec({command = {"xcrun", "--show-sdk-path"}}, context.allocator)
		if err != nil || state.exit_code != 0 {
			return nil
		}
		dir := strings.trim_space(string(out))
		if dir == "" {
			return nil
		}
		res := make([]string, 2)
		res[0] = "-isysroot"
		res[1] = dir
		return res
	}
	return nil
}

prepare_input :: proc(opts: Options) -> (inp: Input, ok: bool) {
	if opts.use_compile_commands {
		cc_path := opts.compile_commands_path
		if cc_path == "" {
			cwd, err := os.get_working_directory(context.allocator)
			if err != nil {
				log_err("cannot get working directory: %v", err)
				return {}, false
			}
			found: bool
			cc_path, found = find_compile_commands(cwd)
			if !found {
				log_err("build/compile_commands.json not found upwards from %s", cwd)
				return {}, false
			}
		}
		entries, cc_ok := load_compile_commands(cc_path)
		if !cc_ok {
			return {}, false
		}
		cc, resolved, res_ok := select_compile_data(entries, opts.header)
		if !res_ok {
			log_err("header %q not found (tried cwd and include paths from %s)", opts.header, cc_path)
			return {}, false
		}

		tmp_dir, tmp_err := os.make_directory_temp("", "skald-*", context.allocator)
		if tmp_err != nil {
			log_err("cannot create temp dir: %v", tmp_err)
			return {}, false
		}
		tu_c, _ := os.join_path({tmp_dir, "tu.c"}, context.allocator)
		tu_i, _ := os.join_path({tmp_dir, "tu.i"}, context.allocator)

		tu_text := strings.concatenate({"#include \"", resolved, "\"\n"}, context.allocator)
		if werr := os.write_entire_file(tu_c, transmute([]u8)tu_text); werr != nil {
			log_err("cannot write %s: %v", tu_c, werr)
			os.remove_all(tmp_dir)
			return {}, false
		}
		// compile_commands compiler is normally a GCC-like driver; use its own -E so
		// target macros and sdkconfig match the IDF build exactly.
		cmd := make([dynamic]string)
		append(&cmd, cc.compiler)
		for f in cc.preproc_flags {
			append(&cmd, f)
		}
		for f in opts.extra_args {
			append(&cmd, f)
		}
		append(&cmd, "-E", tu_c)
		if opts.verbose {
			fmt.eprintfln("skald: preprocess: %s -E %s (%d flags)", cc.compiler, tu_c, len(cc.preproc_flags))
		}
		state, out, err_out, perr := os.process_exec({command = cmd[:], working_dir = cc.directory}, context.allocator)
		if perr != nil {
			log_err("cannot run preprocessor %s: %v", cc.compiler, perr)
			os.remove_all(tmp_dir)
			return {}, false
		}
		if state.exit_code != 0 {
			log_err("preprocessor failed (exit %d):\n%s", state.exit_code, string(err_out))
			os.remove_all(tmp_dir)
			return {}, false
		}
		if werr := os.write_entire_file(tu_i, out); werr != nil {
			log_err("cannot write %s: %v", tu_i, werr)
			os.remove_all(tmp_dir)
			return {}, false
		}

		inp.resolved_header = resolved
		inp.source_file = tu_i
		inp.tmp_dir = tmp_dir
		inp.display_flags = fmt.aprintf("from %s (preprocessed with %s)", cc_path, cc.compiler)
		cargs := make([dynamic]string)
		append(&cargs, "-x", "cpp-output", "-std=gnu2x")
		default_target := ""
		if !has_target_flag(opts.extra_args) {
			default_target = host_target_triple()
			if default_target != "" {
				append(&cargs, "-target", default_target)
			}
		}
		for a in clang_resource_args() { append(&cargs, a) }
		for a in darwin_sysroot_args(opts.extra_args, default_target) { append(&cargs, a) }
		for f in opts.extra_args {
			append(&cargs, f)
		}
		inp.clang_args = cargs[:]
		return inp, true
	}

	abs, aerr := os.get_absolute_path(opts.header, context.allocator)
	if aerr != nil {
		log_err("cannot resolve header %q: %v", opts.header, aerr)
		return {}, false
	}
	if info, serr := os.stat(abs, context.allocator); serr != nil || info.type == .Directory {
		log_err("header not found: %s", opts.header)
		return {}, false
	}
	args := make([dynamic]string)
	append(&args, "-x", "c")
	default_target := ""
	if !has_target_flag(opts.extra_args) {
		default_target = host_target_triple()
		if default_target != "" {
			append(&args, "-target", default_target)
		}
	}
	for a in clang_resource_args() { append(&args, a) }
	for a in darwin_sysroot_args(opts.extra_args, default_target) { append(&args, a) }
	for f in opts.extra_args {
		append(&args, f)
	}
	inp.resolved_header = abs
	inp.source_file = abs
	inp.clang_args = args[:]
	if len(opts.extra_args) > 0 {
		inp.display_flags = strings.join(opts.extra_args, " ")
	} else if default_target != "" {
		inp.display_flags = fmt.aprintf("default target %s", default_target)
	} else {
		inp.display_flags = "default target (clang host)"
	}
	return inp, true
}

parse_translation_unit :: proc(inp: Input, verbose: bool) -> (tu: libclang.Translation_Unit, index: libclang.Index, ok: bool) {
	index = libclang.createIndex(1, 0)
	if index == nil {
		log_err("libclang: createIndex failed")
		return nil, nil, false
	}
	cargs := make([]cstring, len(inp.clang_args))
	for a, i in inp.clang_args {
		cargs[i] = strings.clone_to_cstring(a, context.allocator)
	}
	src := strings.clone_to_cstring(inp.source_file, context.allocator)
	err := libclang.parseTranslationUnit2(index, src, len(cargs) > 0 ? raw_data(cargs) : nil, c.int(len(cargs)), nil, 0, {}, &tu)
	if err != .Success {
		log_err("libclang: parseTranslationUnit failed: %v", err)
		return nil, index, false
	}
	had_error := false
	n := libclang.getNumDiagnostics(tu)
	for i in 0 ..< n {
		diag := libclang.getDiagnostic(tu, i)
		sev := libclang.getDiagnosticSeverity(diag)
		if sev >= .Error {
			had_error = true
		}
		text := clang_str(libclang.formatDiagnostic(diag, 3))
		if sev >= .Error || (verbose && sev == .Warning) {
			fmt.eprintfln("clang: %s", text)
		}
		libclang.disposeDiagnostic(diag)
	}
	if had_error {
		return tu, index, false
	}
	return tu, index, true
}

run :: proc() -> int {
	for a in os.args[1:] {
		if a == "--" {
			break
		}
		if a == "-h" || a == "--help" {
			fmt.println(USAGE)
			return 0
		}
	}
	opts, args_ok := parse_args(os.args[1:])
	if !args_ok {
		return 1
	}
	if opts.package_name == "" {
		opts.package_name = detect_package_name(opts.out)
	}
	inp, inp_ok := prepare_input(opts)
	if !inp_ok {
		return 1
	}
	defer if inp.tmp_dir != "" {
		os.remove_all(inp.tmp_dir)
	}
	if opts.verbose {
		fmt.eprintfln("skald: flags: %s", inp.display_flags)
		fmt.eprintfln("skald: header: %s", inp.resolved_header)
	}

	tu, index, parse_ok := parse_translation_unit(inp, opts.verbose)
	if index != nil {
		defer libclang.disposeIndex(index)
	}
	if !parse_ok {
		return 1
	}
	defer libclang.disposeTranslationUnit(tu)

	src, src_ok := generate(tu, Gen_Options{
		header = inp.resolved_header,
		package_name = opts.package_name,
		all = opts.all,
		verbose = opts.verbose,
		strip_prefix = opts.strip_prefix,
	})
	if !src_ok {
		return 1
	}
	if werr := os.write_entire_file(opts.out, transmute([]u8)src); werr != nil {
		log_err("cannot write %s: %v", opts.out, werr)
		return 1
	}
	if opts.verbose {
		fmt.eprintfln("skald: wrote %s", opts.out)
	}
	return 0
}

main :: proc() {
	os.exit(run())
}
