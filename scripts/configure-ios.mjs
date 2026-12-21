#!/usr/bin/env node
/**
 * configure-ios.mjs — 适配 Aminark/legado-ios（小浣熊阅读）原生工程
 * 在 GitHub Actions 检出代码后运行，职责：
 *   - 部署目标 15.0 → 16.6（project.pbxproj 全局 + Package.swift 的 .iOS(.v15)）
 *   - Universal（iPhone + iPad + 折叠屏，TARGETED_DEVICE_FAMILY = 1,2）
 *   - 关闭自动签名（CI 无开发者账号；命令行用签名三件套覆盖）
 *   - Bundle ID / 版本号可覆盖（默认保留上游，自签可改）
 *   - ATS 全局放行（仅 NSAllowsArbitraryLoads=true，幂等写入；切勿加其它全局键）
 *
 * 用法：node scripts/configure-ios.mjs
 */

import fs from "node:fs";
import path from "node:path";

const ROOT = process.cwd();
const PBXPROJ = path.join(ROOT, "Legado.xcodeproj/project.pbxproj");
const PKGSWIFT = path.join(ROOT, "Package.swift");
const INFOPLIST = path.join(ROOT, "App/Info.plist");

const DEPLOY_TARGET = process.env.ios_DEPLOYMENT_TARGET || "16.6";
const BUNDLE_ID = process.env.APP_BUNDLE_ID || "com.epiboly.legado";
const MARKETING_VERSION = process.env.APP_VERSION || "0.2.3";
const BUILD_NUMBER = process.env.APP_BUILD || "1";

function fail(msg) {
  console.error("✗ " + msg);
  process.exit(1);
}

if (!fs.existsSync(PBXPROJ)) fail("找不到 Legado.xcodeproj/project.pbxproj");

/* ---------- 1. project.pbxproj ---------- */
let pbx = fs.readFileSync(PBXPROJ, "utf8");

// 部署目标：15.0 → 16.6（覆盖所有 build configuration，含测试 target 无妨）
pbx = pbx.replace(/IPHONEOS_DEPLOYMENT_TARGET = [0-9.]+;/g, `IPHONEOS_DEPLOYMENT_TARGET = ${DEPLOY_TARGET};`);

// Universal 设备族（上游已是 1,2，这里确保）
pbx = pbx.replace(/TARGETED_DEVICE_FAMILY = [^;]+;/g, 'TARGETED_DEVICE_FAMILY = "1,2";');

// Bundle ID（仅在显式要求覆盖时替换；默认保留上游 com.epiboly.legado）
if (process.env.APP_BUNDLE_ID) {
  pbx = pbx.replace(/PRODUCT_BUNDLE_IDENTIFIER = com\.epiboly\.legado;/g, `PRODUCT_BUNDLE_IDENTIFIER = ${BUNDLE_ID};`);
}

// 版本号
if (process.env.APP_VERSION) {
  pbx = pbx.replace(/MARKETING_VERSION = [^;]+;/g, `MARKETING_VERSION = ${MARKETING_VERSION};`);
}
if (process.env.APP_BUILD) {
  pbx = pbx.replace(/CURRENT_PROJECT_VERSION = [^;]+;/g, `CURRENT_PROJECT_VERSION = ${BUILD_NUMBER};`);
}

// 关闭自动签名（命令行签名三件套覆盖）
pbx = pbx.replace(/CODE_SIGN_STYLE = Automatic;/g, "CODE_SIGN_STYLE = Manual;");

fs.writeFileSync(PBXPROJ, pbx);
console.log(`✓ project.pbxproj: 部署目标 ${DEPLOY_TARGET}、Universal(1,2)、Bundle ID ${BUNDLE_ID}、关闭自动签名`);

/* ---------- 2. Package.swift 平台 ---------- */
// SwiftPM 包的 platform 若低于 App 部署目标无冲突，但统一到 .v16 更干净、避免 MinimumOSVersion 被误判
if (fs.existsSync(PKGSWIFT)) {
  let pkg = fs.readFileSync(PKGSWIFT, "utf8");
  pkg = pkg.replace(/\.iOS\(\.v1[0-5]\)/, ".iOS(.v16)");
  fs.writeFileSync(PKGSWIFT, pkg);
  console.log("✓ Package.swift: .iOS(.v16)");
}

/* ---------- 3. Info.plist ATS 全局放行（幂等，仅单键） ---------- */
// 借鉴 QuillNote 沉淀 F1：自签证书 / 内网 IP 报 -1200 是 iOS ATS 底层拦截，
// 全局 NSAllowsArbitraryLoads=true 关闭 ATS 后即可连接（v0.2.2 真机验证通过）。
//
// ⚠️ 血泪教训（v0.2.3 回归）：Apple 官方文档明确——iOS 10+ 只要 Info.plist 里
// 出现 NSAllowsLocalNetworking / NSAllowsArbitraryLoadsInWebContent 中任意一个键，
// NSAllowsArbitraryLoads 就会被忽略（按 NO 处理），ATS 恢复严格校验，
// 自签证书立刻报「TLS 错误导致安全连接失败」。因此这里只写 NSAllowsArbitraryLoads
// 一个键，并把上游可能存在的其它全局键一并清除，确保幂等且唯一。
if (fs.existsSync(INFOPLIST)) {
  let plist = fs.readFileSync(INFOPLIST, "utf8");
  const atsDict = `<key>NSAppTransportSecurity</key>
\t<dict>
\t\t<key>NSAllowsArbitraryLoads</key>
\t\t<true/>
\t</dict>`;
  const atsRe = /<key>NSAppTransportSecurity<\/key>\s*<dict>[\s\S]*?<\/dict>/;
  if (atsRe.test(plist)) {
    plist = plist.replace(atsRe, atsDict);
  } else {
    plist = plist.replace("</dict>\n</plist>", "\t" + atsDict + "\n</dict>\n</plist>");
  }
  fs.writeFileSync(INFOPLIST, plist);
  // 校验：NSAllowsArbitraryLoads=true 存在，且不含会使其失效的其它全局键。
  // 只匹配 <key>标签</key> 形式的真实键，避免 Info.plist 注释里的说明文字被误判。
  const ok = /<key>NSAllowsArbitraryLoads<\/key>\s*<true\/>/.test(plist)
    && !/<key>NSAllowsLocalNetworking<\/key>/.test(plist)
    && !/<key>NSAllowsArbitraryLoadsInWebContent<\/key>/.test(plist)
    && !/<key>NSAllowsArbitraryLoadsForMedia<\/key>/.test(plist);
  if (!ok) fail("Info.plist ATS 单键放行写入失败");
  console.log("✓ Info.plist: ATS 全局放行（仅 NSAllowsArbitraryLoads，已清除冲突键）");
}

/* ---------- 4. 校验 ---------- */
const checks = [
  [pbx.includes(`IPHONEOS_DEPLOYMENT_TARGET = ${DEPLOY_TARGET};`), "部署目标写入"],
  [pbx.includes('TARGETED_DEVICE_FAMILY = "1,2";'), "Universal 设备族"],
  [pbx.includes("CODE_SIGN_STYLE = Manual;"), "关闭自动签名"],
];
for (const [ok, label] of checks) {
  if (!ok) fail("校验失败：" + label);
  console.log("  ✓ " + label);
}
console.log("\n✅ legado iOS 工程配置完成");
