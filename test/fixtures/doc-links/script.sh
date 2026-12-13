#!/bin/sh
# SPDX-FileCopyrightText: 2026 Andre Ziviani
# SPDX-License-Identifier: GPL-2.0-or-later
cp README.md "$T/"
echo see GUIDE.md, "Not a title either" # a code line, not a comment
# The comment line below is a reference, and it is bad:
# GUIDE.md, "A comment title that is gone"
