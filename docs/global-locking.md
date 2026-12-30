# Host-wide command locking

AXON allows one state-changing CLI command at a time on the operator's
machine, across all projects and environments. If a second command tries to
write, it exits with status 75 before it starts work. Wait for the running
command to finish and retry. A pipeline holds one lock across its steps.

Status, health, logs, config validation and read-only context operations can
run concurrently. A dry run of a mutating command still takes the lock.
Listing or reading contexts does not initialize context storage.

## Scope and recovery

The dispatcher opens `/tmp/axon-global.lock` on descriptor 9 and takes an
exclusive, nonblocking advisory lock with `flock` (Linux) or `lockf` (macOS).
The kernel releases the lock when the last holder closes its descriptor,
including on process exit. **Leave the file in place.** Deleting it can let
another command lock a different file while the first command is still running.

The path is intended for a single operator account. AXON refuses symlinks,
non-regular files and files owned by another user. If it cannot open the file,
check ownership and permissions while no commands are running.

This lock only coordinates AXON CLI invocations on one machine. Separate
operator machines, direct scripts and manual Docker or SSH commands can still
change the same remote deployment. Coordinate those operations separately.

## Primary Sources

- [Apple `lockf(1)` source and manual](https://github.com/apple-oss-distributions/shell_cmds/blob/main/lockf/lockf.1): command wrapping, BSD `flock(2)` semantics, `-k`, timeout behavior, and `EX_TEMPFAIL`.
- [Apple `flock(2)` manual](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/flock.2.html): advisory exclusive locks and blocking/nonblocking behavior.
- [util-linux `flock(1)` manual source](https://github.com/util-linux/util-linux/blob/master/sys-utils/flock.1.adoc): shell wrapper, nonblocking and timeout modes, automatic release, and NFS/CIFS warnings.
- [Linux `flock(2)` manual](https://man7.org/linux/man-pages/man2/flock.2.html): open-file-description ownership, release on last close, advisory semantics, and network-filesystem caveats.
