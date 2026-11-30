# git_kit

A Dart library for Git object serialization and repository object storage. The
same `GitRepository` API can use either a pure-Dart loose-object backend or an
installed native `git` executable.

## Features

- Serialize Git blobs, trees, commits, and annotated tags.
- Initialize (with optional custom `initialBranch`) and open SHA-1 and SHA-256
  repositories.
- Write and read loose Git objects using interchangeable backends.
- Read packed objects in pure Dart, including base objects and OFS/REF deltas.
- Stream blob content into and out of a repository.
- Inspect history, ancestry, commit counts, and ahead/behind divergence.
- List, create, and delete branches, upstream tracking configs, and tags.
- Inspect worktrees on both backends, and add/remove linked worktrees via
  native Git.
- Configure and list remotes on both backends, and fetch/push via native Git.
- Use native Git when available, or store objects using Dart filesystem and zlib
  APIs without a Git executable.

## Getting started

Add `git_kit` as a dependency. The default backend is pure Dart, so no native
Git installation is required:

```dart
import 'dart:io';

import 'package:git_kit/git_kit.dart';

Future<void> main() async {
  final repository = await GitRepository.init(Directory('my_repo'));
  final blob = GitBlob.text('Hello, Git!\n');
  final id = await repository.writeObject(blob);
  final stored = await repository.readObject(id);

  print('$id: ${stored?.type}');
}
```

## Select the native Git backend

Pass `GitBackendType.native` to delegate repository initialization and object
I/O to the installed `git` command:

```dart
final repository = await GitRepository.init(
  Directory('my_repo'),
  backend: GitBackendType.native,
  initialBranch: 'main',
);
```

When you need a specialized Git command not yet modeled on `GitRepository`,
`NativeGitBackend.runGit(arguments)` provides a typed escape hatch that honors
`directory`, `executable`, and `commandTimeout` and throws
`GitProcessException` on failure or timeout.

`GitRepository.open(directory, backend: ...)` opens an existing repository and
searches parent directories when called below the repository root.

## Repository layouts

Both backends can open standard worktrees with a `.git` directory or a `.git`
file pointing to the Git directory, including linked worktrees that use a
`commondir` file. Bare repositories can be opened when the supplied directory is
the bare repository root. `GitRepository.init` currently creates a non-bare
worktree repository. The pure-Dart backend honors `GIT_OBJECT_DIRECTORY` as
its primary object store and follows `objects/info/alternates` files, including
relative paths (resolved against the containing object directory). A
`DartGitBackend` can also receive an explicit `objectDirectory`; writes always
remain in the primary store. `GIT_DIR` and `GIT_ALTERNATE_OBJECT_DIRECTORIES`
environment overrides are not handled by the pure-Dart backend.

Both backends also expose `getConfig(key)` and `setConfig(key, value)` for local
repository configuration. The pure-Dart backend preserves unrelated config
lines and supports standard sections, quoted subsections, and common quoted-value
escapes; it retains but does not evaluate includes. Configuration changes are
not currently synchronized across concurrent pure-Dart writers.

Use `readTypedObject(id)` or `requireTypedObject(id)` to decode stored content
into a `GitBlob`, `GitTree`, `GitCommit`, or `GitTag`; both validate object IDs
and reject malformed or lossy representations. The typed commit/tag models do
not yet preserve extension headers such as signatures, and tags without a tagger
are not currently supported.

Use `readCommit`/`requireCommit`, `readTree`/`requireTree`, and
`readBlob`/`requireBlob` for typed object access. `readCommitTree` gets a
commit's root tree, and `readCommitPath` resolves slash-separated paths within
that snapshot. `walkHistory` starts at HEAD by default and traverses all parents
in deterministic depth-first parent order; `firstParentOnly` limits traversal to
the first parent, and `limit` caps the number of returned commits. For common
graph queries without loading full commit lists into memory, use
`isAncestor(ancestor, descendant)`, `commitCount(from: ..., firstParentOnly: ...)`,
and `commitsAheadBehind(local, remote)` (returning `GitAheadBehind`).

