#pragma once

// Starts a process that only looks at its descriptors. Returns 1 if it got a copy
// of this one, 0 if not and -1 if it could not be started. Swift can't call fork.
int player_child_receives(int descriptor);

// Locks and consumes holder. Returns 1 if probe acquired the same lock while
// the child was alive, 0 if it was still held, or -1 on error.
int player_lock_after_close(int holder, int probe);
