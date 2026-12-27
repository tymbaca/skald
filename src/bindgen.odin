#+feature dynamic-literals
package skald

import "base:runtime"
import skald_c "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "libclang"

Gen_Options :: struct {
	header:       string,
	package_name: string,
	all:          bool,
	verbose:      bool,
	strip_prefix: string,
}

Decl_Kind :: enum {
	Typedef,
	Record,
	Enum,
	Function,
}

Decl :: struct {
	kind:   Decl_Kind,
	cursor: libclang.Cursor,
	usr:    string,
	name:   string,
	odin_name: string,
	needed: bool,
	queued: bool,
	done:   bool,
	is_def: bool,
}

State :: struct {
	opts:          Gen_Options,
	decls:         [dynamic]Decl,
	by_usr:        map[string]int,
	by_name:       map[string]int,
	queue:         [dynamic]int,
	qpos:          int,
	type_buf:      strings.Builder,
	proc_buf:      strings.Builder,
	fn_count:      int,
	skipped:       [dynamic]string,
	seen_skip:     map[string]bool,
	used_names:    map[string]bool,
}

// C integer/typedef names that map straight onto Odin's core:c (or builtin) types
// instead of being emitted as generated aliases.
std_typedef :: proc(name: string) -> (string, bool) {
	switch name {
	case "int8_t": return "c.int8_t", true
	case "uint8_t": return "c.uint8_t", true
	case "int16_t": return "c.int16_t", true
	case "uint16_t": return "c.uint16_t", true
	case "int32_t": return "c.int32_t", true
	case "uint32_t": return "c.uint32_t", true
	case "int64_t": return "c.int64_t", true
	case "uint64_t": return "c.uint64_t", true
	case "int_least8_t": return "c.int_least8_t", true
	case "uint_least8_t": return "c.uint_least8_t", true
	case "int_least16_t": return "c.int_least16_t", true
	case "uint_least16_t": return "c.uint_least16_t", true
	case "int_least32_t": return "c.int_least32_t", true
	case "uint_least32_t": return "c.uint_least32_t", true
	case "int_least64_t": return "c.int_least64_t", true
	case "uint_least64_t": return "c.uint_least64_t", true
	case "int_fast8_t": return "c.int_fast8_t", true
	case "uint_fast8_t": return "c.uint_fast8_t", true
	case "int_fast16_t": return "c.int_fast16_t", true
	case "uint_fast16_t": return "c.uint_fast16_t", true
	case "int_fast32_t": return "c.int_fast32_t", true
	case "uint_fast32_t": return "c.uint_fast32_t", true
	case "int_fast64_t": return "c.int_fast64_t", true
	case "uint_fast64_t": return "c.uint_fast64_t", true
	case "intptr_t": return "c.intptr_t", true
	case "uintptr_t": return "c.uintptr_t", true
	case "intmax_t": return "c.intmax_t", true
	case "uintmax_t": return "c.uintmax_t", true
	case "size_t": return "c.size_t", true
	case "ssize_t": return "c.ssize_t", true
	case "ptrdiff_t": return "c.ptrdiff_t", true
	case "wchar_t": return "c.wchar_t", true
	case "char16_t": return "u16", true
	case "char32_t": return "u32", true
	case "va_list": return "c.va_list", true
	case:
	}
	return "", false
}

is_odin_keyword :: proc(name: string) -> bool {
	switch name {
	case "asm", "auto_cast", "bit_field", "bit_set", "break", "case", "cast", "context",
	     "continue", "defer", "distinct", "do", "dynamic", "else", "enum", "fallthrough",
	     "false", "for", "foreign", "if", "import", "in", "map", "matrix", "nil",
	     "not_in", "opaque", "or_else", "or_return", "package", "proc", "return",
	     "struct", "switch", "transmute", "true", "typeid", "union", "using", "when", "where":
		return true
	case:
	}
	return false
}

C_ALIAS :: "c"

// Maps a C identifier to a valid Odin identifier. Reserved words, the core:c
// import alias and blanks get a trailing underscore; generated names are also
// passed through the package-level collision table in assign_names.
odin_ident :: proc(name: string) -> string {
	if name == "" || name == "_" {
		return "_"
	}
	valid := true
	for ch, i in name {
		ok := ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (i > 0 && ch >= '0' && ch <= '9')
		if !ok {
			valid = false
			break
		}
	}
	if !valid || is_odin_keyword(name) || name == C_ALIAS {
		return strings.concatenate({name, "_"})
	}
	return name
}

cursor_usr :: proc(c: libclang.Cursor) -> string {
	return clang_str(libclang.getCursorUSR(c))
}

