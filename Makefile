ODIN ?= odin
LLVM_LIB ?= $(shell llvm-config-21 --libdir 2>/dev/null || llvm-config --libdir 2>/dev/null || echo /usr/lib/llvm-21/lib)

skald: src
	$(ODIN) build src -out:skald -extra-linker-flags:-L$(LLVM_LIB)

clean:
	rm -f skald

.PHONY: clean
