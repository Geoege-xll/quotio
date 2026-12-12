# Scripts

QuotioPlus has two self-contained build entrypoints.

- `build_and_run.sh` builds Debug and asks only the previous Debug instance from this checkout to quit. If another copy with the same bundle identifier is running, the script stops and leaves it open. The `--verify` flag checks the executable path of the running build. Other options include `--debug`, `--logs` and `--telemetry`.
- `build_dmg.sh`: build a Release archive, verify the bundled proxy, and create ZIP and DMG artifacts. Pass `--distribution` to require Developer ID signing, notarization, stapling, and Gatekeeper validation.

`build_and_run.sh` respects the Xcode signing configuration. To sign local Debug builds with an Apple Development certificate, copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` and set `DEVELOPMENT_TEAM` to your Apple team ID.

The one-time `publish_and_replace.sh` command for 1.1.2 is retired. It exits with an error before making changes. See the [release guide](../RELEASE.md) for publishing.

## CPA 协议定向测试

`OpenAIProtocolRoutingTests` 默认从 QuotioPlus 安装目录的 `proxy/upstream/current/CLIProxyAPI` 读取当前可执行文件。测试会核实实际版本，使用私有临时目录、合成凭据和仅允许回环访问的独立 CPA 进程。未安装兼容程序或缺少 `sandbox-exec` 时，真实协议用例会报错。

如需指定其他版本，请将下方路径换为可信的 CPA 8.x 可执行文件绝对路径。也可以通过 `TEST_RUNNER_QUOTIO_CPA_FIXTURE_ROOT` 指定已存在的临时父目录。

```bash
TEST_RUNNER_QUOTIO_CPA_TEST_BINARY="/absolute/path/to/CLIProxyAPI" \
  xcodebuild test -scheme QuotioPlus -only-testing:QuotioPlusTests/OpenAIProtocolRoutingTests
```

## Release builds

To build a local release, run

```bash
./scripts/build_dmg.sh
```

When the complete Apple credential set is present, the release workflow enables distribution mode to notarize the artifacts. Without those secrets it builds ad-hoc artifacts, so forks do not need the upstream signing credentials. A partially configured credential set fails instead of silently publishing unsigned artifacts.

Run the distribution path locally with:

```bash
NOTARYTOOL_KEYCHAIN_PROFILE=quotio-notarization \
SPARKLE_PUBLIC_ED_KEY=... \
SPARKLE_PRIVATE_KEY=... \
  ./scripts/build_dmg.sh --version 1.2.3 --distribution --generate-appcast
```

`SIGNING_IDENTITY` defaults to `Developer ID Application`. Set it to the certificate's SHA-1 hash when more than one matching identity is installed. See `RELEASE.md` for credential setup.

应用发行仓库在 `Config/Updates.xcconfig` 统一配置。Sparkle 公钥通过该文件或构建参数 `SPARKLE_PUBLIC_ED_KEY` 提供，CI 使用同名 Repository Variable；私钥仍由 `SPARKLE_PRIVATE_KEY` Secret 提供。公钥缺失时，普通本地构建可以运行并打开自有发布页；生成 appcast 的发布构建必须具有配套公私钥，脚本会验证签名后再生成 appcast。不要填写上游公钥。

本地启动脚本从构建后的 Info.plist 读取 Bundle ID，日志筛选会自动跟随新身份 `com.app.george.quotioplus`。

自 1.0.0（构建 74）重打包起，发布目标统一为 macOS 15.0+、Apple Silicon（arm64）。归档脚本显式指定架构，并在封装前验证主可执行文件的切片、Mach-O 最低版本和 Info.plist 安装要求。

Sparkle 2.8 不具备硬件架构过滤，因此新的稳定／测试包分别使用 `arm64`／`arm64-beta` 通道，客户端允许集合与之匹配。appcast 从真实产物写入三段最低系统版本；旧客户端不会自动获得不能运行的新架构包。旧 Apple Silicon 安装需手动安装本次包一次。公私钥未配置时仍沿用发布页手动更新。
