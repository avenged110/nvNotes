#!/bin/zsh
# Copyright © 2026 avenged110.
# SPDX-License-Identifier: GPL-3.0-only
#
# Builds and runs the nvNotes regression tests.
#
#   Tests/run-tests.sh            run everything
#   Tests/run-tests.sh Markdown   run only the tests whose name contains "Markdown"
#
# There is no XCTest target. The app's own sources (nvNotes/*.swift, exactly the files the
# Xcode target compiles) are built into a library with testing enabled, and the files in
# Tests/ are linked against it, so the tests exercise the real code rather than copies.
#
# Scratch files are generated under Tests/Scratch/ and replaced on every run; they are
# left in place afterwards so a failure can be inspected. Nothing outside the project
# folder is read or written, with two exceptions the run cleans up after itself: a
# throwaway defaults domain named after the test binary, and the notes the delete tests
# move to the Trash.

set -euo pipefail

root="${0:A:h:h}"
build="$root/Tests/.build"
mkdir -p "$build"

# The same language settings as the app target (see the project's build settings).
flags=(
  -swift-version 6
  -strict-memory-safety
  -enable-upcoming-feature ExistentialAny
  -enable-upcoming-feature MemberImportVisibility
  -Onone
  -suppress-warnings
)

# Rebuilt only when an app source is newer than the library.
library="$build/libnvNotes.dylib"
needs_build=1
if [[ -f "$library" ]]; then
  needs_build=0
  for source in "$root"/nvNotes/*.swift; do
    if [[ "$source" -nt "$library" ]]; then needs_build=1; break; fi
  done
fi
if (( needs_build )); then
  echo "Building nvNotes sources…"
  xcrun swiftc "${flags[@]}" -parse-as-library -enable-testing \
    -module-name nvNotes -emit-module -emit-module-path "$build/nvNotes.swiftmodule" \
    -emit-library -o "$library" "$root"/nvNotes/*.swift
fi

echo "Building tests…"
xcrun swiftc "${flags[@]}" -parse-as-library -I "$build" -L "$build" -lnvNotes \
  -Xlinker -rpath -Xlinker "$build" \
  -o "$build/nvNotesTests" "$root"/Tests/*.swift

run_status=0
"$build/nvNotesTests" "$root/Tests/Scratch" "$@" || run_status=$?

# The throwaway defaults domain the store tests used. The runner empties it; this removes
# the file the preferences daemon may still leave behind for it.
defaults delete nvNotesTests >/dev/null 2>&1 || true
rm -f "$HOME/Library/Preferences/nvNotesTests.plist"

exit $run_status
