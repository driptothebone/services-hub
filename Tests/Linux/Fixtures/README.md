Linux scanner fixtures: a fake `/proc` tree (`proc/`) with this
user's sockets, processes and cgroups, built by `LinuxScannerTests` into a
scratch copy (symlinks for `fd/` and `exe` are created there, never committed).
