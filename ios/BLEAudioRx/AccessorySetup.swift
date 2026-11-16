import AccessorySetupKit
import BLEAudioKit
import CoreBluetooth
import UIKit

/// 首次設定與移除裝置（AccessorySetupKit，ADR 0012 D2）。
///
/// - 系統的配件選擇器只列出廣播我們 service UUID 的裝置（ESP32 與 mac-sim 都會）。
/// - 選了之後由系統完成 BLE 配對（數字比對）；App 拿到這台的 `bluetoothIdentifier`，之後只連這台。
/// - 移除配件時系統一起清掉 iPhone 這邊的綁定。
///
/// 只在主執行緒使用。iOS 模擬器沒有藍牙：選擇器打不開，所以 `isAvailable` 為 false。
@MainActor
final class AccessorySetup: ObservableObject {
    /// 目前設定好的裝置（只取第一台；一支 iPhone 對一台錄音機）。
    @Published private(set) var accessory: ASAccessory?
    @Published private(set) var lastError: String?
    /// 選擇器顯示中（UI 停用按鈕）。
    @Published private(set) var pickerShown = false

    /// 設定好的裝置改變（新增、移除、App 啟動時讀到）：bluetoothIdentifier 或 nil。
    var onChange: ((UUID?) -> Void)?
    var onLog: ((String, String) -> Void)?
    /// 選擇器關掉（或打不開）：App 可以恢復自己的 CBCentralManager。
    var onPickerClosed: (() -> Void)?

    private let session = ASAccessorySession()
    private var activated = false

    static var isAvailable: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return true
        #endif
    }

    func activate() {
        guard !activated else { return }
        activated = true
        session.activate(on: .main) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
    }

    func showPicker() {
        guard !pickerShown else { return }
        let d = ASDiscoveryDescriptor()
        d.bluetoothServiceUUID = AudioProtocol.serviceUUID
        d.supportedOptions = .bluetoothPairingLE
        let image = UIImage(systemName: "mic.circle.fill") ?? UIImage()
        let item = ASPickerDisplayItem(name: "BLE Audio 錄音機", productImage: image, descriptor: d)
        lastError = nil
        session.showPicker(for: [item]) { [weak self] error in
            guard let error else { return }
            MainActor.assumeIsolated {
                self?.lastError = Self.describe(error)
                self?.onLog?("ask_picker_failed", error.localizedDescription)
                self?.onPickerClosed?()
            }
        }
    }

    /// 移除設定好的裝置（同時清掉 iPhone 的綁定）。完成後 `onChange(nil)`。
    func remove(completion: (() -> Void)? = nil) {
        guard let a = accessory else { completion?(); return }
        session.removeAccessory(a) { [weak self] error in
            MainActor.assumeIsolated {
                if let error {
                    self?.lastError = Self.describe(error)
                    self?.onLog?("ask_remove_failed", error.localizedDescription)
                }
                completion?()
            }
        }
    }

    private func handle(_ event: ASAccessoryEvent) {
        switch event.eventType {
        case .activated, .accessoryAdded, .accessoryRemoved, .accessoryChanged:
            refresh(reason: "\(event.eventType.rawValue)")
        case .pickerDidPresent:
            pickerShown = true
        case .pickerDidDismiss:
            pickerShown = false
            onPickerClosed?()
        case .pickerSetupFailed:
            lastError = event.error.map(Self.describe) ?? "設定失敗"
            onLog?("ask_setup_failed", event.error?.localizedDescription ?? "")
        case .invalidated:
            activated = false
        default:
            break
        }
    }

    private func refresh(reason: String) {
        let a = session.accessories.first { $0.bluetoothIdentifier != nil }
        let old = accessory?.bluetoothIdentifier
        accessory = a
        let id = a?.bluetoothIdentifier
        onLog?("ask_accessories", "event=\(reason) count=\(session.accessories.count) id=\(id?.uuidString ?? "none")")
        if id != old || reason == "\(ASAccessoryEventType.activated.rawValue)" { onChange?(id) }
    }

    private static func describe(_ error: Error) -> String {
        let e = error as NSError
        if e.domain == ASErrorDomain, e.code == ASError.Code.pickerAlreadyActive.rawValue { return "選擇器已開啟" }
        if e.domain == ASErrorDomain, e.code == ASError.Code.userCancelled.rawValue { return "已取消" }
        return e.localizedDescription
    }
}
