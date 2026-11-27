#if RVNC_USE_FOUNDATION_ESSENTIALS
import FoundationEssentials
#else
import Foundation
#endif

extension VNCProtocol {
	struct ContinuousUpdatesEncoding: VNCPseudoEncoding {
		let encodingType = VNCPseudoEncodingType.continuousUpdates.rawValue
	}
}