cursor_file :: proc(c: libclang.Cursor) -> string {
	loc := libclang.getCursorLocation(c)
	filename: libclang.String
	line, col: u32
	libclang.getPresumedLocation(loc, &filename, &line, &col)
	return clang_str(filename)
}

same_file :: proc(a, b: string) -> bool {
	if a == "" || b == "" {
		return false
	}
	ca, ea := os.clean_path(a, context.allocator)
	cb, eb := os.clean_path(b, context.allocator)
	if ea != nil || eb != nil {
		return a == b
	}
	return ca == cb
}

is_anonymous_record :: proc(c: libclang.Cursor, name: string) -> bool {
	if libclang.Cursor_isAnonymousRecordDecl(c) != 0 {
		return true
	}
	return strings.has_prefix(name, "struct (") || strings.has_prefix(name, "union (")
}

// ---------------------------------------------------------------------------
// Collection
// ---------------------------------------------------------------------------

add_decl :: proc(s: ^State, kind: Decl_Kind, c: libclang.Cursor, name: string, usr: string, owned: bool, is_def := true) -> int {
	if usr != "" {
		if existing, ok := s.by_usr[usr]; ok {
			if owned {
				s.decls[existing].needed = true
			}
			if is_def && !s.decls[existing].is_def {
				s.decls[existing].cursor = c
				s.decls[existing].is_def = true
			}
			return existing
		}
	}
	idx := len(s.decls)
	append(&s.decls, Decl{
		kind   = kind,
		cursor = c,
		usr    = strings.clone(usr),
		name   = strings.clone(name),
		needed = owned,
		is_def = is_def,
	})
	if usr != "" {
		s.by_usr[strings.clone(usr)] = idx
	}
	if name != "" {
		if _, ok := s.by_name[name]; !ok {
			s.by_name[strings.clone(name)] = idx
		}
	}
	return idx
}

is_redundant_typedef :: proc(c: libclang.Cursor, name: string) -> (libclang.Cursor, bool) {
	under := libclang.getTypedefDeclUnderlyingType(c)
	canon := libclang.getCanonicalType(under)
	if canon.kind != .Record && canon.kind != .Enum {
		return {}, false
	}
	target := libclang.getTypeDeclaration(canon)
	if libclang.Cursor_isNull(target) != 0 {
		return {}, false
	}
	return target, clang_str(libclang.getCursorSpelling(target)) == name
}

collect_visit :: proc "c" (c: libclang.Cursor, parent: libclang.Cursor, data: rawptr) -> libclang.Child_Visit_Result {
	context = runtime.default_context()
	s := (^State)(data)
	kind := libclang.getCursorKind(c)
	owned := s.opts.all || same_file(cursor_file(c), s.opts.header)
	name := clang_str(libclang.getCursorSpelling(c))

	#partial switch kind {
	case .TypedefDecl:
		if name == "" {
			return .Continue
		}
		if _, mapped := std_typedef(name); mapped {
			return .Continue
		}
		usr := cursor_usr(c)
		if target, redundant := is_redundant_typedef(c, name); redundant {
			// `typedef struct bar bar;` / `typedef struct { ... } foo_t;`:
			// the tag and the typedef share a name, so there is one Odin decl.
			target_usr := cursor_usr(target)
			idx, ok := s.by_usr[target_usr]
			if !ok {
				tk := libclang.getCursorKind(target) == .EnumDecl ? Decl_Kind.Enum : Decl_Kind.Record
				idx = add_decl(s, tk, target, name, target_usr,
					owned || s.opts.all || same_file(cursor_file(target), s.opts.header),
					libclang.isCursorDefinition(target) != 0)
			}
			if usr != "" {
				s.by_usr[strings.clone(usr)] = idx
			}
			if owned {
				s.decls[idx].needed = true
			}
			return .Continue
		}
		add_decl(s, .Typedef, c, name, usr, owned)

	case .StructDecl, .UnionDecl:
		is_def := libclang.isCursorDefinition(c) != 0
		if name == "" || is_anonymous_record(c, name) {
			if is_def {
				collect_nested(s, c)
			}
			return .Continue
		}
		if is_def {
			add_decl(s, .Record, c, name, cursor_usr(c), owned, true)
			collect_nested(s, c)
		} else {
			add_decl(s, .Record, c, name, cursor_usr(c), owned, false)
		}

	case .EnumDecl:
		enum_name := name
		if strings.has_prefix(enum_name, "enum (") {
			enum_name = ""
		}
		add_decl(s, .Enum, c, enum_name, cursor_usr(c), owned, libclang.isCursorDefinition(c) != 0)

	case .FunctionDecl:
		if !owned {
			return .Continue
		}
		inlined := libclang.Cursor_isFunctionInlined(c) != 0
		linkage := libclang.getCursorLinkage(c)
		if inlined || linkage != .External {
			if name != "" && !s.seen_skip[name] {
				s.seen_skip[strings.clone(name)] = true
				append(&s.skipped, strings.clone(name))
			}
			return .Continue
		}
		add_decl(s, .Function, c, name, cursor_usr(c), true)

	case:
	}
	return .Continue
}

