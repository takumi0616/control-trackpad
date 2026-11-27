#if RVNC_USE_FOUNDATION_ESSENTIALS
import FoundationEssentials
#else
import Foundation
#endif

extension Character {
	var isPrintable: Bool {
		isASCII ||
		isLetter ||
		isNumber ||
		isCurrencySymbol ||
		isMathSymbol ||
		isPunctuation ||
		isSymbol
	}
}
