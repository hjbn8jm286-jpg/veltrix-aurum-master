import AppKit
import AURUMCore
import SwiftUI
import Security

struct MerchantSeats: Decodable, Equatable {
    let personal: Int
    let opera: Int
    let founders: Int
}

private enum MerchantPurchasePlan: String, CaseIterable, Identifiable {
    case together, founders, opera, operaPair
    var id: String { rawValue }
    /// Opera plans live on the Opera tab of the official pricing page.
    var isOpera: Bool { self == .opera || self == .operaPair }
    var title: String {
        switch self {
        case .together: return "Together · $49.99"
        case .founders: return "Founder’s Edition · $149.99"
        case .opera: return "Opera · $99.99"
        case .operaPair: return "Opera Pair · $169.99"
        }
    }
    /// Official pricing page slug; buy=1 starts checkout for this plan on arrival.
    var slug: String { rawValue == "operaPair" ? "opera_pair" : rawValue }
    var pricingURL: URL {
        URL(string: "https://aurumiv.com/pricing?plan=" + slug + "&buy=1" + (isOpera ? "#opera" : ""))!
    }
}

struct MerchantPlanView: View {
    let language: AurumLanguage
    @State private var plan: MerchantPurchasePlan = .together
    @State private var entry = ""
    @State private var seats: MerchantSeats?
    @State private var message = ""
    @State private var busy = false
    @State private var revision = UUID()
    private let service = "com.aurumiv.billing.readonly"
    private let base = URL(string: "https://aurumiv.com/api/aurum-billing/live/")!
    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: "device"]
    }
    private func saved() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    @MainActor private func refresh(_ input: String? = nil) async {
        guard !busy, let code = input ?? saved() else { return }
        busy = true
        defer { busy = false }
        message = ""
        guard code.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
            message = aurumText(language, "请检查授权码。", "Check the code.")
            return
        }
        let id = revision
        var req = URLRequest(url: base.appendingPathComponent("entitlements"), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        req.setValue("Bearer " + code, forHTTPHeaderField: "Authorization")
        req.httpShouldHandleCookies = false
        do {
            let (data,response) = try await URLSession.shared.data(for: req)
            guard id == revision, !Task.isCancelled else { return }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                seats = nil
                message = aurumText(language, "授权未通过，请重新获取授权码。", "Authorization failed. Get a new code.")
                return
            }
            let value = try JSONDecoder().decode(MerchantSeats.self, from: data)
            if input != nil {
                let update = [kSecValueData as String: Data(code.utf8)]
                var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
                if status == errSecItemNotFound {
                    var q = query.merging(update) { _,new in new }
                    q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
                    status = SecItemAdd(q as CFDictionary, nil)
                }
                guard status == errSecSuccess else {
                    message = aurumText(language, "未能存入钥匙串。", "Can't save in Keychain.")
                    return
                }
                entry = ""
            }
            seats = value
        } catch {
            seats = nil
            message = aurumText(language, "刷新失败，请稍后重试。", "Could not refresh. Try again.")
        }
    }
    var body: some View {
        Section(aurumText(language, "购买与授权", "Licenses")) {
            if let seats {
                LabeledContent("Together", value: String(seats.personal))
                LabeledContent("Opera", value: String(seats.opera))
                if seats.founders > 0 { Text("Founder’s Edition × \(seats.founders)") }
            } else {
                Link(aurumText(language, "从官网登录并获取授权码", "Get a device code"), destination: base.appendingPathComponent("device"))
                SecureField(aurumText(language, "设备授权码", "Device code"), text: $entry)
            }
            HStack {
                Button(seats == nil ? aurumText(language, "连接账号", "Connect") : aurumText(language, "刷新权益", "Refresh")) {
                    let code = entry.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task { await refresh(code.isEmpty ? nil : code) }
                }.disabled(busy || (seats == nil && entry.isEmpty))
                Link(aurumText(language, "查看套餐", "Plans"), destination: URL(string:"https://aurumiv.com/pricing")!)
                if seats != nil || !message.isEmpty {
                    Button(aurumText(language, "移除本机授权码", "Forget code")) {
                        let status = SecItemDelete(query as CFDictionary)
                        if status == errSecSuccess || status == errSecItemNotFound {
                            revision = UUID()
                            seats = nil
                            entry = ""
                            message = ""
                        } else { message = aurumText(language, "钥匙串操作失败", "Keychain error") }
                    }
                }
            }
            if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
            Divider()
            Picker(aurumText(language, "选择套餐", "Plan"), selection: $plan) {
                ForEach(MerchantPurchasePlan.allCases) { p in
                    Text(p.title).tag(p)
                }
            }
            HStack {
                Button {
                    NSWorkspace.shared.open(plan.pricingURL)
                } label: {
                    Label(aurumText(language, "立即购买 · 前往官网支付", "Buy · continue on aurumiv.com"), systemImage: "cart")
                }
                .buttonStyle(.borderedProminent)
                Text(aurumText(language, "将在浏览器打开 aurumiv.com 官网支付页。", "Opens the official checkout in your browser."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
    }
}