Repository operations expose typed `GitException` subclasses. Use
`GitRepositoryNotFoundException`, `GitObjectNotFoundException`,
`GitObjectFormatException`, `GitIndexFormatException`,
`GitIndexLockException`, `GitWorktreeConflictException`,
`GitReferenceConflictException`, `GitReferenceFormatException`,
`GitReferenceNotFoundException`, `GitRemoteNotFoundException`,
`GitRemoteConflictException`, `GitOperationNotSupportedException`,
`UnsupportedGitFormatException`, and `GitProcessException` to handle common
failures. `readObject` returns `null` for an absent object; `requireObject`
throws `GitObjectNotFoundException` instead.

## Index

`readIndex()` reads the index file, returning an empty `GitIndex` when it is
absent; `writeIndex(index)` atomically replaces it using `index.lock`. The codec
supports SHA-1 and SHA-256 index versions 2, 3, and 4, including staged entries
and cached stat fields. Unknown optional extensions (uppercase signatures) are
preserved;
unknown required extensions (lowercase signatures), split indexes, and paths
that are not valid UTF-8 are not supported. Index parsing and writing do not
perform staging or working-tree updates.

## Staging

`stage(path)` adds or updates a relative worktree path in the index; staging a
missing path records its deletion, and staging a directory recurses without
following symlinks. `unstage(path)` restores the path from HEAD, or removes it
from the index if it was newly added. Regular files, executable bits (when
`core.filemode` is enabled), and symlinks are supported. Absolute paths,
traversal or non-normalized paths, symlinked parent directories, bare
repositories, and submodule staging are rejected or unsupported. These methods
update the index only; they do not create commits or modify working-tree files.
Use `writeIndexTree()` to write nested tree objects from the staged index entries
(rejecting unresolved conflicts) before calling `createCommit(...)`. See
`example/git_kit_example.dart` for a complete end-to-end workflow.

Ignore handling supports `.gitignore` files at the worktree root and nested
directories, plus `.git/info/exclude`. Supported patterns include `*`, `?`,
`**`, character classes, directory-only and root-anchored patterns, and `!`
negation. This is a practical subset of Git's ignore syntax; global excludes,
quoted trailing spaces, and some edge cases in Git's pattern rules are not
implemented. Ignored untracked files are omitted from status and directory
staging; tracked files remain visible and stageable even if a rule matches them.
Checkout separately checks destination collisions so an ignored untracked file
is never overwritten.

`checkout(commitId)` checks out a commit with detached HEAD;
`checkoutBranch(name)` attaches HEAD to a local branch. `reset(commitId)` moves
the currently checked-out branch using an expected-old ref update. These
operations refuse to proceed if status reports staged, unstaged, conflicted, or
untracked paths. Ignored files do not appear in status, but checkout preflight
still protects ignored untracked destination files. On Unix, checkout applies
regular/executable permissions using the system `chmod` command; Windows does
not expose Git executable bits through this API. Checkout rejects submodules and
file/directory path collisions.

`status()` returns `GitStatus` entries with separate staged and unstaged
`GitStatusChange` values for added, modified, deleted, renamed, type-changed,
untracked, or conflicted paths. Staged rename detection matches identical object
IDs and modes. Ignore rules are applied, but filesystem metadata shortcuts are
not, so status reads and hashes working-tree file contents.

## Diffs

`diffTrees(oldTreeId, newTreeId)` and `diffCommits(oldCommitId, newCommitId)`
compare snapshots. `diffIndex()` compares the index to HEAD (or an explicit
`baseCommitId`), and `diffWorktree()` compares the index to the working tree.
The latter excludes untracked files by default; pass `includeUntracked: true` to
include non-ignored untracked paths. Index diffs reject unresolved conflicts.

A `GitDiff` contains sorted `GitDiffEntry` records with path, change kind, object
IDs, file modes, and old/new bytes, so diffs currently materialize changed file
contents in memory. `isBinary` uses a NUL-byte heuristic.
`toPatch()` generates a unified full-file replacement patch for valid UTF-8 text;
it does not generate minimal contextual hunks. Binary files, symlinks, gitlinks,
non-regular modes, mode changes, and paths with control characters are unsupported
by patch serialization; `toPatch()` throws `UnsupportedError` for these cases.

`applyPatch(patch, reverse: ...)` applies this library's generated patch format
to the worktree without staging it. It verifies every preimage before writing,
rejects unsafe paths and symlink parents, and supports reverse application. It
does not support arbitrary Git patch features such as multiple hunks, renames,
fuzz, or mode changes.

## Merge planning

