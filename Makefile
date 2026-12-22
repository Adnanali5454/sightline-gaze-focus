# Sightline build. Works with the Command Line Tools alone (no Xcode needed).
#
#   make            privacy check, tests, and a signed build/Sightline.app
#   make test       run the unit and replay tests
#   make install    build, sign, copy to /Applications, relaunch
#   make run        relaunch the installed app
#   make check      privacy gate only
#   make signing    create the local signing identity (idempotent; done automatically by `make app`)
#   make reset-permissions   forget Camera/Accessibility grants (debugging)
#   make cpu        average CPU of the running app over 60 s
#   make clean

APP_NAME    := Sightline
BUILD_DIR   := build
APP         := $(BUILD_DIR)/$(APP_NAME).app

# Swift Testing ships with the Command Line Tools but SwiftPM only finds it when these flags are
# passed globally (target-level flags make `swift test` silently run zero tests). This CLT install also
# ships _Testing_Foundation without its module, so cross-import overlays are disabled for test builds.
# None of this is needed with Xcode.
CLT_FW      := /Library/Developer/CommandLineTools/Library/Developer/Frameworks
# Toolchain: use Xcode when it is installed, even if xcode-select points at the Command Line Tools. The macOS 27
# Command Line Tools ship a SwiftUI whose @State macro needs a plugin only Xcode has, so without Xcode we build
# against the macOS 26 SDK, which the same tools include.
XCODE       := $(wildcard /Applications/Xcode.app)
CLT_SDK26   := $(wildcard /Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk)
ifneq ($(XCODE),)
export DEVELOPER_DIR ?= $(XCODE)/Contents/Developer
else ifneq ($(CLT_SDK26),)
export SDKROOT ?= $(CLT_SDK26)
endif
TEST_FLAGS  := $(if $(XCODE),,-Xswiftc -F -Xswiftc $(CLT_FW) -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays -Xlinker -F -Xlinker $(CLT_FW) -Xlinker -rpath -Xlinker $(CLT_FW))

.PHONY: all build test app install run check signing reset-permissions cpu clean

all: check test app

build:
	swift build -c release --product $(APP_NAME)

# Fails if the tests fail OR if no tests ran at all.
test:
	@mkdir -p .build; set -o pipefail; swift test $(TEST_FLAGS) 2>&1 | tee .build/test.log | tail -n 60; \
	status=$$?; \
	if [ $$status -ne 0 ]; then echo "error: tests failed"; exit $$status; fi; \
	if ! grep -Eq "Test run with [1-9][0-9]* tests?.* passed" .build/test.log; then \
		echo "error: no tests ran (see .build/test.log)"; exit 1; fi

app: check signing
	scripts/bundle.sh

install: app
	scripts/install.sh

run:
	scripts/install.sh --relaunch-only

check:
	scripts/check-privacy.sh

signing:
	scripts/setup-signing.sh

reset-permissions:
	scripts/reset-permissions.sh

cpu:
	scripts/measure-cpu.sh 60

clean:
	rm -rf .build $(BUILD_DIR)
