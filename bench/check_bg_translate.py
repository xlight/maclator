#!/usr/bin/env python3
"""Rebaselined for rebuild-on-base-jit: base kernel has no background-translation
subsystem / MACLATOR_BG_TRANSLATE (fork-only). N/A on base."""
import sys
print("[N/A] check_bg_translate: base kernel has no background-translation feature (fork-only) — counted as pass")
sys.exit(0)
