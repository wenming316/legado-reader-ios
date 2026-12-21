import SwiftUI
import UIKit

enum AppIdentity {
    static let name = "小浣熊阅读"
    static let authorURL = URL(string: "https://github.com/Aminark")!
    static let projectURL = URL(string: "https://github.com/Aminark/legado-ios")!
}

struct AboutView: View {
    @State private var showsReleaseNotes = false
    private var name: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? AppIdentity.name }
    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—" }
    private var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—" }
    private var diagnosticSummary: String {
        "\(name) \(version) (\(build))\niOS \(UIDevice.current.systemVersion)\n数据库版本 \(LegadoDatabase.schemaVersion)"
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    Image("BrandIcon").resizable().scaledToFit()
                        .frame(width: 80, height: 80)
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                    Text(name).font(.title2.weight(.semibold))
                    Text("快速搜书，自由阅读").font(.subheadline).foregroundStyle(.secondary)
                    Text("兼容阅读书源的 iOS 阅读应用")
                        .font(.footnote).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity).padding(.vertical, 16)
                Button { showsReleaseNotes = true } label: {
                    HStack {
                        Text("版本")
                        Spacer()
                        Text(version).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("版本 \(version)，点击查看更新说明")
                .accessibilityIdentifier("about.version")
                ReadingLabeledContent("构建", value: build)
                ReadingLabeledContent("系统", value: "iOS \(UIDevice.current.systemVersion)")
                ReadingShareLink(item: diagnosticSummary) { Label("分享版本信息", systemImage: "square.and.arrow.up") }
            }
            Section {
                Link(destination: AppIdentity.authorURL) {
                    Label("开发者 · Aminark", systemImage: "person.crop.circle")
                }
                Link(destination: AppIdentity.projectURL) {
                    Label("项目源码 · legado-ios", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                ReadingShareLink(item: AppIdentity.projectURL) {
                    Label("分享项目地址", systemImage: "square.and.arrow.up")
                }
                ReadingLabeledContent("许可证", value: "GPL-3.0")
                ReadingLabeledContent("安装方式", value: "IPA 自行签名")
            } header: {
                Text("项目与开发者")
            } footer: {
                Text("IPA 可从项目 GitHub Releases 获取，并自行签名安装。")
            }
            Section("开源许可") {
                NavigationLink("开源许可") { OpenSourceLicensesView() }
            }
            Section("免责协议") {
                Text("小浣熊阅读不提供、内置或分发网络书源，也不提供在线书库。书源由用户自行从网络公开分享获取，或自行编写后导入；在线书籍及订阅内容由对应的第三方网站提供。")
                Text("书籍正文、封面、简介等内容的版权归原作者或合法权利人所有。书源可被导入、内容可被访问，不代表已获得版权授权；请仅在获得授权或法律允许的范围内使用，并支持正版阅读。")
                Text("第三方书源及其内容不受本应用控制，可能因网站调整、网络环境等原因失效。本应用不保证第三方内容的准确性、完整性、安全性或书源的持续可用性，请自行核实来源。")
                Text("用户应对自行导入的书源及使用行为负责，遵守适用法律法规和来源网站的使用规则，不得利用本应用侵犯他人权益、传播违法内容或未经授权复制、分发作品。")
                Text("如发现涉嫌侵权内容，请停止访问、删除相关书源及本地缓存，并向内容来源网站反馈。本协议不免除任何一方依法应承担的责任。")
            }
            .font(.footnote)
            .lineSpacing(4)
            .textSelection(.enabled)
            Section("数据与隐私") {
                Text("书架、阅读进度、书源和诊断日志保存在本机。导入书源、阅读在线内容和刷新订阅时，会连接相应来源的网站。")
                Text("应用不会自动上传诊断日志；可在日志页面手动导出。")
                Text("应用不提供内置网络书源或在线书库。请使用你有权访问的内容与书源。")
            }.font(.footnote)
        }
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showsReleaseNotes) { ReleaseNotesView() }
    }
}

/// 内置更新说明：点击“关于”页的版本号即可查看。
private struct ReleaseNotesView: View {
    @Environment(\.dismiss) private var dismiss

    private struct Release: Identifiable {
        let version: String
        let date: String
        let build: String
        let notes: [String]
        var id: String { version }
    }

