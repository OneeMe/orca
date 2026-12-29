import Darwin
import CoreGraphics
let result = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
guard let windows = result as? [[String: Any]] else { exit(2) }
let dialogs = Set(["SecurityAgent", "Security Agent", "SecurityUIAgent", "CoreServicesUIAgent"])
let visible = windows.filter { dialogs.contains($0[kCGWindowOwnerName as String] as? String ?? "") }
print(visible.count)
