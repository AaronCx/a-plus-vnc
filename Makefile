# Everything CI runs, on this machine. swift test needs Xcode's toolchain,
# not the command line tools alone.
export DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer
JOBS ?= 4

.PHONY: check rules test test-release

check: rules test test-release

rules:
	scripts/check-package.sh

test:
	swift test -j $(JOBS)

test-release:
	swift test -c release -Xswiftc -enable-testing -j $(JOBS)
