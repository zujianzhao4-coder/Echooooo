.PHONY: install install-standalone check-dupes sync-version test doctor release-check

PYTHON := $(shell if [ -x ./.venv/bin/python ]; then echo ./.venv/bin/python; elif [ -x "$$HOME/miniforge3/bin/python" ]; then echo "$$HOME/miniforge3/bin/python"; else command -v python3 || echo python; fi)

install:
	bash scripts/install_local.sh

install-standalone:
	bash scripts/install_local.sh --standalone

check-dupes:
	bash scripts/install_local.sh --check-dupes

sync-version:
	$(PYTHON) scripts/sync_version.py

doctor:
	$(PYTHON) scripts/doctor.py

test:
	$(PYTHON) -m pytest -q

release-check:
	$(PYTHON) scripts/sync_version.py --check
	$(PYTHON) scripts/verify_release_readiness.py
