#if RVNC_USE_FOUNDATION_ESSENTIALS
import FoundationEssentials
#else
import Foundation
#endif

protocol VNCEncoding {
	var encodingType: VNCEncodingType { get }
}
