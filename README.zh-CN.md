# ai-quality-review — AI 代码质量评审

[English](README.md) | 中文

基于 AI 语义理解的独立代码评审 CLI 工具。能发现静态分析工具容易漏掉的问题：错误的常量、失效的单例、缺失的鉴权校验、无测试保护的关键路径。

## 快速上手

```bash
# 安装
./install.sh

# 检查依赖
ai-quality-review check-deps

# 评审 diff（轻量模式）
git diff main...HEAD | ai-quality-review review

# 评审 PR 分支（深度档，两段式流水线）
ai-quality-review review --pr-branch feature/my-feature --config ai-quality-review.config.json
```

## 工作原理

提供 `--pr-branch` 时进入**深度档**，使用两段式流水线：

1. **Stage 1 — 侦测**：无标尺约束的全量扫描，高召回率，找出所有可疑问题。运行 `deep_ensemble_runs` 轮次，结果通过 Jaccard ≥ 0.85 去重合并。

2. **Stage 2 — 标准化**：将发现映射到 6 个维度，分配严重程度，过滤 Type-B 噪音（纯风格/lint 问题），输出带评分的 JSON。

不带 `--pr-branch` 时进入**轻量模式**，运行单阶段 ensemble，以各轮次最低分合并。

## 6 个评分维度

| 维度 | 评估内容 |
|---|---|
| `architecture` | 单例完整性、生命周期管理、框架边界 |
| `correctness` | 错误常量/装饰器、条件反转、状态机错误 |
| `naming` | 命名规范违规（需注入规则文件） |
| `boundary` | 缺失的空值检查、鉴权/所有权校验、并发竞态 |
| `duplication` | 语义重复：重造已有 util/hook |
| `testing` | 关键路径缺少测试覆盖 |

每个维度 0–5 分。未注入标尺文件的维度记为 N/A，不计入总分。

及格线：`ceil(possible_max × pass_rate)`（默认 70%）。

## 配置

```json
{
  "pass_rate": 0.7,
  "standards": {
    "context": ["AGENTS.md", "docs/code-review.md"],
    "dimension_map": {
      "naming": "docs/naming-rules.md",
      "testing": "docs/testing-guide.md"
    }
  }
}
```

配置文件自动从 `./ai-quality-review.config.json` 或 `~/.config/ai-quality-review/config.json` 加载，也可用 `--config FILE` 显式指定。

`standards` 中的路径均相对于 `--standards-root`（默认为当前目录）。

完整 schema 见 `schema/config.schema.json`，示例见 `examples/` 目录。

## 依赖

必须：`bash >= 4`、`python3 >= 3.9`、`jq`、`claude` CLI

可选：`codegraph`（启用后 Stage 1 支持深度符号分析）

## 退出码

| 退出码 | 含义 |
|---|---|
| 0 | PASS — 质量门禁通过 |
| 1 | WARNING — 未达标（评分报告输出到 stderr） |
| 2 | ERROR — 配置/调用问题 |

## CLI 参考

```
ai-quality-review review [options]
  --diff FILE            从 FILE 读取 diff（默认：stdin）
  --config FILE          指定配置文件
  --standards-root DIR   标尺文件路径的根目录
  --pr-branch BRANCH     要评审的分支（自动启用深度档）
  --pass-rate RATE       及格线比例 0.0–1.0（默认 0.7）
  --ensemble N           Stage1 ensemble 轮数（深度档）
  --mock-stage1 FILE     跳过 Stage1，使用 fixture（用于测试）

ai-quality-review check-deps          检查已安装的依赖
```

## License

MIT — 详见 [LICENSE](LICENSE)
