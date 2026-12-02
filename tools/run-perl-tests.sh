#!/usr/bin/env bash
# Copies the plugin and the tests into a unique folder (~/audiocd-test.XXXXXX) on the server and runs them;
# the folder is deleted at the end, so parallel runs do not step on each other.
# The live plugin and Lyrion are not touched.
# LMS -I paths are not given to prove: CPAN/Test::More from LMS is old and would shadow the system one.
# Tests that need Slim::* use t/lib/LMSBoot.pm (a separate perl process with the LMS paths).
# Usage: tools/run-perl-tests.sh [t/NN-name.t]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

REMOTE="$(ssh -o BatchMode=yes lyrion 'mktemp -d ~/audiocd-test.XXXXXX')"
cleanup() { ssh -o BatchMode=yes lyrion "rm -rf '$REMOTE'" || true; }
trap cleanup EXIT

ssh -o BatchMode=yes lyrion "mkdir -p '$REMOTE/lib/Plugins' '$REMOTE/t'"
scp -q -r "$ROOT/src/AudioCD" "lyrion:$REMOTE/lib/Plugins/"
scp -q "$ROOT"/tests/perl/*.t "lyrion:$REMOTE/t/"
if [ -d "$ROOT/tests/perl/lib" ]; then
    scp -q -r "$ROOT/tests/perl/lib" "lyrion:$REMOTE/t/"
fi
if [ -d "$ROOT/tests/fixtures" ]; then
    scp -q -r "$ROOT/tests/fixtures" "lyrion:$REMOTE/t/"
fi
if [ -d "$ROOT/packaging" ]; then
    scp -q -r "$ROOT/packaging" "lyrion:$REMOTE/"
fi
if [ -d "$ROOT/system" ]; then
    scp -q -r "$ROOT/system" "lyrion:$REMOTE/"
fi
ssh -o BatchMode=yes lyrion "cd '$REMOTE' && prove -r -I lib ${1:-t}"
