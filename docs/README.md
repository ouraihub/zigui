# Zigui 与 AutoCode：系统现状

**Zigui 是一组可单独引用的 Zig 模块，AutoCode 是用它们构建的 Windows 桌面工作台。** 如果只想做一个原生界面，可以从 [计数器](../examples/counter.zig) 开始，不必构建编辑器或安装 Portico。

| 你想了解什么 | 阅读入口 |
|---|---|
| 哪些功能能用，哪些仍有限制？ | [产品需求与能力边界](01-产品需求.md) |
| 打开工作区后，界面、文件扫描和后台服务怎样配合？ | [概要设计](02-概要设计.md) |
| 输入、绘制、异步结果和资源释放怎样实现？ | [详细设计](03-详细设计.md) |
| 如何修改、测试和打包？ | [工程规范](05-工程规范.md) · [运行与排障](../README.md) |

## 当前交付形态

- Windows x64，Zig 0.17.1。工作台使用 Win32、DirectWrite 和 D3D11，GPU 不可用时可用 CPU 绘制。离屏截图不等于真实窗口验证。
- `scripts/build-app.bat` 是正式打包入口。工作台位于 `dist/autocode.exe`。语言服务器、调试器和 Agent 引擎按需要另行配置。
- 桌面应用可独立使用。需要本地 HTTP 服务时，参见[组合示例](../examples/ecosystem/README.md)，两个框架没有互相导入。

## 深入阅读

[通用 AI 框架规划](topics/ai/01-需求评审与计划.md)：`zigui_model_provider`、`zigui_ai` 与 `zigui_agent` 已可[独立使用](../examples/headless/)。参见[进程内工具分派及审批](../wiki/active/decisions/agent.dispatch.md)、[复用边界](topics/ai/07-跨项目能力盘点与复用方案.md)及[迁移与回退条件](topics/ai/08-统一重构与兼容迁移方案.md)。

[专题设计](topics/)解释特定功能的方案，[产品任务](tasks/04-实施任务列表.md)区分实现与验收。[Wiki](../wiki/index.md)维护可追溯的契约与决策。旧计划、逐轮过程和报告只在[历史归档](archive/)查阅，不作为当前功能说明。