collect_nested_visit :: proc "c" (c: libclang.Cursor, parent: libclang.Cursor, data: rawptr) -> libclang.Child_Visit_Result {
	context = runtime.default_context()
	s := (^State)(data)
	kind := libclang.getCursorKind(c)
	if kind != .StructDecl && kind != .UnionDecl && kind != .EnumDecl {
		return .Continue
	}
	name := clang_str(libclang.getCursorSpelling(c))
	if name == "" || is_anonymous_record(c, name) {
		if kind != .EnumDecl && libclang.isCursorDefinition(c) != 0 {
			collect_nested(s, c)
		}
		return .Continue
	}
	owned := s.opts.all || same_file(cursor_file(c), s.opts.header)
	dk := kind == .EnumDecl ? Decl_Kind.Enum : Decl_Kind.Record
	is_def := libclang.isCursorDefinition(c) != 0
	add_decl(s, dk, c, name, cursor_usr(c), owned, is_def)
	if dk == .Record && is_def {
		collect_nested(s, c)
	}
	return .Continue
}

// Registers named records/enums declared inside a record (C tags are still
// package-visible in Odin, e.g. `struct ledc_channel_flags { ... } flags;`).
collect_nested :: proc(s: ^State, parent: libclang.Cursor) {
	libclang.visitChildren(parent, collect_nested_visit, s)
}

// ---------------------------------------------------------------------------
// Type rendering
// ---------------------------------------------------------------------------

lookup_decl :: proc(s: ^State, c: libclang.Cursor) -> (idx: int, ok: bool) {
	usr := cursor_usr(c)
	if usr != "" {
		if i, found := s.by_usr[usr]; found {
			return i, true
		}
	}
	name := clang_str(libclang.getCursorSpelling(c))
	if name != "" {
		if i, found := s.by_name[name]; found {
			return i, true
		}
	}
	return 0, false
}

need_decl :: proc(s: ^State, c: libclang.Cursor) -> (idx: int, ok: bool) {
	idx, ok = lookup_decl(s, c)
	if !ok {
		return 0, false
	}
	d := &s.decls[idx]
	d.needed = true
	if !d.queued {
		d.queued = true
		append(&s.queue, idx)
	}
	return idx, true
}

decl_type_name :: proc(s: ^State, c: libclang.Cursor) -> string {
	if idx, ok := need_decl(s, c); ok {
		if s.decls[idx].odin_name != "" {
			return s.decls[idx].odin_name
		}
	}
	name := clang_str(libclang.getCursorSpelling(c))
	return odin_ident(name)
}

assign_names :: proc(s: ^State) {
	s.used_names = make(map[string]bool)
	s.used_names[C_ALIAS] = true
	for i in 0 ..< len(s.decls) {
		d := &s.decls[i]
		if d.name == "" {
			continue
		}
		source_name := d.name
		if s.opts.strip_prefix != "" && d.kind == .Function && strings.has_prefix(source_name, s.opts.strip_prefix) {
			stripped := source_name[len(s.opts.strip_prefix):]
			if stripped != "" {
				source_name = stripped
			}
		}
		base := odin_ident(source_name)
		name := base
		if s.used_names[name] {
			n := 2
			for s.used_names[name] {
				name = fmt.aprintf("%s_%d", base, n)
				n += 1
			}
		}
		s.used_names[name] = true
		d.odin_name = name
	}
}

