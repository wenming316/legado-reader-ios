#!/usr/bin/env node
/**
 * configure-ios.mjs — 适配 Aminark/legado-ios（小浣熊阅读）原生工程
 * 在 GitHub Actions 检出代码后运行，职责：
 *   - 部署目标 15.0 → 16.6（project.pbxproj 全局 + Package.swift 的 .iOS(.v15)）
 *   - Universal（iPhone + iPad + 折叠屏，TARGETED_DEVICE_FAMILY = 1,2）
 *   - 关闭自动签名（CI 无开发者账号；命令行用签名三件套覆盖）
 *   - Bundle ID / 版本号可覆盖（默认保留上游，自签可改）
 *   - ATS 任意加载（Info.plist 已有 NSAllowsArbitraryLoads，确保存在）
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
const MARKETING_VERSION = process.env.APP_VERSION || "0.1.26";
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

/* ---------- 3. Info.plist ATS 确保 ---------- */
if (fs.existsSync(INFOPLIST)) {
  let plist = fs.readFileSync(INFOPLIST, "utf8");
  if (!/<key>NSAppTransportSecurity<\/key>/.test(plist)) {
    const ats = `<key>NSAppTransportSecurity</key>\n\t<dict>\n\t\t<key>NSAllowsArbitraryLoads</key>\n\t\t<true/>\n\t</dict>`;
    plist = plist.replace("</dict>\n</plist>", "\t" + ats + "\n</dict>\n</plist>");
    fs.writeFileSync(INFOPLIST, plist);
  }
  console.log("✓ Info.plist: ATS 任意加载已确保（WebDAV/书源 HTTP 场景）");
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
