// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation
import Launch
import LauncherCore
import Observation
import RuntimeManager

@MainActor @Observable final class LaunchOptionsModelState {
    var values: [String: LaunchOptions] = [:]
    var runtimeVariables: [String: Set<String>] = [:]
    @ObservationIgnored var durable: [String: LaunchOptions] = [:]
    @ObservationIgnored var revisions: [String: UUID] = [:]
    @ObservationIgnored var loadTask: Task<Void, Never>?
    @ObservationIgnored var runtimeTask: Task<Void, Never>?
}

@MainActor extension AppModel {
    func launchOptions(for id: String) -> LaunchOptions { launchOptionState.values[id] ?? LaunchOptions() }

    func saveLaunchOptions(_ options: LaunchOptions, for id: String) throws {
        guard languageRestart == nil else { throw LauncherError.busy("Application language restart is in progress") }
        guard Recipes.recipe(for: id) != nil else { throw LauncherError.io("Unknown launch game") }
        if let problem = LaunchOptions.validateArguments(options.arguments) ?? LaunchOptions.validateVariables(options.variables) {
            throw problem
        }

        let state = launchOptionState, revision = UUID(), store = LaunchOptionsStore(paths: paths)
        launchSettingsRevision = revision
        state.revisions[id] = revision
        state.values[id] = options
        enqueueSettingsWrite(key: "launchOptions.\(id)") {
            try store.save(options, for: id)
        } didCommit: {
            state.durable[id] = options
        } rollback: {
            guard state.revisions[id] == revision else { return }
            state.values[id] = state.durable[id]
        }
    }

    func resetLaunchOptions(for id: String) {
        do { try saveLaunchOptions(LaunchOptions(), for: id) }
        catch { show(error) }
    }

    func launchOptionRows(for id: String) -> [LaunchOptionRow] {
        guard let recipe = Recipes.recipe(for: id) else { return [] }
        let settings = launchSettings(for: id)
        return LaunchOptions.rows(recipe: recipe, settings: settings,
            runtimeVariables: launchOptionRuntimeVariables(for: settings.backend))
    }

    func launchOptionProblems(arguments: String, variables: String, for id: String) -> (arguments: LaunchOptionProblem?, variables: LaunchOptionProblem?) {
        guard let recipe = Recipes.recipe(for: id) else {
            return (LaunchOptions.validateArguments(arguments), LaunchOptions.validateVariables(variables))
        }
        var options = launchOptions(for: id)
        options.arguments = arguments
        options.variables = variables
        let settings = launchSettings(for: id)
        return LaunchResolver.launchOptionProblems(options, recipe: recipe, settings: settings,
            displays: connectedDisplays, runtimeVariables: launchOptionRuntimeVariables(for: settings.backend))
    }

    func hasChangedLaunchOptions(_ id: String) -> Bool {
        guard debugMode.enabled, let recipe = Recipes.recipe(for: id) else { return false }
        let options = launchOptions(for: id)
        guard !options.isDefault else { return false }
        if usesSurroundPreview(for: id) { return true }
        let settings = launchSettings(for: id)
        return !LaunchResolver.launchOptionChanges(options, recipe: recipe, settings: settings,
            displays: connectedDisplays, runtimeVariables: launchOptionRuntimeVariables(for: settings.backend)).isEmpty
    }

    func launchOptionsDebugModeChanged() {
        let state = launchOptionState
        state.loadTask?.cancel()
        refreshLaunchOptionRuntimeVariables()
        guard debugMode.enabled else { return }
        let store = LaunchOptionsStore(paths: paths), revisions = state.revisions, pending = settingsWriteTask
        state.loadTask = Task { [weak self] in
            // Existing edits must reach disk before a reload can replace the observable snapshot.
            await pending?.value
            guard !Task.isCancelled else { return }
            guard let options = try? await BlockingIO.run({
                var options: [String: LaunchOptions] = [:]
                for game in GameDefinition.all {
                    try Task.checkCancellation()
                    options[game.id] = (try? store.load(game.id)) ?? LaunchOptions()
                }
                return options
            }), !Task.isCancelled, self?.debugMode.enabled == true else { return }
            for (id, value) in options where state.revisions[id] == revisions[id] {
                state.durable[id] = value
                state.values[id] = value
            }
        }
    }

    func refreshLaunchOptionRuntimeVariables() {
        let state = launchOptionState
        state.runtimeTask?.cancel()
        state.runtimeVariables = [:]
        guard debugMode.enabled, let manifest = effectiveRuntimeManifest else { return }
        let store = RuntimeStore(paths: paths)
        let roots = manifest.components.reduce(into: [String: URL]()) { roots, component in
            guard component.kind == .d3dmetal,
                installed.contains(where: { $0.kind == .d3dmetal && $0.version == component.version.rawValue }) else { return }
            roots[component.id.rawValue] = store.installURL(for: component)
        }
        guard !roots.isEmpty else { return }
        state.runtimeTask = Task { [weak self] in
            guard let variables = try? await BlockingIO.run({
                try roots.mapValues { root in
                    try Task.checkCancellation()
                    return LaunchOptions.runtimeVariables(at: root)
                }
            }), !Task.isCancelled, self?.debugMode.enabled == true else { return }
            state.runtimeVariables = variables
        }
    }

    private func launchOptionRuntimeVariables(for backend: RuntimeBackend) -> Set<String> {
        guard backend == .d3dmetal, let manifest = effectiveRuntimeManifest, let bundle = manifest.defaultBundle(for: backend),
            installedBundles[bundle.id.rawValue] != nil,
            let graphics = manifest.components.first(where: { $0.kind == .d3dmetal && bundle.components.contains($0.id) }) else { return [] }
        return launchOptionState.runtimeVariables[graphics.id.rawValue] ?? []
    }
}
