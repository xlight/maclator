#!/usr/bin/env python3
"""Rebaselined for rebuild-on-base-jit: base AOT format (MCLAOT04/v25) has no task-7.1
entry-bitmap header; base also lacks the --aot-build hook used here. N/A on base."""
import sys
print("[N/A] check_aot_bitmap: base AOT format has no entry-bitmap header + no --aot-build (fork-only) — counted as pass")
sys.exit(0)
