---
id: model.provider
kind: decision
status: active
owner: zigui
updated: 2026-12-30
code_refs:
  - build.zig
  - tools/build_autocode.zig
  - pkg/model_provider/src/ # 服务商目录、文件事务、凭据格式、发现和包内测试
  - examples/headless/provider.zig
  - app/autocode/features/model_services/ # 工作台服务、异步探测和无窗口用例测试
  - app/autocode/features/update_check.zig
  - app/autocode/host/git/git_avatar_fetch.zig
contract_refs:
  - wiki/active/contracts/dependencies.md
  - wiki/active/contracts/runtime.md
supersedes: []
verified_by: []
---

# 模型服务商目录：可单独消费，不启动工作台

Zig 0.17.1。通过 `b.dependency("zigui", options).module("zigui_model_provider")` 取得模块，按同名导入 [公开入口](../../../pkg/model_provider/src/root.zig)。替换原工作台私有装配，不保留旧名。模块只依赖 `zigui_base`、`zigui_net` 和 `zigui_secrets`，不依赖 UI、SQLite、外部 Agent 或 Kit。沿用本仓授权范围，未随提取新增第三方代码或单独再分发许可。

- AutoCode 用户需重新配置服务商、线路、模型与 Key。只使用 `model-providers.json` 当前格式，不探测、转换或覆盖旧 `providers.json`，不继承旧密钥。宿主传入目录；缺文件只返回禁用预设。当前文件损坏时拒绝写入，不当成空库。`mutateAtRevision` 在 `providers.lock` 下拒绝过期编辑，成功原子提交。`Snapshot` 独占 arena，字段借用到 `deinit`；只向视图投影不含凭据的数据。
- [选择契约](../../../pkg/model_provider/src/inventory/selection.zig)：宿主选定已启用的服务商、线路和聊天模型，提供授权后的 Key ID，不传凭据内容。缺 Key、全部停用、允许匿名是不同状态；不能借另一线路的 Key。只接受精确模型及同协议参考。限制优先于显式声明，声明优先于参考。报价按完整价表覆盖，不混合币种或把未填当免费；输出预算先从窗口预留。结果借用快照和报价，不能跨快照复用。
- `modelsUrl` 返回调用者释放的发现地址，并非推理根。宿主确认线路和授权范围后在工作线程调用 `discover`，传线程安全分配器和 `zigui_base.CancelToken`，用 `freeModels` 释放结果。取消或失败不提交候选。`seal` 和 `unseal` 返回调用者分配器持有的字节；明文使用后 `zero` 再释放。Windows 使用独立 DPAPI 用途 `zigui_model_provider.api_key` 及 Base64；其他平台不提供明文回退。
- 模型发现通过 [公共直连传输](net.direct.md) 接收成功响应，`crypt32` 由凭据模块链接。Provider 不再提供通用 GET。除发现外，[更新检查](../../../app/autocode/features/update_check.zig)访问固定发布元数据，[Git 头像](../../../app/autocode/host/git/git_avatar_fetch.zig)先请求提交元数据再按允许的图片来源下载。两者均不传模型密钥。[引擎安装](../../../app/autocode/agents/engines/manager.zig)走 `zigui_package_install`，不经过这个 GET 接口。

根目录 `zig build test-model-provider` 包含[包外用例](../../../examples/headless/provider.zig)，Windows 另含原生凭据和回环发现测试。单独在 `examples/headless` 运行 `zig build provider`。宿主入口为 `test-model-services`、`test-autocode-backend`、`test-agent-backends`、`test-autocode-update` 和 `test-autocode-version-control`。预取消检查不代表公网请求成功。
