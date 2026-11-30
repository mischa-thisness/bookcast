import CoreGraphics
import Foundation
import ObjectiveC

/// Zero-dependency native macOS Apple Silicon Virtual Display manager backed by CoreGraphics's CGVirtualDisplay.
/// Enables clamshell/headless 120Hz HiDPI streaming at 20:9 mobile OLED (1496x672 @2x = 2992x1344) or 16:9 (1920x1080 @2x = 3840x2160).
final class VirtualDisplayManager: @unchecked Sendable {
    private let lock = NSLock()
    private var activeDisplay: AnyObject?
    private var _displayID: CGDirectDisplayID = 0
    private var _activeProfile: String = "off" // "off" | "phone" | "16:9"

    static var isSupported: Bool {
        NSClassFromString("CGVirtualDisplayDescriptor") != nil &&
        NSClassFromString("CGVirtualDisplayMode") != nil &&
        NSClassFromString("CGVirtualDisplaySettings") != nil &&
        NSClassFromString("CGVirtualDisplay") != nil
    }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeDisplay != nil && _displayID != 0
    }

    var displayID: CGDirectDisplayID {
        lock.lock()
        defer { lock.unlock() }
        return _displayID
    }

    var activeProfile: String {
        lock.lock()
        defer { lock.unlock() }
        return _activeProfile
    }

    func snapshot() -> (active: Bool, profile: String, displayID: CGDirectDisplayID) {
        lock.lock()
        defer { lock.unlock() }
        return (activeDisplay != nil && _displayID != 0, _activeProfile, _displayID)
    }

    static func normalizeProfile(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "16:9", "16x9", "desktop", "1080p", "4k":
            return "16:9"
        default:
            return "phone"
        }
    }

    /// Creates (or recreates) a native HiDPI 120Hz virtual display.
    /// - Parameter profile: `"phone"` / `"pixel"` / `"20:9"` (1496x672@120Hz HiDPI -> 2992x1344) or `"16:9"` (1920x1080@120Hz HiDPI -> 3840x2160).
    func enable(profile: String = "phone") -> (Bool, CGDirectDisplayID, String) {
        lock.lock()
        defer { lock.unlock() }

        let normProfile = Self.normalizeProfile(profile)
        if activeDisplay != nil && _activeProfile == normProfile && _displayID != 0 {
            return (true, _displayID, "Virtual display already active (\(normProfile))")
        }

        // Tear down any previous virtual display first
        activeDisplay = nil
        _displayID = 0
        _activeProfile = "off"

        guard let descCls = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let modeCls = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
              let setCls = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let dispCls = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else {
            return (false, 0, "CGVirtualDisplay unavailable on this macOS build")
        }

        let maxW: UInt32
        let maxH: UInt32
        let mmSize: NSSize
        let modeSpecs: [(UInt32, UInt32, Double)]
        let title: String

        if normProfile == "phone" {
            // Crisp 20:9 mobile OLED HiDPI (2992x1344 native @2x -> 1496x672 logical @120Hz)
            maxW = 2992
            maxH = 1344
            mmSize = NSSize(width: 310, height: 139)
            modeSpecs = [
                (1496, 672, 120.0),
                (1496, 672, 60.0),
            ]
            title = "BookCast Mobile (20:9)"
        } else {
            // Crisp 16:9 HiDPI (3840x2160 native @2x -> 1920x1080 logical @120Hz)
            maxW = 3840
            maxH = 2160
            mmSize = NSSize(width: 344, height: 194)
            modeSpecs = [
                (1920, 1080, 120.0),
                (1600, 900, 120.0),
                (1920, 1080, 60.0),
            ]
            title = "BookCast Virtual (16:9)"
        }

        let desc = descCls.init()
        desc.setValue(title, forKey: "name")
        desc.setValue(maxW, forKey: "maxPixelsWide")
        desc.setValue(maxH, forKey: "maxPixelsHigh")
        desc.setValue(NSValue(size: mmSize), forKey: "sizeInMillimeters")
        desc.setValue(UInt32(normProfile == "phone" ? 0xBC02 : 0xBC01), forKey: "productID")
        desc.setValue(UInt32(0x1337), forKey: "vendorID")
        desc.setValue(UInt32(1), forKey: "serialNum")
        desc.setValue(DispatchQueue.main, forKey: "queue")

        let allocSel = NSSelectorFromString("alloc")
        let initSel = NSSelectorFromString("initWithDescriptor:")
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer
        typealias InitFn = @convention(c) (UnsafeMutableRawPointer, Selector, AnyObject) -> Unmanaged<AnyObject>?

        guard let metaDisp = object_getClass(dispCls) else {
            return (false, 0, "Failed to resolve CGVirtualDisplay metaclass")
        }
        let allocImp = unsafeBitCast(class_getMethodImplementation(metaDisp, allocSel), to: AllocFn.self)
        let initImp = unsafeBitCast(class_getMethodImplementation(dispCls, initSel), to: InitFn.self)

        guard let vdisp = initImp(allocImp(dispCls, allocSel), initSel, desc)?.takeRetainedValue() else {
            return (false, 0, "CGVirtualDisplay initWithDescriptor returned nil")
        }

        let did = (vdisp.value(forKey: "displayID") as? UInt32) ?? 0
        guard did != 0 else {
            return (false, 0, "CGVirtualDisplay returned invalid displayID=0")
        }

        let mInitSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        typealias ModeInitFn = @convention(c) (UnsafeMutableRawPointer, Selector, UInt32, UInt32, Double) -> Unmanaged<AnyObject>?
        guard let metaMode = object_getClass(modeCls) else {
            return (false, 0, "Failed to resolve CGVirtualDisplayMode metaclass")
        }
        let mAlloc = unsafeBitCast(class_getMethodImplementation(metaMode, allocSel), to: AllocFn.self)
        let mInit = unsafeBitCast(class_getMethodImplementation(modeCls, mInitSel), to: ModeInitFn.self)

        var modes: [AnyObject] = []
        for (w, h, hz) in modeSpecs {
            if let m = mInit(mAlloc(modeCls, allocSel), mInitSel, w, h, hz)?.takeRetainedValue() {
                modes.append(m)
            }
        }

        let settings = setCls.init()
        settings.setValue(UInt32(1), forKey: "hiDPI")
        settings.setValue(modes, forKey: "modes")

        let applySel = NSSelectorFromString("applySettings:")
        typealias ApplyFn = @convention(c) (AnyObject, Selector, AnyObject) -> Bool
        let applyImp = unsafeBitCast(class_getMethodImplementation(dispCls, applySel), to: ApplyFn.self)
        let applied = applyImp(vdisp, applySel, settings)
        guard applied else {
            return (false, 0, "CGVirtualDisplay applySettings failed")
        }

        activeDisplay = vdisp
        _displayID = did
        _activeProfile = normProfile
        fputs("[BookCast] Created virtual display id=\(did) profile=\(normProfile) (\(maxW)x\(maxH) HiDPI @120Hz)\n", stderr)
        return (true, did, "Virtual display ON (\(title))")
    }

    func disable() -> (Bool, String) {
        lock.lock()
        defer { lock.unlock() }
        let wasActive = activeDisplay != nil
        activeDisplay = nil
        _displayID = 0
        _activeProfile = "off"
        if wasActive {
            fputs("[BookCast] Destroyed virtual display\n", stderr)
        }
        return (true, "Virtual display OFF")
    }
}
