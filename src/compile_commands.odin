#+feature dynamic-literals
package skald

import "core:encoding/json"
import "core:os"
import "core:strings"

CC_Entry :: struct {
	directory: string,
	file:      string,
	command:   string,
	arguments: []string,
}

Compile_Data :: struct {
	compiler:      string,
	preproc_flags: []string,
	include_dirs:  []string,
	directory:     string,
	source_file:   string,
}

// Shell-like tokenizer: enough for compile_commands `command` strings
// (single/double quotes and backslash escapes, no expansion).
split_command :: proc(cmd: string) -> []string {
	tokens := make([dynamic]string)
	buf := strings.builder_make()
	in_token := false
	i := 0
	for i < len(cmd) {
		ch := cmd[i]
		switch ch {
		case ' ', '\t', '\n', '\r':
			if in_token {
				append(&tokens, strings.clone(strings.to_string(buf)))
				strings.builder_reset(&buf)
				in_token = false
			}
			i += 1
		case '\'':
			in_token = true
			i += 1
			for i < len(cmd) && cmd[i] != '\'' {
				strings.write_byte(&buf, cmd[i])
				i += 1
			}
			i += 1
		case '"':
			in_token = true
			i += 1
			for i < len(cmd) && cmd[i] != '"' {
				if cmd[i] == '\\' && i + 1 < len(cmd) && (cmd[i + 1] == '"' || cmd[i + 1] == '\\' || cmd[i + 1] == '$') {
					i += 1
				}
				strings.write_byte(&buf, cmd[i])
				i += 1
			}
			i += 1
		case '\\':
			in_token = true
			if i + 1 < len(cmd) {
				strings.write_byte(&buf, cmd[i + 1])
				i += 2
			} else {
				i += 1
			}
		case:
			in_token = true
			strings.write_byte(&buf, ch)
			i += 1
		}
	}
	if in_token {
		append(&tokens, strings.clone(strings.to_string(buf)))
	}
	strings.builder_destroy(&buf)
	return tokens[:]
}

find_compile_commands :: proc(start_dir: string) -> (path: string, ok: bool) {
	dir := start_dir
	for {
		candidate, jerr := os.join_path({dir, "build", "compile_commands.json"}, context.allocator)
		if jerr == nil {
			if info, err := os.stat(candidate, context.allocator); err == nil && info.type != .Directory {
				return candidate, true
			}
		}
		parent := os.dir(dir)
		if parent == dir || len(parent) == 0 {
			break
		}
		dir = parent
	}
	return "", false
}

expand_response_files :: proc(tokens: []string, base: string, depth := 0) -> []string {
	if depth > 8 {
		return tokens
	}
	out := make([dynamic]string)
	for tok in tokens {
		if len(tok) > 1 && tok[0] == '@' {
			path := tok[1:]
			if !os.is_absolute_path(path) {
				if joined, jerr := os.join_path({base, path}, context.allocator); jerr == nil {
					path = joined
				}
			}
			if raw, err := os.read_entire_file(path, context.allocator); err == nil {
				sub := expand_response_files(split_command(string(raw)), base, depth + 1)
				for t in sub {
					append(&out, t)
				}
				continue
			}
		}
		append(&out, tok)
	}
	return out[:]
}

