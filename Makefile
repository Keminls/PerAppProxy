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

# Version is injected by CI (tag name / run number + short sha).
VERSION           ?= 0.2.0-dev
BUILD_ID          ?= local

CC      := xcrun --sdk iphoneos clang
SOURCES := $(wildcard src/*.m) src/fishhook.c
OUTPUT  := build/PerAppProxy.dylib
BUILDINFO := build/PPPBuildInfo.h

CFLAGS := \
	-arch $(ARCH) \
	-dynamiclib \
	-isysroot "$(SDKROOT)" \
	-miphoneos-version-min=$(DEPLOYMENT_TARGET) \
	-Ibuild \
	-fobjc-arc \
	-fvisibility=hidden \
	-Wall -Wextra -Wno-unused-parameter -Wno-unused-command-line-argument \
	-framework Foundation -framework UIKit -framework CFNetwork \
	-framework AVFoundation -framework MobileCoreServices \
	-Wl,-install_name,@rpath/PerAppProxy.dylib \
	-Wl,-undefined,dynamic_lookup

.PHONY: all package verify clean

all: $(OUTPUT)

# Generated header avoids fragile shell quoting of -D"STRING" macros.
# No FORCE dependency: CI regenerates it once on a clean checkout, and a
# later `make verify` must NOT rewrite it with default values and rebuild
# the stable-name dylib with the wrong embedded version.
$(BUILDINFO):
	@mkdir -p build
	@printf '#define PPP_BUILD_VERSION @"%s"\n#define PPP_BUILD_ID @"%s"\n#define PPP_BUILD_VERSION_C "%s"\n#define PPP_BUILD_ID_C "%s"\n' \
		"$(VERSION)" "$(BUILD_ID)" "$(VERSION)" "$(BUILD_ID)" > $@
	@echo "==> version $(VERSION)+$(BUILD_ID)"

$(OUTPUT): $(SOURCES) $(BUILDINFO)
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
	@printf '%s\n' "$(VERSION)+$(BUILD_ID)" > build/pkg/VERSION.txt
	@(cd build/pkg && zip -qry ../PerAppProxy.zip .)
	@cp "$(OUTPUT)" "build/PerAppProxy-$(VERSION).dylib"
	@cp build/PerAppProxy.zip "build/PerAppProxy-$(VERSION).zip"
	@printf '%s\n' "$(VERSION)+$(BUILD_ID)" > build/VERSION.txt
	@echo "==> build/PerAppProxy.dylib  (stable name, import this)"
	@echo "==> build/PerAppProxy-$(VERSION).dylib"
	@echo "==> build/PerAppProxy.zip / build/PerAppProxy-$(VERSION).zip"
	@echo "==> build/VERSION.txt  ($(VERSION)+$(BUILD_ID))"

# Verify only inspects the artifact produced by `make package`; it must not
# rebuild, otherwise the stable-name dylib gets a different embedded version
# than the versioned copy.
verify:
	@test -f "$(OUTPUT)" || { echo "ERROR: $(OUTPUT) missing — run 'make package' first"; exit 1; }
	@file "$(OUTPUT)"
	@xcrun --sdk iphoneos otool -L "$(OUTPUT)" || true
	@echo "==> embedded version string:"
	@strings "$(OUTPUT)" | grep -m1 'PerAppProxy/' || echo "WARNING: version string not found"

clean:
	rm -rf build
