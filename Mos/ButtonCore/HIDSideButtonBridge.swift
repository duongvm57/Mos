//
//  HIDSideButtonBridge.swift
//  Mos
//  为 HID 描述符只声明 3 个按键、但实际带侧键的蓝牙鼠标补发侧键事件
//
//  一些蓝牙鼠标 (例如 Delux M729DB、小米静音鼠标) 在 HID report descriptor 中只声明
//  3 个按键, macOS 因此丢弃侧键位, Quartz 层收不到 otherMouseDown, Mos 也就无法录制或绑定。
//  这些设备的 input report 中侧键状态仍然存在 (按键字节的 bit 3 / bit 4),
//  本模块直接订阅原始 input report, 在侧键状态变化时向 HID tap 补发标准的鼠标按键 3 / 4 事件,
//  之后由 ButtonCore 的 session tap 按普通物理按键处理 (录制、绑定、透传均一致)。
//
//  思路参考 LinearMouse 的 GenericSideButtonHandler (MIT License)。
//

import Cocoa
import IOKit.hid

// MARK: - 设备清单

/// 已知只声明 3 键但带侧键的设备
struct HIDSideButtonDevice: Hashable {
    let vendorID: Int
    let productID: Int

    static let supported: Set<HIDSideButtonDevice> = [
        HIDSideButtonDevice(vendorID: 0x2717, productID: 0x5014), // Mi Dual Mode Wireless Mouse Silent Edition
        HIDSideButtonDevice(vendorID: 0x248A, productID: 0x8266), // Delux M729DB
    ]
}

// MARK: - Report 解码 (纯逻辑, 可单测)

/// 从原始 input report 中解析侧键状态变化
///
/// Report 格式: | Report ID | Button 0 ... Button 4 (各 1 bit) | 3 bit 填充 | ...
/// 只关心按键字节的 bit 3 / bit 4, 对应 macOS 鼠标按键编号 3 (后退) / 4 (前进)。
struct HIDSideButtonReportDecoder {
    struct Transition: Equatable {
        let button: Int
        let down: Bool
    }

    static let buttonByteIndex = 1
    static let sideButtonMask: UInt8 = 0x18
    static let sideButtons = 3...4

    /// 当前侧键按下状态 (只保留 sideButtonMask 内的位)
    private(set) var pressedState: UInt8 = 0

    /// 处理一帧 report, 返回需要补发的按键变化
    mutating func decode(_ report: [UInt8]) -> [Transition] {
        guard report.count > Self.buttonByteIndex else { return [] }
        let newState = report[Self.buttonByteIndex] & Self.sideButtonMask
        let toggled = pressedState ^ newState
        guard toggled != 0 else { return [] }
        pressedState = newState
        return Self.sideButtons.compactMap { button in
            let bit: UInt8 = 1 << UInt8(button)
            guard toggled & bit != 0 else { return nil }
            return Transition(button: button, down: newState & bit != 0)
        }
    }

    /// 设备断开或模块停止时, 生成释放所有已按下侧键的变化
    mutating func releaseAll() -> [Transition] {
        let released = Self.sideButtons.compactMap { button -> Transition? in
            let bit: UInt8 = 1 << UInt8(button)
            return pressedState & bit != 0 ? Transition(button: button, down: false) : nil
        }
        pressedState = 0
        return released
    }
}

// MARK: - IOHID 桥接

final class HIDSideButtonBridge {

    static let shared = HIDSideButtonBridge()

    /// 单个设备的订阅状态
    private final class DeviceContext {
        let device: IOHIDDevice
        let buffer: UnsafeMutablePointer<UInt8>
        let bufferLength: Int
        var decoder = HIDSideButtonReportDecoder()

        init(device: IOHIDDevice, bufferLength: Int) {
            self.device = device
            self.bufferLength = bufferLength
            self.buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferLength)
            self.buffer.initialize(repeating: 0, count: bufferLength)
        }

