#pragma once

// Starts a process that only looks at its descriptors. Returns 1 if it got a copy
// of this one, 0 if not and -1 if it could not be started. Swift can't call fork.
int player_child_receives(int descriptor);
