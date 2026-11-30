# dart_git implementation roadmap

This checklist tracks the work toward a practical Git library with interchangeable
native-Git and pure-Dart backends. “Complete” means implemented and covered by
tests in this repository; it does not imply full Git compatibility.

## Current foundation

- [x] Serialize Git blob, tree, commit, and annotated-tag objects.
- [x] Initialize and open SHA-1 and SHA-256 repositories.
- [x] Write and read loose objects through the pure-Dart backend.
- [x] Write and read loose objects through the native `git` backend.
- [x] Verify basic object interoperability between both backends.
- [x] Document the current API and known limitations.

## P0 — Make the repository core dependable

- [x] Define and document supported repository layouts: `.git` directories,
      `.git` files/linked worktrees, bare repository roots, and repository
      discovery from nested paths.
- [x] Add local repository configuration reading/writing and preserve existing
      config during initialization.
- [x] Add typed errors for invalid repositories, missing required objects,
      unsupported formats, malformed objects, and native Git process failures.
- [x] Parse stored objects into typed `GitBlob`, `GitTree`, `GitCommit`, and
      `GitTag` instances, with malformed-object validation and round-trip tests.
- [x] Test malformed/corrupt loose objects, missing IDs, binary data, empty
      objects, repeated writes, and concurrent writes.
- [x] Make native-backend tests portable when Git is not installed by explicitly
      skipping Git-dependent coverage with a reported reason.
- [x] Verify interoperability with the locally installed Git using generated
      worktree and bare repositories, commits/tags, and quoted/subsection config.

## P1 — Refs and commit workflow

- [x] Read, create, update, and delete loose refs safely using lock files and
      expected-old checks.
- [x] Resolve symbolic refs and `HEAD`; support unborn branches and detached
      HEAD.
- [x] Add branch and tag listing/creation/deletion APIs.
- [x] Add reflog support or document that reflogs are not maintained by the
      pure-Dart backend.
- [x] Create commits and update refs with compare-and-swap/lock-file semantics.
- [x] Add history traversal, parent lookup, and commit/tree/blob navigation.
- [x] Add tests for invalid ref names, concurrent ref updates, and commit graphs.

## P1 — Index and working tree

- [x] Read and write the Git index format, including version and extension
      handling.
- [x] Add staging/unstaging operations and file mode handling.
- [x] Compare the index, working tree, and HEAD to report status.
- [x] Add checkout/reset operations with safeguards against overwriting user
      changes.
- [x] Handle symlinks, executable bits, ignored files, and path normalization.
- [x] Add tests for clean/modified/added/deleted/renamed files and platform
      differences.

## P2 — Diffs and higher-level operations

- [x] Produce tree/index/worktree diffs, including binary file detection.
- [x] Add patch generation and application.
- [x] Add merge-base and a documented first version of merge/conflict handling.
- [x] Add non-mutating cherry-pick/revert planning APIs; commit/ref updates remain
      caller-managed.

## P2 — Object database compatibility and performance

- [x] Read SHA-1 and SHA-256 packfiles (versions 2/3) and v2 index files in the
      pure-Dart backend, including OFS_DELTA and REF_DELTA resolution.
- [x] Delegate pack writing/repacking and garbage collection to native Git;
      the pure-Dart backend reports these operations as unsupported.
- [x] Support `GIT_OBJECT_DIRECTORY`, explicit pure-Dart object-directory
      overrides, and recursive `objects/info/alternates` lookup.
- [x] Add blob streaming APIs; pure-Dart reads stream loose objects and use a
      buffered fallback for packed objects.
- [x] Add SHA-256 repository support throughout IDs, object serialization,
      native command handling, and repository format detection.
- [x] Benchmark object reads/writes and large repository traversal.

## P2 — Remotes and transport

- [x] Add remote configuration and remote listing across both backends.
- [x] Delegate fetch/push transport to native Git; the pure-Dart backend reports
      these operations as unsupported.
- [x] Decide that pure-Dart transport is out of scope; document supported
      native protocols and non-interactive authentication behavior.
- [x] Add tests using local bare repositories (SHA-1 and SHA-256) and a
      controlled local HTTP fixture with open and authenticated endpoints.

## P3 — Public API, quality, and release

- [ ] Decide which operations must have identical semantics across backends and
      document any native-only capabilities.
- [ ] Add API examples and integration tests for common flows: init, stage,
      commit, branch, checkout, status, and history.
- [ ] Add platform support documentation and test supported operating systems.
- [ ] Review async I/O, cancellation, subprocess timeouts, and resource cleanup.
- [ ] Add CI for formatting, analysis, tests, and native-backend tests.
- [ ] Run native interoperability fixtures across supported Git versions.
- [ ] Review package metadata, changelog, versioning, and pub.dev readiness.
- [ ] Document security considerations for untrusted repositories and paths.