        deinit {
            buffer.deallocate()
        }
    }

    private var manager: IOHIDManager?
    private var contexts: [IOHIDDevice: DeviceContext] = [:]
    private(set) var isActive = false
    /// 未获 "输入监控" 授权时轮询, 授权后自动重启 (无需用户重启 Mos)
    private var accessRetryTimer: Timer?

    /// 补发按键事件 (测试可替换)
    var emit: (_ button: Int, _ down: Bool) -> Void = HIDSideButtonBridge.postMouseButton

    // MARK: 启停

    func start() {
        guard !isActive else { return }
        // 读取原始 input report 需要 "输入监控" 权限; 未授权时 IOHIDManagerOpen 返回 kIOReturnNotPermitted。
        // 未授权时请求一次 (系统将 Mos 加入 "输入监控" 列表), 并轮询直到授权后自动重启桥接。
        var accessGranted = true
        if #available(macOS 10.15, *) {
            if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) != kIOHIDAccessTypeGranted {
                accessGranted = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
                NSLog("HIDSideButtonBridge: Input Monitoring access requested, granted=\(accessGranted)")
            }
        }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [[String: Any]] = HIDSideButtonDevice.supported.map {
            [
                kIOHIDVendorIDKey: $0.vendorID,
                kIOHIDProductIDKey: $0.productID,
                kIOHIDPrimaryUsagePageKey: kHIDPage_GenericDesktop,
                kIOHIDPrimaryUsageKey: kHIDUsage_GD_Mouse,
            ]
        }
        IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context = context else { return }
            Unmanaged<HIDSideButtonBridge>.fromOpaque(context).takeUnretainedValue().deviceAdded(device)
        }, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, { context, _, _, device in
            guard let context = context else { return }
            Unmanaged<HIDSideButtonBridge>.fromOpaque(context).takeUnretainedValue().deviceRemoved(device)
        }, context)

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if result != kIOReturnSuccess {
            NSLog("HIDSideButtonBridge: IOHIDManagerOpen failed: \(result)")
        }
        self.manager = manager
        isActive = true
        NSLog("HIDSideButtonBridge enabled")
        if !accessGranted {
            scheduleAccessRetry()
        }
    }

    private func scheduleAccessRetry() {
        guard #available(macOS 10.15, *) else { return }
        accessRetryTimer?.invalidate()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] timer in
            guard let self = self, self.isActive else { timer.invalidate(); return }
            guard IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else { return }
            NSLog("HIDSideButtonBridge: Input Monitoring granted, restarting")
            timer.invalidate()
            self.accessRetryTimer = nil
            self.stop()
            self.start()
        }
        accessRetryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        accessRetryTimer?.invalidate()
        accessRetryTimer = nil
        guard isActive, let manager = manager else { return }
        for device in Array(contexts.keys) {
            deviceRemoved(device)
        }
        IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = nil
        isActive = false
        NSLog("HIDSideButtonBridge disabled")
    }

    // MARK: 设备

    private func deviceAdded(_ device: IOHIDDevice) {
        guard contexts[device] == nil else { return }
        // 描述符已声明侧键时, macOS 会原生派发 3/4 键, 此时不再补发以免重复
        let buttonCount = Self.buttonCount(of: device)
        guard buttonCount <= 3 else {
            NSLog("HIDSideButtonBridge: skip device with \(buttonCount) declared buttons")
            return
        }
        let reportSize = (IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? Int) ?? 0
        let length = max(reportSize, 8)
        let deviceContext = DeviceContext(device: device, bufferLength: length)
        contexts[device] = deviceContext

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, deviceContext.buffer, length, { context, result, sender, _, _, report, reportLength in
            guard let context = context, result == kIOReturnSuccess, let sender = sender else { return }
            let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
            let bytes = Array(UnsafeBufferPointer(start: report, count: reportLength))
            Unmanaged<HIDSideButtonBridge>.fromOpaque(context).takeUnretainedValue().handleReport(bytes, from: device)
        }, context)
        NSLog("HIDSideButtonBridge: observing side buttons for \(Self.describe(device))")
    }

    private func deviceRemoved(_ device: IOHIDDevice) {
        guard let deviceContext = contexts.removeValue(forKey: device) else { return }
        IOHIDDeviceRegisterInputReportCallback(device, deviceContext.buffer, deviceContext.bufferLength, nil, nil)
        for transition in deviceContext.decoder.releaseAll() {
            emit(transition.button, transition.down)
        }
    }

    private func handleReport(_ report: [UInt8], from device: IOHIDDevice) {
        guard let deviceContext = contexts[device] else { return }
        for transition in deviceContext.decoder.decode(report) {
            emit(transition.button, transition.down)
        }
    }

    // MARK: 工具

    private static func buttonCount(of device: IOHIDDevice) -> Int {
        let matching = [kIOHIDElementUsagePageKey: kHIDPage_Button] as CFDictionary
        guard let elements = IOHIDDeviceCopyMatchingElements(device, matching, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] else {
            return 0
        }
        return Set(elements.map { IOHIDElementGetUsage($0) }).count
    }

    private static func describe(_ device: IOHIDDevice) -> String {
        let name = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? "Unknown"
        let vid = (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int) ?? 0
        let pid = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int) ?? 0
        return String(format: "%@ (0x%04X:0x%04X)", name, vid, pid)
    }

    /// 向 HID tap 发送标准鼠标按键事件; 不写入 syntheticCustom 标记,
    /// 使 ButtonCore 和 KeyRecorder 将其视为物理按键
    private static func postMouseButton(_ button: Int, _ down: Bool) {
        guard let mouseButton = CGMouseButton(rawValue: UInt32(button)) else { return }
        let location = CGEvent(source: nil)?.location ?? .zero
        guard let event = CGEvent(
            mouseEventSource: nil,
            mouseType: down ? .otherMouseDown : .otherMouseUp,
            mouseCursorPosition: location,
            mouseButton: mouseButton
        ) else { return }
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        event.flags = CGEventSource.flagsState(.combinedSessionState)
        event.post(tap: .cghidEventTap)
    }
}
