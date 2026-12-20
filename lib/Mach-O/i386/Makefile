# Offline compatibility prediction for an i386 Mach-O app or install tree.
# This target builds and runs only Rosette's static auditor; it never launches
# any file from the inspected tree.

MACHO_STATIC_AUDIT_BIN := $(ZIG_OUT_DIR)/bin/rosette-macho-static-audit
MACHO_STATIC_AUDIT_REPORT_ROOT ?= $(ROOT_DIR)/.rosette/diagnostics/macho-static-analysis
TFC_ROOT ?=
ifeq ($(strip $(MACHO_AUDIT_ROOT)),)
MACHO_AUDIT_ROOT := $(TFC_ROOT)
endif

.PHONY: macho-static-audit tfc-static-audit tfc-debug-launch
ifeq ($(strip $(MACHO_AUDIT_ROOT)),)
macho-static-audit tfc-static-audit:
	@echo 'Set MACHO_AUDIT_ROOT to an app bundle or install directory.'; exit 2
else
macho-static-audit:
	@set -eu; \
	  $(ZIG_BUILD_ENV) zig build macho-static-audit -Doptimize=ReleaseFast; \
	  report="$(MACHO_STATIC_AUDIT_REPORT_ROOT)/$$(date -u +%Y%m%dT%H%M%SZ)"; \
	  mkdir -p "$$report"; \
	  "$(MACHO_STATIC_AUDIT_BIN)" "$(MACHO_AUDIT_ROOT)" "$$report"; \
	  printf 'Offline report: %s/report.md\n' "$$report"

tfc-static-audit: macho-static-audit
endif

# One deliberate, bounded TFC launch under Rosette's i386 Mach-O runtime.
# The harness hashes the guest images, captures a full diagnostic log, and
# terminates the same process if it remains open past the timeout. This does
# not launch the native hl_osx executable and never retries the game.
TFC_DEBUG_TIMEOUT ?= 90
ifeq ($(strip $(TFC_ROOT)),)
tfc-debug-launch:
	@set -eu; \
	  $(ZIG_BUILD_ENV) zig build macho-processor -Doptimize=ReleaseFast; \
	  python3 "$(ROOT_DIR)/tools/tfc_launch_diagnostics.py" --timeout-seconds "$(TFC_DEBUG_TIMEOUT)"
else
tfc-debug-launch:
	@set -eu; \
	  $(ZIG_BUILD_ENV) zig build macho-processor -Doptimize=ReleaseFast; \
	  python3 "$(ROOT_DIR)/tools/tfc_launch_diagnostics.py" --tfc-root "$(TFC_ROOT)" --timeout-seconds "$(TFC_DEBUG_TIMEOUT)"
endif
