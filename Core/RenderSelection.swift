import Foundation

/// A profile and its engine travel together, including delayed and interval shutters.
struct RenderSelection: Equatable {
    let engine: RenderingEngineMode
    let recipe: ProcessingRecipe
    var profile: ColorProfile { recipe.profile }

    init(recipe: ProcessingRecipe, legacyNeutral: Bool = false) {
        self.recipe = recipe.clamped()
        if recipe.profile.g4Look != nil {
            engine = .g4NativeMetal
        } else if recipe.profile.g5Look != nil {
            engine = .g5ExperimentalMetal
        } else if recipe.profile.isG31Supported && !(legacyNeutral && recipe.profile == .neutral) {
            engine = .g31NativeMetal
        } else {
            engine = .v1Legacy
        }
    }

    static func profile(_ profile: ColorProfile, legacyNeutral: Bool = false) -> Self {
        Self(recipe: .defaultRecipe(for: profile), legacyNeutral: legacyNeutral)
    }

    func switching(to mode: RenderingEngineMode) -> Self {
        guard mode != engine else { return self }
        switch mode {
        case .g4NativeMetal: return .profile(.g4Authentic)
        case .g5ExperimentalMetal: return .profile(.g5Street)
        case .g31NativeMetal: return .profile(.documentary)
        case .v1Legacy: return .profile(.authentic)
        }
    }

    static let choices: [RenderSelection] = (ColorProfile.g4Family + ColorProfile.g5Family + ColorProfile.g31Family).map { RenderSelection.profile($0) }
        + ColorProfile.legacyFamily.map { RenderSelection.profile($0, legacyNeutral: true) }
    var key: String { engine.rawValue + "/" + profile.rawValue }

    var label: String { engine == .v1Legacy && profile == .neutral ? "Legacy Neutral" : profile.menuName }

    // Build 12 used one mode string for both native families. The profile wins
    // on migration. Never restore a recipe from a different profile.
    static func restore(_ defaults: UserDefaults) -> Self {
        let stored = defaults.string(forKey: "renderingEngineMode").flatMap(RenderingEngineMode.init(rawValue:))
        let fallback: ColorProfile
        switch stored {
        case .v1Legacy: fallback = .authentic
        case .g4NativeMetal: fallback = .g4Authentic
        case .g5ExperimentalMetal: fallback = .g5Authentic
        case .g31NativeMetal: fallback = .documentary
        case .none: fallback = .g5Street
        }
        let profile = defaults.string(forKey: "colorProfile").flatMap(ColorProfile.init(rawValue:)) ?? fallback
        let raw = defaults.string(forKey: "customRecipeJSON") ?? ""
        let decoded = try? JSONDecoder().decode(ProcessingRecipe.self, from: Data(raw.utf8))
        let recipe = decoded.flatMap { $0.profile == profile ? $0 : nil } ?? .defaultRecipe(for: profile)
        return Self(recipe: recipe, legacyNeutral: stored == .v1Legacy)
    }

    func persist(_ defaults: UserDefaults) {
        defaults.set(profile.rawValue, forKey: "colorProfile")
        defaults.set(engine.rawValue, forKey: "renderingEngineMode")
        if let data = try? JSONEncoder().encode(recipe) {
            defaults.set(String(decoding: data, as: UTF8.self), forKey: "customRecipeJSON")
        }
    }
}

extension ColorProfile {
    var menuName: String { self == .neutral ? "V2 Neutral" : rawValue }
}

enum NativeProfile: Equatable {
    case g31(G31ProfileID)
    case g4(G4Look)
    case g5(G5Look)

    var engine: RenderingEngineMode {
        switch self {
        case .g31: return .g31NativeMetal
        case .g4: return .g4NativeMetal
        case .g5: return .g5ExperimentalMetal
        }
    }
}