render_type :: proc(s: ^State, t: libclang.Type) -> string {
	#partial switch t.kind {
	case .Void:
		return "rawptr"
	case .Bool:
		return "c.bool"
	case .Char_S, .Char_U:
		return "c.char"
	case .SChar:
		return "c.schar"
	case .UChar:
		return "c.uchar"
	case .Short:
		return "c.short"
	case .UShort:
		return "c.ushort"
	case .Int:
		return "c.int"
	case .UInt:
		return "c.uint"
	case .Long:
		return "c.long"
	case .ULong:
		return "c.ulong"
	case .LongLong:
		return "c.longlong"
	case .ULongLong:
		return "c.ulonglong"
	case .Int128:
		return "i128"
	case .UInt128:
		return "u128"
	case .Float:
		return "c.float"
	case .Double:
		return "c.double"
	case .LongDouble:
		return "f128"
	case .Half, .Float16:
		return "f16"
	case .WChar:
		return "c.wchar_t"
	case .Char16:
		return "u16"
	case .Char32:
		return "u32"
	case .NullPtr:
		return "rawptr"

	case .Typedef:
		decl := libclang.getTypeDeclaration(t)
		name := clang_str(libclang.getCursorSpelling(decl))
		if mapped, ok := std_typedef(name); ok {
			return mapped
		}
		return decl_type_name(s, decl)

	case .Enum:
		decl := libclang.getTypeDeclaration(t)
		name := clang_str(libclang.getCursorSpelling(decl))
		if name == "" {
			return "c.int"
		}
		return decl_type_name(s, decl)

	case .Record:
		decl := libclang.getTypeDeclaration(t)
		name := clang_str(libclang.getCursorSpelling(decl))
		if name == "" || is_anonymous_record(decl, name) {
			return render_anonymous_record(s, decl)
		}
		return decl_type_name(s, decl)

	case .Pointer:
		pt := libclang.getPointeeType(t)
		if pt.kind == .Void {
			return "rawptr"
		}
		if pt.kind == .FunctionProto || pt.kind == .FunctionNoProto {
			return render_proc_type(s, pt)
		}
		if (pt.kind == .Char_S || pt.kind == .Char_U) && libclang.isConstQualifiedType(pt) != 0 {
			return "cstring"
		}
		return strings.concatenate({"^", render_type(s, pt)})

	case .ConstantArray:
		elem := libclang.getArrayElementType(t)
		n := libclang.getArraySize(t)
		return strings.concatenate({fmt.aprintf("[%d]", n), render_type(s, elem)})

	case .IncompleteArray:
		// C flexible array member: contributes no bytes to the struct layout.
		elem := libclang.getArrayElementType(t)
		return strings.concatenate({"[0]", render_type(s, elem)})

	case .Elaborated:
		return render_type(s, libclang.Type_getNamedType(t))

	case .FunctionProto, .FunctionNoProto:
		return render_proc_type(s, t)

	case .Unexposed, .Attributed:
		canon := libclang.getCanonicalType(t)
		if canon.kind != t.kind && canon.kind != .Invalid {
			return render_type(s, canon)
		}
	}
	fmt.eprintfln("skald: warning: unsupported C type %q, using rawptr", clang_str(libclang.getTypeSpelling(t)))
	return "rawptr"
}

render_param_type :: proc(s: ^State, t: libclang.Type) -> string {
	if t.kind == .ConstantArray || t.kind == .IncompleteArray {
		elem := libclang.getArrayElementType(t)
		if (elem.kind == .Char_S || elem.kind == .Char_U) && libclang.isConstQualifiedType(elem) != 0 {
			return "cstring"
		}
		return strings.concatenate({"^", render_type(s, elem)})
	}
	return render_type(s, t)
}

render_proc_type :: proc(s: ^State, t: libclang.Type) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "proc \"c\" (")
	n := libclang.getNumArgTypes(t)
	for i in 0 ..< n {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		pt := libclang.getArgType(t, u32(i))
		strings.write_string(&b, fmt.aprintf("_%d: %s", i, render_param_type(s, pt)))
	}
	if libclang.isFunctionTypeVariadic(t) != 0 {
		if n > 0 {
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, "#c_vararg _args: ..any")
	}
	strings.write_string(&b, ")")
	ret := libclang.getResultType(t)
	if ret.kind != .Void {
		strings.write_string(&b, " -> ")
		strings.write_string(&b, render_type(s, ret))
	}
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------
// Records
// ---------------------------------------------------------------------------

collect_children_visit :: proc "c" (c: libclang.Cursor, parent: libclang.Cursor, data: rawptr) -> libclang.Child_Visit_Result {
	context = runtime.default_context()
	list := (^[dynamic]libclang.Cursor)(data)
	append(list, c)
	return .Continue
}

collect_children :: proc(c: libclang.Cursor) -> []libclang.Cursor {
	list := make([dynamic]libclang.Cursor)
	libclang.visitChildren(c, collect_children_visit, &list)
	return list[:]
}

write_indent :: proc(b: ^strings.Builder, indent: int) {
	for _ in 0 ..< indent {
		strings.write_string(b, "\t")
	}
}

write_pad :: proc(b: ^strings.Builder, indent: int, pad_n: ^int, n: i64) {
	if n <= 0 {
		return
	}
	pad_n^ += 1
	write_indent(b, indent)
	strings.write_string(b, fmt.aprintf("_pad%d: [%d]u8,\n", pad_n^, n))
}

Bit_Field_Info :: struct {
	name:   string,
	offset: i64, // bit offset from the start of the record
	width:  i64,
	signed: bool,
}

