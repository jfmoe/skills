---
name: update-xcode-skills
description: 手动触发，从当前 Xcode 导出并更新项目的 Xcode Agent Skills，清理已移除的旧项并保留项目自定义 skill。
disable-model-invocation: true
---

# 更新项目 Xcode Skills

使用本 skill 目录下的 `scripts/sync.sh` 从当前激活的 Xcode 导出 Agent Skills 并同步到项目（完整选项见 `scripts/sync.sh --help`）。

## 步骤

1. **确定参数**：按用户要求决定目标目录和同步范围。
   - 未指定目录时省略 `--dir`，由脚本按顺序自动探测：已有 `.xcode-skills-manifest` 的目录 → `.agents/skills` → `.claude/skills` → 默认新建 `.agents/skills`。
   - 未指定范围时默认全量同步；用户要求仅更新项目里已选保留的 skill 时传 `--existing-only`，指定具体名称时传 `--skill <name>`（可重复），要求先看差异时传 `--dry-run`。
2. **执行同步**：以项目根目录为 `--project` 运行 `scripts/sync.sh`。
   - 脚本失败并提示找不到 `xcrun agent` 时，把输出的 `xcode-select -p` 与 Xcode 版本报给用户，请对方在 **Xcode → Settings → Locations → Command Line Tools** 切换到 Xcode 27+ 后重试。
3. **确认未追踪目录**：若输出包含 `Untracked`（项目首次建立 `.xcode-skills-manifest` 前目标目录里已有不在本次导出中的目录），保留这些目录不动，在汇报中列出并请用户确认其中是否有旧版 Xcode 改名残留（如 `uikit-app-modernization`）需要删除。
4. **汇报结果**：基于脚本输出汇报当前 Xcode 版本、目标目录，以及新增、更新、无变化、移除与保留未动的 skill 清单。改动留在工作区供用户审阅，除非用户明确要求，否则不执行 `git commit`。

## 完成标准

- 目标目录中 `.xcode-skills-manifest` 列出的每个 skill 都存在对应的 `SKILL.md`（`--dry-run` 除外）。
- 所有非 Xcode 管理的项目自有 skill 保持原样。
- 已向用户列出本次 Xcode 版本及各项变更明细；存在 `Untracked` 目录时已明确请用户确认。
