## 0.2.0

### Added
- Support custom `initialBranch` on `GitRepository.init` and
  `GitBackend.initialize` (validated across both pure-Dart and native Git
  backends).
- Add commit graph & ancestry helpers on `GitRepository`: `isAncestor()`,
  `commitCount(from: ..., firstParentOnly: ...)`, and
  `commitsAheadBehind(local, remote)` returning `GitAheadBehind`.
- Add upstream tracking & remote default branch APIs on `GitRepository`:
  `branchTracking(branch)` (returning `GitBranchTracking`),
  `setBranchUpstream(branch, remote: ..., mergeRef: ...)`, and
  `remoteDefaultBranch(remote)`.
- Add worktree inspection & management APIs: `GitWorktree`,
  `isSecondaryWorktree()`, and `listWorktrees()` across both backends, plus
  native-Git `addWorktree()` and `removeWorktree()`.
- Expose `NativeGitBackend.runGit()` as a typed escape hatch for invoking
  arbitrary Git commands with `directory`, `executable`, `commandTimeout`, and
  `GitProcessException` handling.
- Add value equality (`==`, `hashCode`, `toString`) to `GitHead`.

## 0.1.1

- Update package `repository` and `issue_tracker` metadata to point to
  `https://github.com/nguyenthang1597/git_kit`.

## 0.1.0

Initial pre-1.0 release of `git_kit`.

### Core & Objects
- Serialize and parse typed `GitBlob`, `GitTree`, `GitCommit`, and `GitTag`
  objects for SHA-1 and SHA-256 repositories.
- Support standard `.git` directories, `.git` files / linked worktrees
  (`commondir`), bare repositories, and parent-directory discovery.
- Expose a sealed `GitException` hierarchy for repository, object, index,
  reference, worktree, remote, format, unsupported-operation, and subprocess
  errors.

### Storage & Backends
- Provide interchangeable `DartGitBackend` (pure Dart, default) and
  `NativeGitBackend` (delegated to `git`) implementations behind
  `GitRepository`.
- Read SHA-1 and SHA-256 packfiles (v2/v3) and v2 pack indexes in pure Dart,
  including `OFS_DELTA` and `REF_DELTA` resolution, `GIT_OBJECT_DIRECTORY`,
  explicit object-directory overrides, and recursive `objects/info/alternates`.
- Stream blob reads and writes (`readBlobStream`, `writeBlobStream`) with
  early-cancellation and error resource cleanup.
- Support optional subprocess timeouts (`commandTimeout`) on
  `NativeGitBackend` and `GitRepository.init` / `GitRepository.open`.
- Delegate `repack()` and `garbageCollect()` to native Git.

### Refs, Index, Worktree, Diffs & Remotes
- Safe loose-ref CRUD, symbolic ref & `HEAD` resolution (attached, unborn,
  detached), branch and tag APIs, commit creation with compare-and-swap, and
  deterministic history traversal.
- Git index v2/v3/v4 codec, atomic `index.lock` writes, `stage()`, `unstage()`,
  `writeIndexTree()`, `status()`, `checkout()`, `checkoutBranch()`, `reset()`,
  and `.gitignore` / `.git/info/exclude` matching.
- Tree/commit/index/worktree diffs with binary detection, unified text patch
  generation and application, `mergeBase()`, `planMerge()`,
  `planCherryPick()`, and `planRevert()`.
- Remote CRUD and remote-tracking branch listing on both backends, with
  non-interactive `fetch()` and `push()` delegated to native Git.