bitfield_backing_name :: proc(size: i64, signed: bool) -> string {
	if signed {
		switch size {
		case 1: return "i8"
		case 2: return "i16"
		case 4: return "i32"
		case 8: return "i64"
		}
	} else {
		switch size {
		case 1: return "u8"
		case 2: return "u16"
		case 4: return "u32"
		case 8: return "u64"
		}
	}
	return ""
}

is_signed_int_kind :: proc(kind: libclang.Type_Kind) -> bool {
	#partial switch kind {
	case .Char_S, .SChar, .Short, .Int, .Long, .LongLong:
		return true
	case:
		return false
	}
}

write_bitfield_group :: proc(b: ^strings.Builder, indent: int, fields: []Bit_Field_Info, start_bit: i64, end_bit: i64, decl_size: i64, pad_n: ^int, cur_byte: ^i64, is_union: bool) -> (ok: bool, backing_size: i64) {
	start_byte := start_bit / 8
	if is_union {
		start_byte = 0
	}
	if start_byte > cur_byte^ {
		write_pad(b, indent, pad_n, start_byte - cur_byte^)
		cur_byte^ = start_byte
	}
	if !is_union && start_byte < cur_byte^ {
		return false, 0
	}
	span := (end_bit + 7) / 8 - start_byte
	ds := decl_size
	if ds < 1 {
		ds = 1
	}

	// Prefer a backing type at least as large and aligned as the declared
	// bitfield type (so struct alignment matches C). If the group starts at an
	// offset that cannot hold that alignment, fall back to the smallest unit
	// that still reproduces the exact byte layout; the record-level alignment
	// anchor restores the overall alignment.
	preferred := i64(1)
	for preferred < span || preferred < ds {
		preferred *= 2
	}
	size := i64(0)
	for s := preferred; s <= 8; s *= 2 {
		if is_union || start_byte % s == 0 {
			size = s
			break
		}
	}
	if size == 0 {
		for s := i64(1); s <= 8; s *= 2 {
			if s >= span && (is_union || start_byte % s == 0) {
				size = s
				break
			}
		}
	}
	if size == 0 {
		// Cannot express this packing with an Odin bit_field; keep the exact size.
		fmt.eprintfln("skald: warning: cannot represent bitfields at byte offset %d (span %d); emitting raw bytes:", start_byte, span)
		for f in fields {
			if f.name != "" {
				fmt.eprintfln("  - %s", f.name)
			}
		}
		write_pad(b, indent, pad_n, span)
		cur_byte^ = start_byte + span
		return false, 0
	}
	signed := fields[0].signed
	ty := bitfield_backing_name(size, signed)
	write_indent(b, indent)
	strings.write_string(b, "using _: bit_field ")
	strings.write_string(b, ty)
	strings.write_string(b, " {\n")
	lead := start_bit - start_byte*8
	if lead > 0 {
		write_indent(b, indent + 1)
		strings.write_string(b, fmt.aprintf("_pad%d: %s | %d,\n", pad_n^ + 1, ty, lead))
		pad_n^ += 1
	}
	for f in fields {
		name := f.name
		if name == "" {
			pad_n^ += 1
			name = fmt.aprintf("_pad%d", pad_n^)
		}
		write_indent(b, indent + 1)
		strings.write_string(b, fmt.aprintf("%s: %s | %d,\n", odin_ident(name), ty, f.width))
	}
	write_indent(b, indent)
	strings.write_string(b, "},\n")
	if is_union {
		if start_byte + size > cur_byte^ {
			cur_byte^ = start_byte + size
		}
	} else {
		cur_byte^ = start_byte + size
	}
	return true, size
}

record_is_packed :: proc(c: libclang.Cursor) -> bool {
	children := collect_children(c)
	c_align := i64(libclang.Type_getAlignOf(libclang.getCursorType(c)))
	for ch in children {
		kind := libclang.getCursorKind(ch)
		if kind == .PackedAttr {
			return true
		}
		if kind == .FieldDecl && c_align > 0 {
			fa := i64(libclang.Type_getAlignOf(libclang.getCursorType(ch)))
			if fa > c_align {
				return true
			}
		}
	}
	return false
}

align_anchor_type :: proc(align: i64) -> string {
	switch align {
	case 2: return "u16"
	case 4: return "u32"
	case 8: return "u64"
	case 16: return "u128"
	}
	return ""
}