`mergeBase(first, second)` returns a deterministic nearest common ancestor, or
`null` for unrelated histories. If candidates tie, the implementation compares
combined parent distance, then maximum distance, then object ID. `planMerge(ours,
theirs)` performs a non-mutating path-level three-way merge from that base. A
change made on only one side is selected; differing changes to the same path are
returned in `GitMergeResult.conflicts`, with base/ours/theirs entries. File/
directory collisions are also reported as conflicts.

This first merge implementation does not merge text within a file, create a
merge commit, or modify the index/worktree. Unrelated histories are rejected by
`planMerge`; callers decide how to resolve conflicts and persist a result.

`planCherryPick(commitId)` and `planRevert(commitId)` use the first-parent change
and plan it onto HEAD (or an explicit `ontoCommitId`). They are also non-mutating
plans; root commits and merge commits are rejected because a mainline parent must
be selected explicitly. The caller remains responsible for creating the resulting
commit and updating refs/worktree.

## Direct refs

`readRef`, `createRef`, `updateRef`, and `deleteRef` operate on fully qualified
names such as `refs/heads/topic`. Ref creation/update uses lock files in pure
Dart and Git's `update-ref` compare-and-swap behavior in the native backend.
`updateRef`/`deleteRef` accept an `expectedOld` ID to reject stale updates.
`createCommit(commit, updateRef: ...)` validates the referenced tree and parent
commits before writing. Without `updateRef`, it only stores the commit object;
with a ref and no `expectedOld`, it creates that ref only if absent. Supplying
`expectedOld` compare-and-swaps an existing ref. A failed ref update may leave an
unreachable commit object, as is normal in Git. `resolveRef(name)` follows
symbolic refs. `readHead()` returns a `GitHead` that
identifies an attached, unborn, or detached HEAD; use `setHeadSymbolic(target)`
to attach HEAD or `setHeadDetached(id)` to detach it. `readRef` remains a
low-level direct-ref read and does not follow symbolic refs. `listBranches()`
and `listTags()` return `GitNamedRef` entries with short names. Branch creation
requires a commit and defaults to the current HEAD; deleting the checked-out
branch is rejected. Tags may be lightweight, or annotated when both a tagger
and message are supplied. For annotated tags, the listed ID is the tag-object ID.
Pure Dart currently reads and lists loose refs only; native Git also sees refs
stored in pack files. The pure-Dart backend does not maintain reflogs. The native
backend delegates ref changes to Git, so reflog behavior follows the repository's
Git configuration.

Both backends support SHA-1 and SHA-256 repositories. `GitObject.id` remains a
SHA-1 compatibility accessor; use `idFor(algorithm)` to calculate a model's ID
for another format, or use the ID returned by repository writes. SHA-256
initialization through the native backend requires an installed Git version
that supports `--object-format=sha256`. The pure-Dart backend reads version 2
pack indexes and version 2/3 packfiles for both hash algorithms, including
OFS_DELTA and REF_DELTA. Pack reads still load packfiles and expanded objects
fully into memory. `readBlobStream()` streams loose blobs from the primary or
alternate object directories and verifies their hash when fully consumed; packed
blobs use the buffered reader fallback. `writeBlobStream()` incrementally hashes
and compresses a loose blob. The native backend streams blob data through Git
subprocess pipes. `repack()` delegates to `git repack -a -d`, and
`garbageCollect()` delegates to `git gc`; both throw
`GitOperationNotSupportedException` with the pure-Dart backend. Garbage
collection follows Git's normal behavior and may eventually prune unreachable
objects.

## Remotes and transport

Both backends support local remote configuration and inspection: `listRemotes()`,
`getRemote(name)`, `addRemote(name, url, pushUrl: ..., fetchRefspecs: ...)`,
`setRemoteUrl(name, url)`, `setRemotePushUrl(name, pushUrl)`,
`removeRemote(name)`, and `listRemoteBranches(remote: ...)`. `addRemote`
configures Git's default fetch refspec `+refs/heads/*:refs/remotes/<name>/*`
unless explicit `fetchRefspecs` are supplied, and throws
`GitRemoteConflictException` if the remote already exists. `setRemoteUrl` and
`setRemotePushUrl` throw `GitRemoteNotFoundException` when the remote is absent;
passing `null` to `setRemotePushUrl` clears `remote.<name>.pushurl`.
`removeRemote` removes the `[remote "<name>"]` config section and its
remote-tracking refs (loose refs only in the pure-Dart backend).
`listRemoteBranches` excludes symbolic `HEAD` pointers such as
`refs/remotes/origin/HEAD`. Use `remoteDefaultBranch(remote)` to read the
default branch short name from `refs/remotes/<remote>/HEAD`,
`setBranchUpstream(branch, remote: ..., mergeRef: ...)` to configure
`branch.<name>.remote` and `branch.<name>.merge`, and `branchTracking(branch)`
to inspect the resolved tracking ref and `GitAheadBehind` counts.

