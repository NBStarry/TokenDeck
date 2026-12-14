import SwiftUI

struct RelayPairingCode: Encodable {
    let version = 1
    let kind = "tokendeck-relay"
    let url: String
    let secret: String

    var json: String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

struct RelayPairingView: View {
    @State private var network = "tailscale"
    @State private var code: String?
    @State private var address = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("连接手机", systemImage: "qrcode")
                .font(.system(size: 12, weight: .semibold))
            Picker("连接方式", selection: $network) {
                Text("Tailscale · 随时同步").tag("tailscale")
                Text("同一局域网").tag("lan")
            }
            .labelsHidden()
            .onChange(of: network) { _ in code = nil; error = nil }
            if let code, let image = qrImage(code) {
                HStack {
                    Spacer()
                    Image(nsImage: image).resizable().interpolation(.none)
                        .frame(width: 180, height: 180).padding(12).background(.white)
                    Spacer()
                }
                Text(address).font(.system(size: 10)).textSelection(.enabled)
                Button("复制配对码") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                }
                Text("打开手机 TokenDeck → 扫码连接 Mac。配对码可访问用量，请勿分享。")
                    .font(.system(size: 11)).foregroundColor(.secondary)
            }
            Button(code == nil ? "生成配对二维码" : "刷新二维码") { generate() }
            if let error { Text(error).font(.system(size: 11)).foregroundColor(.orange) }
            Text(network == "tailscale" ? "两台设备需登录并连接同一 Tailscale 网络。" : "手机和 Mac 需连接同一局域网；离开此网络后无法同步。")
                .font(.system(size: 10)).foregroundColor(.secondary)
            Text("自动同步渠道、显示设置与用量，账号密钥保留在 Mac。")
                .font(.system(size: 10)).foregroundColor(.secondary)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.24)))
    }

    private func generate() {
        let ip = network == "tailscale" ? TailscaleAddress.current() : TailscaleAddress.local()
        guard let ip else {
            code = nil
            error = network == "tailscale" ? "未检测到 Tailscale，请先连接，或选择同一局域网。" : "未检测到局域网地址，请检查 Wi-Fi 或有线网络。"
            return
        }
        let settings = RelayConfigStore.loadOrCreate()
        address = "http://\(ip):\(settings.port)"
        code = RelayPairingCode(url: address, secret: settings.secret).json
        error = nil
    }
}