render_record_body :: proc(s: ^State, c: libclang.Cursor, indent: int) -> (body: string, packed: bool) {
	b := strings.builder_make()
	children := collect_children(c)
	is_union := libclang.getCursorKind(c) == .UnionDecl
	packed = record_is_packed(c)

	field_types := make(map[u32]bool)
	for ch in children {
		if libclang.getCursorKind(ch) == .FieldDecl && libclang.Cursor_isBitField(ch) == 0 {
			canon := libclang.getCanonicalType(libclang.getCursorType(ch))
			if canon.kind == .Record {
				decl := libclang.getTypeDeclaration(canon)
				if libclang.Cursor_isNull(decl) == 0 {
					field_types[libclang.hashCursor(decl)] = true
				}
			}
		}
	}

	pad_n := 0
	cur_byte: i64 = 0
	max_align: i64 = 1
	i := 0
	for i < len(children) {
		ch := children[i]
		kind := libclang.getCursorKind(ch)
		#partial switch kind {
		case .PackedAttr:
		case .FieldDecl:
			name := clang_str(libclang.getCursorSpelling(ch))
			if libclang.Cursor_isBitField(ch) != 0 {
				width := i64(libclang.getFieldDeclBitWidth(ch))
				off := i64(libclang.Cursor_getOffsetOfField(ch))
				if width <= 0 || off < 0 {
					i += 1
					continue
				}
				t := libclang.getCanonicalType(libclang.getCursorType(ch))
				decl_size := i64(libclang.Type_getSizeOf(t))
				group := make([dynamic]Bit_Field_Info)
				append(&group, Bit_Field_Info{name = name, offset = off, width = width, signed = is_signed_int_kind(t.kind)})
				end_bit := off + width
				j := i + 1
				for j < len(children) {
					nxt := children[j]
					if libclang.getCursorKind(nxt) != .FieldDecl || libclang.Cursor_isBitField(nxt) == 0 {
						break
					}
					nw := i64(libclang.getFieldDeclBitWidth(nxt))
					noff := i64(libclang.Cursor_getOffsetOfField(nxt))
					if nw <= 0 {
						break
					}
					if noff != end_bit {
						break
					}
					nt := libclang.getCanonicalType(libclang.getCursorType(nxt))
					if nsz := i64(libclang.Type_getSizeOf(nt)); nsz > decl_size {
						decl_size = nsz
					}
					nname := clang_str(libclang.getCursorSpelling(nxt))
					append(&group, Bit_Field_Info{name = nname, offset = noff, width = nw, signed = is_signed_int_kind(nt.kind)})
					end_bit += nw
					j += 1
				}
				_, bsize := write_bitfield_group(&b, indent, group[:], off, end_bit, decl_size, &pad_n, &cur_byte, is_union)
				if bsize > max_align {
					max_align = bsize
				}
				i = j
				continue
			}

			if name == "" {
				i += 1
				continue
			}
			t := libclang.getCursorType(ch)
			ty := render_type(s, t)
			if !is_union {
				off := i64(libclang.Cursor_getOffsetOfField(ch))
				target := off >= 0 ? off / 8 : cur_byte
				if target > cur_byte {
					write_pad(&b, indent, &pad_n, target - cur_byte)
					cur_byte = target
				}
			}
			write_indent(&b, indent)
			strings.write_string(&b, fmt.aprintf("%s: %s,\n", odin_ident(name), ty))
			size := i64(libclang.Type_getSizeOf(t))
			if align := i64(libclang.Type_getAlignOf(t)); align > max_align {
				max_align = align
			}
			if size > 0 {
				if is_union {
					if size > cur_byte {
						cur_byte = size
					}
				} else {
					cur_byte += size
				}
			}

		case .StructDecl, .UnionDecl:
			if field_types[libclang.hashCursor(ch)] {
				i += 1
				continue
			}
			if !is_union {
				rec_t := libclang.getCursorType(ch)
				align := i64(libclang.Type_getAlignOf(rec_t))
				if align < 1 {
					align = 1
				}
				target := (cur_byte + align - 1) / align * align
				if target > cur_byte {
					write_pad(&b, indent, &pad_n, target - cur_byte)
					cur_byte = target
				}
			}
			sub, sub_packed := render_record_body(s, ch, indent + 1)
			write_indent(&b, indent)
			if kind == .UnionDecl {
				strings.write_string(&b, "using _: struct #raw_union {\n")
			} else if sub_packed {
				strings.write_string(&b, "using _: struct #packed {\n")
			} else {
				strings.write_string(&b, "using _: struct {\n")
			}
			strings.write_string(&b, sub)
			write_indent(&b, indent)
			strings.write_string(&b, "},\n")
			rec_t := libclang.getCursorType(ch)
			size := i64(libclang.Type_getSizeOf(rec_t))
			if align := i64(libclang.Type_getAlignOf(rec_t)); align > max_align && !sub_packed {
				max_align = align
			}
			if size > 0 {
				if is_union {
					if size > cur_byte {
						cur_byte = size
					}
				} else {
					cur_byte += size
				}
			}

		case:
		}
		i += 1
	}

	if !is_union {
		total := i64(libclang.Type_getSizeOf(libclang.getCursorType(c)))
		if total > cur_byte {
			write_pad(&b, indent, &pad_n, total - cur_byte)
		}
		if !packed {
			c_align := i64(libclang.Type_getAlignOf(libclang.getCursorType(c)))
			if c_align > max_align {
				if at := align_anchor_type(c_align); at != "" {
					write_indent(&b, indent)
					strings.write_string(&b, fmt.aprintf("_align: [0]%s,\n", at))
				}
			}
		}
	}
	return strings.to_string(b), packed
}