## Worktrees

Both backends support `isSecondaryWorktree()` and `listWorktrees()`, returning
`GitWorktree` entries for the primary worktree (or bare repository) and all
linked worktrees registered under `<commondir>/worktrees` (including their
`HEAD`, lock state, and prunable status). Creating and removing linked
worktrees with `addWorktree(path, branch: ..., commitId: ..., createBranch: ...)`
and `removeWorktree(path, force: ...)` delegate to native Git and throw
`GitOperationNotSupportedException` on the pure-Dart backend.

Pure-Dart network and wire-protocol transport is explicitly out of scope:
packfile writing, Git protocol negotiation, SSH/TLS, and credential management
are delegated to native Git. `fetch(...)` and `push(...)` throw
`GitOperationNotSupportedException` with the pure-Dart backend.

When using `GitBackendType.native`, `fetch` and `push` delegate to `git fetch`
and `git push` and support the transport protocols provided by the installed Git
executable: local filesystem paths, `file://`, `http://`, `https://`, `ssh://`,
and SCP-style SSH (`user@host:path`). `fetch` supports custom `refspecs`,
`prune`, and `tags`; `push` supports custom `refspecs`, `force`, `tags`, and
`delete`. Authentication delegates to native Git's configured mechanisms (for
example `credential.helper`, `.netrc`, `http.extraHeader`, SSH keys /
`ssh-agent`, and `GIT_SSH_COMMAND`). Interactive terminal prompts are disabled
with `GIT_TERMINAL_PROMPT=0` so missing or invalid credentials fail promptly
with `GitProcessException` instead of blocking on standard input.

## Backend semantics and compatibility

`GitRepository` provides the same high-level API on both `GitBackendType.dart`
and `GitBackendType.native`. Operations fall into three categories:

| Category | Operations | Semantics |
| --- | --- | --- |
| **Identical across both backends** | `init` (including `initialBranch`), `open`, SHA-1 & SHA-256 object R/W, typed object parsing, packfile reading, `readIndex`/`writeIndex`, `stage`/`unstage`/`writeIndexTree`, `status`, `checkout`/`checkoutBranch`/`reset`, `diff*`/`toPatch`/`applyPatch`, `mergeBase`/`planMerge`/`planCherryPick`/`planRevert`, loose refs & `HEAD`, `listBranches`/`createBranch`/`deleteBranch`, `branchTracking`/`setBranchUpstream`/`remoteDefaultBranch`, `isSecondaryWorktree`/`listWorktrees`, `listTags`/`createTag`/`deleteTag`, `createCommit` CAS, `walkHistory`/`isAncestor`/`commitCount`/`commitsAheadBehind`, local `getConfig`/`setConfig`, remote CRUD (`listRemotes`/`getRemote`/`addRemote`/`setRemoteUrl`/`setRemotePushUrl`/`removeRemote`/`listRemoteBranches`) | Must produce the same repository state, validation errors, and typed `GitException` subclasses on both backends. |
| **Native-only** | `repack()`, `garbageCollect()`, `fetch()`, `push()`, `addWorktree()`, `removeWorktree()`, `NativeGitBackend.runGit()` | Delegated to the native `git` executable; repository methods throw `GitOperationNotSupportedException` on `GitBackendType.dart`. |
| **Documented backend differences** | Packed refs, reflogs, config includes, blob read streaming, Git env overrides | Native Git reads packed refs, honors repository reflog config, evaluates config includes, and uses subprocess pipes for blob streaming. Pure Dart reads/lists loose refs only, does not write reflogs or evaluate config includes, streams loose blobs with a buffered fallback for packed blobs, and supports `GIT_OBJECT_DIRECTORY` (and `DartGitBackend.objectDirectory`) plus `objects/info/alternates` rather than `GIT_DIR` / `GIT_ALTERNATE_OBJECT_DIRECTORIES`. |

