.PHONY: install install-standalone check-dupes sync-version test release-check

PYTHON := $(shell [ -x ./.venv/bin/python ] && echo ./.venv/bin/python || echo $$HOME/miniforge3/bin/python)

install:
	bash scripts/install_local.sh

install-standalone:
	bash scripts/install_local.sh --standalone

check-dupes:
	bash scripts/install_local.sh --check-dupes

sync-version:
	$(PYTHON) scripts/sync_version.py

test:
	$(PYTHON) -m pytest -q

release-check:
	$(PYTHON) scripts/sync_version.py --check
	$(PYTHON) scripts/verify_release_readiness.py
