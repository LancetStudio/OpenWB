# Security Policy / 安全政策

## Reporting a Vulnerability / 报告安全漏洞

Please report suspected security vulnerabilities privately to **`support@lancet.studio`** instead of opening a public GitHub issue. Include the affected version, macOS version, and minimal reproduction steps, and **do not attach unpublished experimental blot data**.

如发现疑似安全漏洞或敏感问题，请私信发送至 **`support@lancet.studio`**，勿在公开 Issue 中披露未修复漏洞。来信请附上版本号、macOS 版本与最小复现步骤，**请勿附带未发表实验图像**。

## Release Channel Isolation / 发布渠道隔离

- **GitHub Community Build (`OPENWB_CHANNEL=community`)**: Licensed under `Apache-2.0`, built with zero `StoreKit` linkage and no developer signing credentials.
- **Mac App Store Build (`OPENWB_CHANNEL=store`)**: Signed and distributed exclusively by Lancet Studio using local gitignored signing configuration.
- Never commit private keys (`.p8`/`.p12`/`.pem`/`.key`), local signing configs, or private laboratory datasets to this repository.