entry_compile_data :: proc(entry: CC_Entry) -> (data: Compile_Data, ok: bool) {
	tokens := entry.arguments if len(entry.arguments) > 0 else split_command(entry.command)
	if len(tokens) == 0 {
		return {}, false
	}
	data.compiler = tokens[0]
	data.directory = entry.directory
	data.source_file = entry.file

	flat := expand_response_files(tokens[1:], entry.directory)

	seen_flags := make(map[string]bool)
	seen_dirs := make(map[string]bool)
	flags := make([dynamic]string)
	inc_dirs := make([dynamic]string)

	add_inc_dir :: proc(inc_dirs: ^[dynamic]string, seen_dirs: ^map[string]bool, dir, base: string) {
		d := dir
		if !os.is_absolute_path(d) {
			if joined, jerr := os.join_path({base, d}, context.allocator); jerr == nil {
				d = joined
			}
		}
		if !seen_dirs[d] {
			seen_dirs[d] = true
			append(inc_dirs, strings.clone(d))
		}
	}
	add_flag :: proc(flags: ^[dynamic]string, seen_flags: ^map[string]bool, flag: string) {
		if flag != "" && !seen_flags[flag] {
			seen_flags[flag] = true
			append(flags, flag)
		}
	}

	src_abs := entry.file
	if !os.is_absolute_path(src_abs) {
		if joined, jerr := os.join_path({entry.directory, src_abs}, context.allocator); jerr == nil {
			src_abs = joined
		}
	}
	is_source_token :: proc(tok: string, src_abs: string) -> bool {
		if tok == src_abs {
			return true
		}
		if strings.has_prefix(tok, "-") {
			return false  // option or attached value, never an input file
		}
		for suffix in ([?]string{".c", ".cc", ".cpp", ".cxx", ".C", ".S", ".s", ".o", ".obj", ".a"}) {
			if strings.has_suffix(tok, suffix) {
				return true
			}
		}
		return false
	}

	skip_exact := map[string]bool{
		"-c" = true, "-MD" = true, "-MMD" = true, "-M" = true, "-MM" = true,
		"-MG" = true, "-MP" = true,
	}

	i := 0
	for i < len(flat) {
		tok := flat[i]
		next := i + 1 < len(flat) ? flat[i + 1] : ""
		switch {
		case tok == "-o" || tok == "-MT" || tok == "-MF" || tok == "-MQ" || tok == "-MJ":
			i += 2
			continue
		case skip_exact[tok]:
			i += 1
			continue
		case strings.has_prefix(tok, "-MF") || strings.has_prefix(tok, "-MT") ||
		     strings.has_prefix(tok, "-MQ") || strings.has_prefix(tok, "-MJ"),
		     strings.has_prefix(tok, "-o") && len(tok) > 2:
			i += 1
			continue
		case is_source_token(tok, src_abs):
			i += 1
			continue
		case tok == "-I" && next != "":
			if !seen_dirs[next] {
				add_inc_dir(&inc_dirs, &seen_dirs, next, entry.directory)
			}
			add_flag(&flags, &seen_flags, strings.concatenate({"-I", next}))
			i += 2
			continue
		case strings.has_prefix(tok, "-I") && len(tok) > 2:
			if !seen_dirs[tok[2:]] {
				add_inc_dir(&inc_dirs, &seen_dirs, tok[2:], entry.directory)
			}
		case tok == "-isystem" && next != "":
			if !seen_dirs[next] {
				add_inc_dir(&inc_dirs, &seen_dirs, next, entry.directory)
			}
			add_flag(&flags, &seen_flags, strings.concatenate({"-isystem", next}))
			i += 2
			continue
		case strings.has_prefix(tok, "-isystem") && len(tok) > len("-isystem"):
			if !seen_dirs[tok[len("-isystem"):]] {
				add_inc_dir(&inc_dirs, &seen_dirs, tok[len("-isystem"):], entry.directory)
			}
		case (tok == "-D" || tok == "-U") && next != "":
			add_flag(&flags, &seen_flags, strings.concatenate({tok, next}))
			i += 2
			continue
		case strings.has_prefix(tok, "-D") || strings.has_prefix(tok, "-U"):
		}
		add_flag(&flags, &seen_flags, tok)
		i += 1
	}
	data.preproc_flags = flags[:]
	data.include_dirs = inc_dirs[:]
	return data, true
}

load_compile_commands :: proc(path: string) -> (entries: []Compile_Data, ok: bool) {
	raw, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		log_err("cannot read %s: %v", path, err)
		return nil, false
	}
	raw_entries: []CC_Entry
	if jerr := json.unmarshal(raw, &raw_entries); jerr != nil {
		log_err("cannot parse %s: %v", path, jerr)
		return nil, false
	}
	res := make([dynamic]Compile_Data)
	for e in raw_entries {
		if d, eok := entry_compile_data(e); eok {
			append(&res, d)
		}
	}
	if len(res) == 0 {
		log_err("%s: no compile commands", path)
		return nil, false
	}
	return res[:], true
}

resolve_header :: proc(header: string, include_dirs: []string) -> (resolved: string, ok: bool) {
	if info, err := os.stat(header, context.allocator); err == nil && info.type != .Directory {
		abs, aerr := os.get_absolute_path(header, context.allocator)
		return aerr == nil ? abs : header, true
	}
	for dir in include_dirs {
		candidate, jerr := os.join_path({dir, header}, context.allocator)
		if jerr != nil {
			continue
		}
		if info, err := os.stat(candidate, context.allocator); err == nil && info.type != .Directory {
			return candidate, true
		}
	}
	return "", false
}

// Picks the compile command whose include paths actually contain the header,
// preferring the translation unit with the same basename (gpio.h -> gpio.c)
// so flag order and include order match a real build as closely as possible.
select_compile_data :: proc(entries: []Compile_Data, header: string) -> (chosen: Compile_Data, resolved: string, ok: bool) {
	hbase := os.base(header)
	hstem := strings.trim_suffix(hbase, ".h")
	fallback_set := false
	for e in entries {
		res, res_ok := resolve_header(header, e.include_dirs)
		if !res_ok {
			continue
		}
		estem := strings.trim_suffix(os.base(e.source_file), ".c")
		is_c := strings.has_suffix(e.source_file, ".c")
		if is_c && estem == hstem {
			return e, res, true
		}
		if !fallback_set || (is_c && !strings.has_suffix(chosen.source_file, ".c")) {
			chosen = e
			resolved = res
			fallback_set = true
		}
	}
	return chosen, resolved, fallback_set
}