## Platform support

`git_kit` targets the **Dart VM (`dart:io`)** on:

- **Linux** (tested in CI)
- **Windows** (tested in CI)
- **macOS** (supported via the same Unix semantics; no hosted macOS runner in CI)

Web/browser targets are not supported because the library relies on `dart:io`
filesystem, zlib, and process APIs.

Platform-specific notes:
- **Executable file modes**: On Linux and macOS, `stage()` preserves executable
  bits when `core.filemode` is enabled and `checkout()` sets `644`/`755` via
  `chmod --`. On Windows, `core.filemode` is treated as disabled and regular
  files use mode `100644`.
- **Line endings**: `core.autocrlf` and `.gitattributes` text filters are not
  applied by `git_kit`; working-tree files are hashed and written as raw bytes.
- **Symbolic links**: Symlink staging and checkout are supported on platforms
  where symbolic link creation is permitted; symlinked parent directories inside
  a worktree are rejected on all platforms.
- **Native Git versions**: `GitBackendType.native` targets Git **2.20+** for
  SHA-1 repositories, **2.28+** when passing `initialBranch` to
  `GitRepository.init`, and **2.29+** for SHA-256 (`--object-format=sha256`).
  CI validates interoperability fixtures across Ubuntu stock Git releases and
  latest Git.

## Async I/O, timeouts, and resource cleanup

- **Subprocess timeouts**: Pass `commandTimeout` to `GitRepository.init`,
  `GitRepository.open`, or `NativeGitBackend(directory: ..., commandTimeout: ...)`
  to bound each native `git` command. When a timeout expires, the subprocess is
  terminated and a `GitProcessException` is thrown with `timedOut == true`.
- **Stream cancellation**: Canceling a `readBlobStream` subscription early
  closes the underlying loose-object file handle (pure Dart) or kills the
  `git cat-file` child process and drains its pipes (native Git).
- **Atomic writes and cleanup**: Loose objects, streamed blobs, index updates,
  and loose ref updates write to unique temporary or `.lock` files and clean
  them up in `finally` blocks if an error occurs mid-write.

## Security considerations

Treat untrusted Git repositories and externally supplied paths with care:

- **Prefer the pure-Dart backend for untrusted repositories**: Running native
  `git` commands (`GitBackendType.native`) inside an untrusted repository can
  cause Git itself to honor dangerous repository configuration keys such as
  `core.fsmonitor`, `core.sshCommand`, `core.hooksPath`, `credential.helper`,
  `filter.*`, or `diff.external`. `DartGitBackend` never executes hooks,
  filters, or external commands configured in `.git/config`.
- **Path traversal and symlink defenses**: Worktree operations (`stage`,
  `unstage`, `checkout`, `applyPatch`) reject absolute paths, `..` / `.`
  segments, NUL bytes, Windows drive prefixes, `.git` internal paths, and
  symlinked parent directories so writes cannot escape the repository worktree.
  Native Git commands pass `--` / `--end-of-options` before user-controlled
  ref names, config keys, remote names, URLs, and paths to prevent argument
  injection.
- **Memory and resource limits**: Packfile reads, delta application, zlib
  decompression, and in-memory diffs materialize object contents in memory.
  When processing untrusted repositories, enforce process-level memory limits
  and/or inspect object sizes carefully to guard against zip bombs or
  pathological delta chains.
- **Credentials and transport**: Native `fetch`/`push` run with
  `GIT_TERMINAL_PROMPT=0` so missing credentials fail immediately rather than
  hanging on stdin. Avoid embedding secrets directly in remote URLs (which are
  stored in `.git/config` and may appear in error messages); prefer native Git
  credential helpers or SSH keys instead.

## Benchmarks

Run the reproducible local benchmark harness with the pure-Dart backend:

```sh
dart run tool/benchmark.dart
```

The defaults write/read 1,000 unique blobs and traverse a 1,000-commit linear
history in temporary repositories. Configure workload sizes with
`--objects=COUNT`, `--payload-bytes=COUNT`, and `--commits=COUNT`. To measure the
native backend, pass `--backend=native` (Git must be installed); for example:

```sh
dart run tool/benchmark.dart --backend=native --objects=100 --commits=200
```

Fixture generation is excluded from timings. Reads and history traversal use
warm object caches, so these results are comparative local measurements, not
cold-storage performance claims or test thresholds.
