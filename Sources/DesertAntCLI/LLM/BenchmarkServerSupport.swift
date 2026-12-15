import Foundation
import LLM

/// What the Benchmark view in the web UI can measure: the loaded model and every catalog model
/// on disk, and the hardware name its cards print.
enum BenchmarkServerSupport {
    struct LocalModel: Encodable {
        let id: String
        let displayName: String
        let edition: String
        let isActive: Bool
        let isDiffusion: Bool
    }

    struct TargetsResponse: Encodable {
        let hardware: String
        let activeModel: String
        let models: [LocalModel]
    }

    static func discoverTargets(
        activeModelID: String,
        activeDisplayName: String,
        activeEdition: LLMEdition,
        activeIsDiffusion: Bool,
        extraDir: String?
    ) -> TargetsResponse {
        var models: [LocalModel] = [
            LocalModel(
                id: activeModelID,
                displayName: activeDisplayName,
                edition: activeEdition.shortLabel,
                isActive: true,
                isDiffusion: activeIsDiffusion
            )
        ]
        for item in LLMCatalog.all where item.id != activeModelID {
            if let local = LLMCatalog.findLocal(for: item, extraDir: extraDir) {
                models.append(LocalModel(
                    id: item.id,
                    displayName: item.displayName,
                    edition: local.edition.shortLabel,
                    isActive: false,
                    isDiffusion: item.isDiffusion
                ))
            }
        }
        return TargetsResponse(hardware: LLMMemory.hardwareSummary(), activeModel: activeModelID, models: models)
    }
}