render_anonymous_record :: proc(s: ^State, record: libclang.Cursor) -> string {
	kind := libclang.getCursorKind(record)
	body, packed := render_record_body(s, record, 1)
	header := "struct"
	if kind == .UnionDecl {
		header = "struct #raw_union"
	} else if packed {
		header = "struct #packed"
	}
	return strings.concatenate({header, " {\n", body, "}"})
}

// ---------------------------------------------------------------------------
// Declaration rendering
// ---------------------------------------------------------------------------

emit_to_types :: proc(s: ^State, text: string) {
	strings.write_string(&s.type_buf, text)
}

render_record_decl :: proc(s: ^State, c: libclang.Cursor, name: string) {
	kind := libclang.getCursorKind(c)
	body, packed := render_record_body(s, c, 1)
	header := "struct"
	if kind == .UnionDecl {
		header = "struct #raw_union"
	} else if packed {
		header = "struct #packed"
	}
	emit_to_types(s, strings.concatenate({name, " :: ", header, " {\n", body, "}\n\n"}))
}

render_enum_decl :: proc(s: ^State, d: ^Decl) {
	c := d.cursor
	it := libclang.getEnumDeclIntegerType(c)
	if it.kind == .Invalid {
		return
	}
	backing := render_type(s, it)
	signed := is_signed_int_kind(libclang.getCanonicalType(it).kind)
	b := strings.builder_make()
	named := d.name != ""
	if named {
		strings.write_string(&b, strings.concatenate({d.odin_name, " :: enum ", backing, " {\n"}))
	}
	visit_enum :: proc "c" (c: libclang.Cursor, parent: libclang.Cursor, data: rawptr) -> libclang.Child_Visit_Result {
		context = runtime.default_context()
		ctx := (^struct { b: ^strings.Builder, named, signed: bool })(data)
		if libclang.getCursorKind(c) != .EnumConstantDecl {
			return .Continue
		}
		name := clang_str(libclang.getCursorSpelling(c))
		if ctx.named {
			if ctx.signed {
				val := libclang.getEnumConstantDeclValue(c)
				strings.write_string(ctx.b, fmt.aprintf("\t%s = %d,\n", odin_ident(name), val))
			} else {
				val := libclang.getEnumConstantDeclUnsignedValue(c)
				strings.write_string(ctx.b, fmt.aprintf("\t%s = %d,\n", odin_ident(name), val))
			}
		} else {
			if ctx.signed {
				val := libclang.getEnumConstantDeclValue(c)
				strings.write_string(ctx.b, fmt.aprintf("%s :: %d\n\n", odin_ident(name), val))
			} else {
				val := libclang.getEnumConstantDeclUnsignedValue(c)
				strings.write_string(ctx.b, fmt.aprintf("%s :: %d\n\n", odin_ident(name), val))
			}
		}
		return .Continue
	}
	ctx := struct { b: ^strings.Builder, named, signed: bool }{
		b     = &b,
		named = named,
		signed = signed,
	}
	libclang.visitChildren(c, visit_enum, &ctx)
	if named {
		strings.write_string(&b, "}\n\n")
	}
	emit_to_types(s, strings.to_string(b))
}

render_typedef_decl :: proc(s: ^State, d: ^Decl) {
	c := d.cursor
	under := libclang.getTypedefDeclUnderlyingType(c)
	canon := libclang.getCanonicalType(under)

	// `typedef struct { ... } foo_t;` may arrive as a typedef in libclang even
	// when the record itself is anonymous.
	if canon.kind == .Record {
		rec := libclang.getTypeDeclaration(canon)
		rec_name := clang_str(libclang.getCursorSpelling(rec))
		if rec_name == "" || is_anonymous_record(rec, rec_name) || rec_name == d.name {
			render_record_decl(s, rec, d.odin_name)
			return
		}
	}
	if canon.kind == .Enum {
		en := libclang.getTypeDeclaration(canon)
		en_name := clang_str(libclang.getCursorSpelling(en))
		if en_name == "" || en_name == d.name {
			fake := d^
			fake.cursor = en
			render_enum_decl(s, &fake)
			return
		}
	}

	ty := render_type(s, under)
	if ty == d.name || ty == d.odin_name {
		return // alias onto itself, already emitted under this name
	}
	emit_to_types(s, fmt.aprintf("%s :: %s\n\n", d.odin_name, ty))
}

