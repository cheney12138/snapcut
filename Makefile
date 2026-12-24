SHELL := /bin/bash
BUNDLE := build/Snapcut.app
# 稳定开发签名身份（TCC 授权随签名走：身份固定 ⇒ 屏幕录制授权不会每次构建后重置弹窗）
SIGN_ID := "Apple Development: 18600607249@163.com (7KDMYNHX76)"
# 钥匙串里的 Snapcut Local Dev 证书（TCC 授权锚定它，跨构建稳定）
LOCAL_SIGN_ID := 38E79C988C72B625EFCC85754C65E1F0ED62D0D7

.PHONY: gen dev run tail clean release doctor test check-arch

## 生成 Xcode 工程（project.yml -> Snapcut.xcodeproj，工程不入 git）
# 六边形架构守卫（依赖方向只能向内；破坏即失败，防止 Core 被 AppKit 污染）
check-arch:
	@./scripts/check-architecture.sh

gen:
	xcodegen generate

## Debug 构建并优雅重启（统一走 mcak：固定证书重签 + TCC 锚定校验 + SIGTERM 重启）
dev:
	@mcak dev

## 签名与自动更新链路只读体检
doctor:
	@mcak doctor

## 并行运行全部架构守卫与独立单测套件
test:
	@./scripts/test-all.sh

## 终端直跑（实时 stderr 日志）
run:
	@mcak dev --no-restart
	$(BUNDLE)/Contents/MacOS/Snapcut

## 实时日志流（unified logging）
tail:
	log stream --level debug --predicate 'subsystem == "app.snapcut"'

## 发版：make release VERSION=0.8.5（统一走 mcak release：出包 + EdDSA 签名 + appcast）
release:
	@[ -n "$(VERSION)" ] || { echo "用法：make release VERSION=0.8.5"; exit 1; }
	@mcak release "$(VERSION)"

clean:
	rm -rf build
