#if RVNC_USE_FOUNDATION_ESSENTIALS
import FoundationEssentials
#else
import Foundation
#endif

extension VNCProtocol {
	struct LastRectEncoding: VNCPseudoEncoding {
		let encodingType = VNCPseudoEncodingType.lastRect.rawValue
	}
}
