---
name: vps-ssh
description: 仅手动调用，连接个人 SSH 主机（dmit / gcp-tw / cheap_server）并按远端运维规则执行任务。
disable-model-invocation: true
argument-hint: "<dmit | gcp-tw | cheap_server> [任务说明]"
---

# VPS SSH

手动连接个人 SSH 主机并按远端规则执行已授权任务。

## 主机清单

| Host Alias | 说明 | 远端规则路径 | 主机差异 |
| --- | --- | --- | --- |
| `dmit` | DMIT VPS | `$HOME/AGENTS.md` | — |
| `gcp-tw` | GCP 台湾 AI 边缘节点（`ai-edge-tw`） | `$HOME/AGENTS.md` | 读完规则后先执行 `./scripts/status.sh` |
| `cheap_server` | Cheap Server VPS（`107.174.90.215`） | `/root/AGENTS.md` | 关注 `systemctl --user status cliproxyapi`；未给具体任务时先确认再操作 |

## 流程

1. **确认主机**：从请求中确定唯一目标 `Host Alias`；未指明或有歧义时先询问用户，不猜测主机。
2. **先读远端规则**：先只读取对应主机的远端规则文件：

```bash
ssh <host> 'cat <远端规则路径>'
```

3. **再执行任务**：收到并阅读完整输出后，再单独发起 SSH 调用，按远端规则与主机差异完成用户已授权的任务。规则缺失或不可读时，先报告情况再继续。
4. **连接故障**：登录失败时用 `ssh -vv <host>` 诊断；若为 host key 冲突，先与用户确认再执行 `ssh-keygen -R <host>`（`cheap_server` 同步清理 `107.174.90.215`）后重试。