render_function_decl :: proc(s: ^State, d: ^Decl) {
	c := d.cursor
	b := &s.proc_buf
	fn_name := d.odin_name != "" ? d.odin_name : odin_ident(d.name)
	strings.write_string(b, "\t")
	if fn_name != d.name {
		strings.write_string(b, fmt.aprintf("@(link_name=\"%s\") ", d.name))
	}
	strings.write_string(b, fmt.aprintf("%s :: proc(", fn_name))
	n := int(libclang.Cursor_getNumArguments(c))
	for i in 0 ..< n {
		if i > 0 {
			strings.write_string(b, ", ")
		}
		arg := libclang.Cursor_getArgument(c, u32(i))
		pname := clang_str(libclang.getCursorSpelling(arg))
		if pname == "" {
			pname = fmt.aprintf("_%d", i)
		}
		pname = odin_ident(pname)
		// Parameters must not shadow package-level type names (e.g. a parameter
		// named `node` hides `node :: struct` for later parameters/return type).
		if s.used_names[pname] {
			pname = strings.concatenate({pname, "_"})
		}
		pt := libclang.getCursorType(arg)
		strings.write_string(b, fmt.aprintf("%s: %s", pname, render_param_type(s, pt)))
	}
	if libclang.isFunctionTypeVariadic(libclang.getCursorType(c)) != 0 {
		if n > 0 {
			strings.write_string(b, ", ")
		}
		strings.write_string(b, "#c_vararg _args: ..any")
	}
	strings.write_string(b, ")")

	ret := libclang.getCursorResultType(c)
	if ret.kind != .Void {
		strings.write_string(b, " -> ")
		strings.write_string(b, render_type(s, ret))
	}
	strings.write_string(b, " ---\n")
	s.fn_count += 1
}

process_decl :: proc(s: ^State, idx: int) {
	d := &s.decls[idx]
	if d.done {
		return
	}
	d.done = true
	switch d.kind {
	case .Typedef:
		render_typedef_decl(s, d)
	case .Record:
		if d.is_def {
			render_record_decl(s, d.cursor, d.odin_name)
		} else {
			emit_to_types(s, strings.concatenate({d.odin_name, " :: struct {}\n\n"}))
		}
	case .Enum:
		if d.is_def {
			render_enum_decl(s, d)
		}
	case .Function:
		render_function_decl(s, d)
	}
}

generate :: proc(tu: libclang.Translation_Unit, opts: Gen_Options) -> (string, bool) {
	s: State
	s.opts = opts
	s.by_usr = make(map[string]int)
	s.by_name = make(map[string]int)
	s.seen_skip = make(map[string]bool)
	s.type_buf = strings.builder_make()
	s.proc_buf = strings.builder_make()

	root := libclang.getTranslationUnitCursor(tu)
	libclang.visitChildren(root, collect_visit, &s)
	assign_names(&s)

	for d, idx in s.decls {
		if d.needed && !d.queued {
			s.decls[idx].queued = true
			append(&s.queue, idx)
		}
	}

	for s.qpos < len(s.queue) {
		idx := s.queue[s.qpos]
		s.qpos += 1
		process_decl(&s, idx)
	}

	out := strings.builder_make()
	strings.write_string(&out, "// Code generated by skald. DO NOT EDIT.\n")
	strings.write_string(&out, fmt.aprintf("// Source: %s\n\n", opts.header))
	strings.write_string(&out, fmt.aprintf("package %s\n\n", opts.package_name))
	strings.write_string(&out, "import c \"core:c\"\n\n")
	strings.write_string(&out, "_ :: c\n\n")
	strings.write_string(&out, strings.to_string(s.type_buf))

	if s.fn_count > 0 {
		strings.write_string(&out, "@(default_calling_convention=\"c\")\nforeign {\n")
		strings.write_string(&out, strings.to_string(s.proc_buf))
		strings.write_string(&out, "}\n\n")
	}

	if opts.verbose && len(s.skipped) > 0 {
		fmt.eprintfln("skald: skipped %d non-linkable declaration(s) (static inline / internal linkage):", len(s.skipped))
		for name in s.skipped {
			fmt.eprintfln("  - %s", name)
		}
	}
	if opts.verbose {
		fmt.eprintfln("skald: emitted %d decl(s) total (%d proc(s))", len(s.queue), s.fn_count)
	}
	return strings.to_string(out), true
}
