#!/usr/bin/env bash
# Rebuild the whole offline pack. Needs network. ~10 min.
set -euo pipefail
cd "$(dirname "$0")/.."
PY=.venv/bin/python
$PY tools/fetch_fema.py
$PY tools/fetch_elev.py
$PY tools/validate_elev.py
$PY tools/fetch_outline.py
$PY tools/fetch_live.py
$PY tools/fetch_national.py
$PY tools/make_manifest.py
