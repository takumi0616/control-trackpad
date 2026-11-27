#if RVNC_USE_FOUNDATION_ESSENTIALS
import FoundationEssentials
#else
import Foundation
#endif

extension VNCProtocol {
	struct MousePosition {
		let x: UInt16
		let y: UInt16
	}
}