    private let releases: [Release] = [
        Release(
            version: "0.2.4", date: "2026-12-21", build: "46",
            notes: [
                "修复 v0.2.3 引入的连接回归：上一版在 Info.plist 同时加了 NSAllowsLocalNetworking / NSAllowsArbitraryLoadsInWebContent，按 Apple 规则这会让 NSAllowsArbitraryLoads 失效、ATS 恢复严格校验，导致自签证书报“TLS 错误导致安全连接失败”。本版回退为仅 NSAllowsArbitraryLoads=true，恢复连接。",
                "TLS / 证书错误不再只显示系统英文提示：扫描或导入失败时给出可操作中文步骤（打开「信任自签 HTTPS 证书」、确认 HTTPS 端口 5006 / HTTP 5005、检查同网段或 VPN）。",
                "构建脚本改为幂等清除冲突的 ATS 键，避免后续云端编译时配置被重新引入。"
            ]
        ),
        Release(
            version: "0.2.3", date: "2026-12-21", build: "45",
            notes: [
                "【已知问题，请用 0.2.4 替代】本版尝试补全 ATS 例外，但新增的 NSAllowsLocalNetworking / NSAllowsArbitraryLoadsInWebContent 会使 NSAllowsArbitraryLoads 失效，反而导致自签证书连接报 TLS 错误。",
                "问题已在 v0.2.4 修复，建议升级。"
            ]
        ),
        Release(
            version: "0.2.2", date: "2026-12-21", build: "44",
            notes: [
                "修复从 WebDAV 网盘导入的本地书提示“文件已丢失、无法打开”的问题：导入时先把书复制进应用持久目录再建立书架记录，避免临时文件被清理后失效。",
                "WebDAV 书库书目新增排序：可按书名、文件大小、修改时间或目录路径排序，排序选择在刷新/重新扫描后依然保留。",
                "之前已导入但提示丢失的书，可在「WebDAV 书库」重新扫描后再次导入（会自动跳过书架中已有的书）。"
            ]
        ),
        Release(
            version: "0.2.1", date: "2026-12-21", build: "43",
            notes: [
                "修复 WebDAV 书库连接自签证书 HTTPS 网盘（如 https://100.101.102.8:5006）时提示“服务器证书无效 / 可能伪装成服务器”无法连接的问题。",
                "书库服务器设置新增「信任自签 HTTPS 证书」开关：自签证书或 IP 直连时打开即可扫描；公共 CA 证书无需开启。",
                "设置页补充书库目录填写说明（极空间需带存储池名、群晖/威联通不要写 volume1）。"
            ]
        ),
        Release(
            version: "0.2.0", date: "2026-12-21", build: "42",
            notes: [
                "新增 WebDAV 书库：在书架右上角菜单点「WebDAV 书库」，填写服务器地址、目录、账号和密码后即可扫描网盘。",
                "支持扫描目录下全部 epub / txt 书籍，可递归子目录并按文件夹分门别类展示书目。",
                "勾选书籍一键导入书架，自动生成章节目录，点击即可直接阅读；导入前按文件名去重，避免重复添加。",
                "书库密码保存在系统钥匙串，与云备份共用一套 WebDAV 凭据。"
            ]
        ),
        Release(
            version: "0.1.26", date: "2026-12-18", build: "41",
            notes: [
                "修复朗读定时停止超时仍继续播放的问题，定时立即生效。",
                "快速连续点击或使用外设翻页时平滑加速翻页动画。",
                "强化 iOS / iPadOS 15 兼容层对弹窗退出阶段的防护。"
            ]
        ),
        Release(
            version: "0.1.25", date: "2026-12-16", build: "40",
            notes: [
                "阅读设置和外观面板在半屏时可直接滚动。",
                "修复本地 EPUB 点击右边缘误开菜单的问题，新增点击区域与翻页动画设置。",
                "优化横向滑动和仿真翻页的流畅度。"
            ]
        )
    ]

    var body: some View {
        ReadingNavigationStack {
            List {
                ForEach(releases) { release in
                    Section {
                        ForEach(release.notes, id: \.self) { note in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Image(systemName: "circle.fill").font(.system(size: 5)).foregroundStyle(ReadingTheme.accent)
                                    .padding(.top, 6)
                                Text(note).font(.subheadline).textSelection(.enabled)
                            }
                        }
                    } header: {
                        HStack {
                            Text("版本 \(release.version)")
                            Spacer()
                            Text("\(release.date) · 构建 \(release.build)").font(.caption)
                        }
                    }
                }
            }
            .navigationTitle("更新说明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}

private struct OpenSourceLicensesView: View {
    var body: some View {
        List {
            license("小浣熊阅读 / Legado", resource: "Legado-LICENSE", detail: "GNU GPL v3")
            license("SwiftSoup", resource: "SwiftSoup-LICENSE", detail: "MIT License")
            license("Kanna", resource: "Kanna-LICENSE", detail: "MIT License")
            license("Readium 及其依赖", resource: "Readium-LICENSE", detail: "组件、依赖与字体许可证")
            license("ZIPFoundation", resource: "ZIPFoundation-LICENSE", detail: "MIT License")
            license("离线中文语音", resource: "OfflineTTS-LICENSE", detail: "sherpa-onnx、ONNX Runtime 与 MeloTTS")
            license("MsEdgeTTS", resource: "MsEdgeTTS-LICENSE", detail: "MIT License")
        }.navigationTitle("开源许可").navigationBarTitleDisplayMode(.inline)
    }

    private func license(_ title: String, resource: String, detail: String) -> some View {
        NavigationLink {
            ScrollView {
                Text((Bundle.main.url(forResource: resource, withExtension: "txt")
                    .flatMap { try? String(contentsOf: $0, encoding: .utf8) }) ?? "许可文件无法读取")
                    .font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
            }.navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        } label: { ReadingLabeledContent(title, value: detail) }
    }
}
