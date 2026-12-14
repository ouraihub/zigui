# Wiki 健康巡检

每轮知识库变更结束时执行；持续维护期间每周至少保留一轮。由维护者从项目根手动运行，报告与评审记录放在 Wiki 外的 `docs/archive/wiki-health/YYYY-MM-DD/`，同日按 `01`、`02` 递增。不要覆盖上轮或把报告当成现行合同。

## 采集

先创建日期目录，在已配置 `zig-wiki` 的终端执行（示例为 PowerShell）：

```powershell
$dir = 'docs/archive/wiki-health/' + (Get-Date -Format yyyy-MM-dd)
New-Item -ItemType Directory -Force $dir | Out-Null
$round = '01'  # 同日已有报告时换下一个编号
zig-wiki report --format json --output "$dir/$round.json"
$LASTEXITCODE
```

- `0`：无阻塞，仍需读提示。`1`：保留含阻塞项的报告，不因异常重新覆盖。`2`：输入或输出失败，不拿旧文件冒充本轮。
- 全量报告不带 `--diff`。若需判断某次代码变更，另存固定范围的 `--diff base..head` 报告；不要把不同范围的 `affected_pages`、`missing_docs` 当作同口径趋势。
- 日志记录版本、范围和报告位置。未提交的工作树要说明与上轮的差异。历史、来源与活动页仅供读取，不从报告自动修订。

## 比较与复核

保留两份原始 JSON。按类别、路径、原因、严重性和置信度比较新增与消失项，行号只用于定位。同一问题出现多次时同时比较条数。以下示例用 `jq` 对比相邻两轮，按实际路径替换文件名：

```sh
jq -s '
  def findings:
    [to_entries[] | select(.value | type == "array") | .key as $section
     | .value[] | [$section,.path,.detail,.severity,.confidence]]
    | sort | group_by(.) | map({finding: .[0], count: length});
  if length != 2 or .[0].diff != .[1].diff then error("need two reports with the same scope")
  else (.[0] | findings) as $a | (.[1] | findings) as $b
    | {files:map(.files), blocking:map(.blocking), added_or_changed:($b-$a), removed_or_changed:($a-$b)}
  end' docs/archive/wiki-health/2026-12-14/01.json docs/archive/wiki-health/2026-12-14/02.json
```

1. 检查 `broken_links`、`invalid_metadata`、`stale_code_refs` 和 `orphans`。另查缺失交叉链接：从索引逐页核对依赖、决策和消费者，列出只有索引入链的活动页。它们是复核候选，不等于孤儿。片段锚点须另查。
2. `conflicts` 检查替代关系，不能证明正文一致。对照同一主题的合同、版本与适用范围，记录冲突证据；无法判断时提交人工确认，不自动选一边。
3. 分开列出 `unverified`、`recommendations` 和阻塞项。不得用当前 HEAD 批量补验证记录。
4. 在日期目录新增 `stale-report.md`，写明两轮输入、退出码、差异、正文抽查、缺失链接候选、处置依据和待确认项。同日后续比较加轮次后缀，保留旧摘要。
