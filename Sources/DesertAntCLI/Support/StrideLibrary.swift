import Foundation
#if ANTSTRIDE
import CAntStride
#endif

/// The precompiled Ant Stride library, when this build has it.
enum StrideLibrary {
    /// Its version, or nil in a build without it.
    static let version: String? = {
        #if ANTSTRIDE
        struct Info: Decodable { let version: String }
        guard ANTSTRIDE_ABI_VERSION >= antstride_abi_oldest(),
              ANTSTRIDE_ABI_VERSION <= antstride_abi_version(),
              let text = antstride_build_info() else { return nil }
        return (try? JSONDecoder().decode(Info.self, from: Data(String(cString: text).utf8)))?.version
        #else
        return nil
        #endif
    }()
}
