# App 与 Pkg 分层图

两张图描述**目标边界**，不表示现有代码已全部迁移。当前实现见[概要设计](../02-概要设计.md)。箭头表示源码依赖方向，不表示运行时调用顺序。

## 1. App：前后端分离

```mermaid
flowchart TB
    Root["组合根 · main.zig<br/>装配实现、注入资源、管理生命周期"]

    subgraph Frontend["前端 · 可替换"]
        Shell["表现层 · shell/<br/>布局、导航、焦点、草稿与确认"]
    end

    Contract["用例契约 · 不依赖 UI<br/>命令、查询、只读快照、结构化结果"]

    subgraph Backend["后端 · features/&lt;功能&gt;/"]
        UseCases["应用用例<br/>编排业务流程、任务、取消与事务"]
        Domain["领域<br/>业务状态与不变量"]
        Ports["用例声明的端口<br/>存储、凭据、网络等能力契约"]
        Adapters["基础设施适配<br/>JSON / SQLite、DPAPI、HTTP、外部进程"]

        UseCases --> Domain
        UseCases --> Ports
        Adapters -->|实现| Ports
    end

    Root --> Shell
    Root --> UseCases
    Root --> Adapters
    Shell -->|只消费契约| Contract
    UseCases -->|实现| Contract
```

默认同进程、不同构建模块。模型服务里，UI 只展示删除入口、二次确认并发送命令；能否删除最后一条线路由后端校验。前端可替换后端来测交互，后端不链接 UI 即可测同一条业务规则。详见[前后端分离规范](../../wiki/active/zigui/engineering.md#前后端分离通过用例契约交互)。

## 2. Pkg：七类职责

```mermaid
flowchart TB
    subgraph Packages["pkg · 公共能力"]
        L7["7 · 集成 SDK<br/>插件接口、ABI 与版本契约 · ext_sdk"]
        L6["6 · 组合组件<br/>可嵌入的完整交互 · components/model_services_view"]
        L5["5 · UI 基础与原子控件<br/>窗口、布局、输入、无障碍 · ui"]
        L4["4 · 专用引擎<br/>SVG 渲染、WASM 执行、3D 建模 · svg / wasm / forma"]
        L3["3 · 系统能力<br/>HTTP、进程、数据库 · net / proc / db"]
        L2["2 · 数据与格式<br/>文本结构、解析与编码 · text / markdown / toml"]
        L1["1 · 基础<br/>日志、取消与任务协调 · base"]

        L6 -->|使用原子控件| L5
        L5 -->|UI 使用 SVG| L4
        L5 --> L1
        L3 -->|net 使用取消等能力| L1
    end
```

数字用于索引职责，不是目录前缀或必经调用链；图中只画代表性依赖。应用按需导入公开模块，`pkg` 不反向依赖 `app`，`pkg/ui` 不依赖组合组件。各组件独立导出，不设全量组件入口。详见[公共包职责](../../wiki/active/zigui/engineering.md#公共包七类职责)与[组件准入规则](../../wiki/active/zigui/engineering.md#公共组件与能力晋升)。
