ODIN ?= odin
UNAME_S := $(shell uname -s)

ifeq ($(UNAME_S),Darwin)
LLVM_LIB ?= $(shell xcrun --find clang 2>/dev/null | sed 's|/bin/clang$$|/lib|')
LDFLAGS := -L$(LLVM_LIB) -Wl,-rpath,$(LLVM_LIB)
else
LLVM_LIB ?= $(shell llvm-config-21 --libdir 2>/dev/null || llvm-config --libdir 2>/dev/null || echo /usr/lib/llvm-21/lib)
LDFLAGS := -L$(LLVM_LIB)
endif

skald: src
	$(ODIN) build src -out:skald -extra-linker-flags:"$(LDFLAGS)"

clean:
	rm -f skald

.PHONY: clean
