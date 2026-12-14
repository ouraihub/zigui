# LLM Wiki Maintenance Protocol

## Source of truth

- Current code and passing tests are behavior evidence.
- `wiki/active/` contains current contracts and design.
- `wiki/archive/` contains superseded pages and is not a current contract.
- `wiki/sources/` is immutable input; never rewrite it.
- Keep [source summaries](source-summary.md) in `wiki/summaries/`, separate from inputs and active contracts. Record evidence and confidence for each inference.
- `wiki/index.md` is the content index; `wiki/log.md` is append-only history.

## Before changing code

1. Read `wiki/index.md`.
2. Read active pages whose `code_refs` match the target paths.
3. Read the current task and relevant decisions.
4. Do not treat archive pages as current behavior.

## After changing code

1. Capture the fixed code range in `.zig-release/plan.json` when this is a release change.
2. Run `zig-wiki impact --diff <base>..<head>` or `zig-wiki report --release-plan .zig-release/plan.json` when installed.
3. Classify affected pages as `confirmed`, `stale`, `conflict`, or `unknown`.
4. Update only active pages. Add a decision when a contract or boundary changes.
5. Run `zig-wiki check`.
6. Append a concise entry to `wiki/log.md` with the commit and verification command.

## Commit contract

Use the repository commit protocol: `type(scope): subject`, followed by `why`, `what`, `contract`, `Change-Class`, `Docs-Impact`, `Release-Note`, `Affected`, and actual `Verification` trailers.

## Never

- Invent test or release results.
- Delete historical pages; archive them with `supersedes`/`replaced_by` metadata.
- Modify `wiki/sources/`.
- Treat a changelog preview as architecture evidence.
- Commit caches, binaries, user data, logs, SDKs, or generated release artifacts.
