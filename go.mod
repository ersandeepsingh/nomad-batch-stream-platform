module github.com/ersandeepsingh/nomad-batch-stream-platform

// This is the MINIMUM language version, not the toolchain pin. Service images
// build with GO_VERSION from versions.env (1.26.7); a developer machine only
// needs something recent enough to compile the source. Pinning 1.26.7 here
// would force every contributor's toolchain to match exactly or trigger an
// automatic toolchain download, which buys nothing.
go 1.23
