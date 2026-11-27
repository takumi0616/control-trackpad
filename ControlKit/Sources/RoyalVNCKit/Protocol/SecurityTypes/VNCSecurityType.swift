#if RVNC_USE_FOUNDATION_ESSENTIALS
import FoundationEssentials
#else
import Foundation
#endif

protocol VNCSecurityType {
	static var authenticationType: VNCAuthenticationType { get }
	var authenticationType: VNCAuthenticationType { get }
}
