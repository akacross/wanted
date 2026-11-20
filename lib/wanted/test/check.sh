#!/usr/bin/env bash
# Everything that can be checked without a game, for wanted. Run from anywhere:
#
#   ./lib/wanted/test/check.sh
#
# The logic lives in lib/akacross/test/check.sh so there is ONE copy of the
# native list and the audits to keep current. Only the per-mod facts live here.
#
# This file used to BE the logic. It was the only mod with a check script, and
# the moment four more wanted one, copying it would have meant five copies of
# the native list - and the copy that drifts is the copy that stops catching
# things. The stage that caught `uiM` is the stage worth keeping identical
# everywhere.
#
# EXEMPT: declared in DEPENDENCIES but deliberately not bound to a local by the
# entry - either a load side effect (it publishes globals rather than being
# called by name) or listed only so a missing file is reported by name at
# startup, with the module require()d directly where it is used.
EXEMPT=' bit colors extra_funcs ffi gkeys moonloader ' \
TESTS='lib/wanted/test/wanted_test.lua' \
exec "$(dirname "$0")/../../akacross/test/check.sh" wanted
