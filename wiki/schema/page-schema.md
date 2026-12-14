# Wiki page schema

An active page starts with front matter. Keep its `id` stable when moving or renaming the file.

```yaml
---
id: contracts.runtime
kind: contract
status: active
owner: ecosystem
updated: 2026-12-14
code_refs:
  - build.zig
  - examples/ecosystem/src/ # optional composition adapters
contract_refs:
  - docs/archive/ecosystem/14-Zig应用生态统一规划设计.md
supersedes: []
verified_by: []
---
```

- Pages in `active/` require the fields shown above except `verified_by`. Use `active` for current contracts and `draft` for proposals. IDs use letters, digits, `.`, `_`, and `-` and must be unique. Use the date the page was checked against implementation for `updated`.
- `code_refs` and `contract_refs` use repository-relative paths. Add an inline purpose comment for a directory in `code_refs`. Inline Markdown links resolve from the containing page and can refer to files elsewhere in the same repository.
- List fields accept one item per line or an inline list. Write an empty list as `[]`. `verified_by` lists known Git commit hashes. Add one only with verification evidence.
- An archive snapshot can keep its original body. When using front matter in `archive/`, include `id` and a status of `archived` or `deprecated`. The replacement page lists the old ID under `supersedes`. The archived page lists the replacement ID under `replaced_by`.
- Add each current page to the index with a local link. Mark a link to an archive page in the index with `(historical)`. Append log headings as `## [YYYY-MM-DD] <operation> | <id>`.

Run `zig-wiki check` from the repository root to validate the index, paths and page metadata.
