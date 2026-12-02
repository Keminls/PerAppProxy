# PerAppProxy - standalone arm64 iOS dylib
#
# Compiles directly with Xcode's clang instead of Theos/Logos on purpose:
#   * no CydiaSubstrate / libhooker / ElleKit dependency
#   * works with TrollFools (iOS 16.6.1) AND LiveContainer TweakLoader (iOS 27)
#   * fully reproducible on a GitHub Actions macOS runner
#
# You do NOT need a Mac locally. `make` runs in CI (macos-15).

SDKROOT           ?= $(shell xcrun --sdk iphoneos --show-sdk-path)
DEPLOYMENT_TARGET ?= 15.0
ARCH              ?= arm64

CC      := xcrun --sdk iphoneos clang
SOURCES := $(wildcard src/*.m) src/fishhook.c
OUTPUT  := build/PerAppProxy.dylib

CFLAGS := \
	-arch $(ARCH) \
	-dynamiclib \
	-isysroot "$(SDKROOT)" \
	-miphoneos-version-min=$(DEPLOYMENT_TARGET) \
	-fobjc-arc \
	-fvisibility=hidden \
	-Wall -Wextra -Wno-unused-parameter -Wno-unused-command-line-argument \
	-framework Foundation -framework UIKit -framework CFNetwork \
	-Wl,-install_name,@rpath/PerAppProxy.dylib \
	-Wl,-undefined,dynamic_lookup

.PHONY: all package verify clean

all: $(OUTPUT)

$(OUTPUT): $(SOURCES)
	@mkdir -p build
	$(CC) $(CFLAGS) $(SOURCES) -o $(OUTPUT)
	@if command -v ldid >/dev/null 2>&1; then \
		ldid -S "$(OUTPUT)" && echo "==> ad-hoc signed"; \
	else \
		echo "==> ldid not found; TrollFools / LiveContainer will re-sign on import"; \
	fi

package: all
	@rm -rf build/pkg && mkdir -p build/pkg
	@cp "$(OUTPUT)" build/pkg/PerAppProxy.dylib
	@(cd build/pkg && zip -qry ../PerAppProxy.zip PerAppProxy.dylib)
	@echo "==> build/PerAppProxy.dylib"
	@echo "==> build/PerAppProxy.zip  (import into TrollFools / LiveContainer Tweaks)"

verify: all
	@file "$(OUTPUT)"
	@xcrun --sdk iphoneos otool -L "$(OUTPUT)" || true

clean:
	rm -rf build
