// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Launch
import LauncherCore
import RuntimeManager
import SwiftUI
import UniformTypeIdentifiers

/// Debug mode's page in the game settings: changes how this game runs, for testing.
/// Automatic keeps MacGacha's own value, so only what differs is listed in a recording.
struct LaunchOptionsPage: View {
    @Environment(AppModel.self) private var model
    let game: LauncherGame

    @State private var arguments = ""
    @State private var variables = ""
    /// The saved text the fields were last filled with. Fields that still match it follow later loads.
    @State private var loaded = LaunchOptions()
    @State private var filled = false
    @State private var choosingPreview = false
    @State private var removingPreview = false

    private static let argumentExample = "-popupwindow"

    private var options: LaunchOptions { model.launchOptions(for: game.id) }
    private var backend: RuntimeBackend { model.launchSettings(for: game.id).backend }

    var body: some View {
        let rows = model.launchOptionRows(for: game.id)
        let problems = model.launchOptionProblems(arguments: arguments, variables: variables, for: game.id)
        if model.offersSurroundPreview(for: game.id) { surroundPreview }
        Section {
            ForEach(rows, id: \.row) { row in
                Picker(selection: choice(row.row)) {
                    Text("Automatic").tag(String?.none)
                    ForEach(row.choices.filter { $0 != "automatic" }, id: \.self) { value in
                        Text(verbatim: row.row.title(of: value)).tag(String?.some(value))
                    }
                } label: {
                    Text(verbatim: row.row.title)
                    if row.needsNewerRuntime {
                        Text("Needs a newer D3DMetal version")
                    } else if let explanation = row.row.explanation {
                        Text(verbatim: explanation)
                    }
                }
                .disabled(row.needsNewerRuntime)
            }
        } footer: {
            footer("For testing only. These options apply while Debug mode is on, from the next time you press Play. Automatic keeps the value MacGacha uses.")
        }
        Section {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Game arguments", text: $arguments, prompt: Text(verbatim: Self.argumentExample))
                    .autocorrectionDisabled()
                    .modifier(following)
                    .onChange(of: arguments) { save() }
                // A problem that keeps the text from being saved comes before one that only skips a line.
                if let problem = LaunchOptions.validateArguments(arguments) ?? problems.arguments { note(problem) }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Environment variables")
                TextEditor(text: $variables)
                    .font(.callout.monospaced())
                    .autocorrectionDisabled()
                    .modifier(following)
                    .onChange(of: variables) { save() }
                    .frame(height: 84)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6, style: .continuous))
                    .accessibilityLabel(Text("Environment variables"))
                if let problem = LaunchOptions.validateVariables(variables) ?? problems.variables { note(problem) }
            }
        } footer: {
            footer("One variable per line, for example GST_DEBUG=2. They reach Wine, D3DMetal and DXMT. A wrong value can keep the game from starting.")
        }
        Section {
            HStack {
                Spacer()
                Button("Reset to Automatic") {
                    model.resetLaunchOptions(for: game.id)
                    fill()
                }
                .disabled(options.isDefault && arguments.isEmpty && variables.isEmpty)
            }
        }
    }

    private var surroundPreview: some View {
        Section {
            if model.installingSurroundPreview {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Installing…")
                    Spacer()
                    Button("Cancel") { model.cancel(SurroundPreview.id) }
                }
            } else if model.surroundPreviewInstalled {
                Toggle("Use Surround 3 for this game", isOn: Binding(
                    get: { options.surroundPreview },
                    set: { enabled in
                        var changed = options
                        changed.surroundPreview = enabled
                        commit(changed)
                    }))
                Button("Remove Test Component…", role: .destructive) { removingPreview = true }
                    .disabled(model.isBusyForUpdates)
                    .confirmationDialog("Remove the test version of Surround for all games?", isPresented: $removingPreview) {
                        Button("Remove", role: .destructive) { Task { await model.remove(SurroundPreview.id) } }
                        Button("Cancel", role: .cancel) {}
                    }
            } else {
                LabeledContent("Surround 3 for Wine 11.22") {
                    Button("Choose ZIP…") { choosingPreview = true }
                        .disabled(model.isBusyForUpdates)
                        .fileImporter(isPresented: $choosingPreview, allowedContentTypes: [.zip]) { result in
                            guard case .success(let url) = result else { return }
                            model.installSurroundPreview(from: url, for: game.id)
                        }
                }
            }
        } header: {
            Text("Test Components")
        } footer: {
            if model.surroundPreviewInstalled {
                footer("Turn on Surround sound in Audio to try macOS Spatial Audio. Turning off Debug mode restores your usual version.")
            } else {
                footer("Choose the Surround 3 ZIP provided for testing. MacGacha checks the file and keeps your usual version installed.")
            }
        }
    }

    private func choice(_ row: LaunchOptions.Row) -> Binding<String?> {
        Binding(
            get: { options.choice(row, for: backend) },
            set: { value in
                var changed = options
                changed.setChoice(value, for: row, backend: backend)
                commit(changed)
            }
        )
    }

    /// Each field fills and follows on its own, because a long form can build its rows late.
    private var following: Following {
        Following(options: options, appear: { if !filled { fill() } }, change: follow)
    }

    private struct Following: ViewModifier {
        let options: LaunchOptions
        let appear: () -> Void
        let change: (LaunchOptions) -> Void

        func body(content: Content) -> some View {
            content.onAppear(perform: appear).onChange(of: options) { _, saved in change(saved) }
        }
    }

    private func fill() {
        filled = true
        loaded = options
        arguments = options.arguments
        variables = options.variables
    }

    /// Saved options can arrive after the page opened. Text the user has changed stays.
    private func follow(_ saved: LaunchOptions) {
        if arguments == loaded.arguments { arguments = saved.arguments }
        if variables == loaded.variables { variables = saved.variables }
        loaded = saved
    }

    /// Saved while typing. Malformed text stays in its field with the explanation, and the last good
    /// text stays saved. Only what the user changed is saved.
    private func save() {
        var changed = options
        if arguments != loaded.arguments, LaunchOptions.validateArguments(arguments) == nil { changed.arguments = arguments }
        if variables != loaded.variables, LaunchOptions.validateVariables(variables) == nil { changed.variables = variables }
        commit(changed)
    }

    private func commit(_ changed: LaunchOptions) {
        guard changed != options else { return }
        do { try model.saveLaunchOptions(changed, for: game.id) } catch { model.show(error) }
    }

    private func footer(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }

    private func note(_ problem: LaunchOptionProblem) -> some View {
        Label(problem.message, systemImage: "xmark.octagon.fill")
            .symbolRenderingMode(.multicolor)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private extension LaunchOptionProblem {
    var message: String {
        switch self {
        case .syntax(let line): String(localized: "Line \(line) can't be read.", comment: "Problem in a text field; the argument is a line number")
        case .refusedName(let name): String(localized: "MacGacha sets \(name) itself, so it can't be changed here.", comment: "The argument is the name of an environment variable")
        case .refusedArgument(let argument): String(localized: "MacGacha doesn't allow \(argument) here.", comment: "The argument is a command-line argument the user typed")
        case .tooLong(let line): String(localized: "Line \(line) is too long.", comment: "Problem in a text field; the argument is a line number")
        case .tooMany: String(localized: "There are too many entries.")
        case .unknownName(let name): String(localized: "\(name) isn't allowed. Names start with WINE, D3DM_, DXMT_, MTL_, MACGACHA_ or GST_.", comment: "The argument is the name of an environment variable the user typed")
        case .otherBackend(let name): String(localized: "\(name) is skipped, because this graphics layer doesn't use it.", comment: "The argument is the name of an environment variable. Graphics layer means D3DMetal or DXMT")
        case .ownedByRow(let name): String(localized: "\(name) is skipped, because it has its own option above.", comment: "The argument is the name of an environment variable")
        case .configTooLong: String(localized: "DXMT_CONFIG is skipped, because it is too long together with the options above.")
        }
    }
}

private extension LaunchOptions.Row {
    var title: String {
        switch self {
        case .sync: String(localized: "Fast synchronization", comment: "Launch option: Wine's msync")
        case .avx: String(localized: "AVX instructions", comment: "Launch option: Rosetta reports AVX support")
        case .timeoutFix: String(localized: "Connection timeout fix", comment: "Launch option: a Wine workaround")
        case .metal4: String(localized: "Metal 4", comment: "Apple's graphics API; usually not translated")
        case .metalFX: String(localized: "DLSS through MetalFX", comment: "Launch option; DLSS and MetalFX are names")
        case .rayTracing: String(localized: "Ray tracing", comment: "Launch option")
        case .fsr: String(localized: "FSR upscaling", comment: "Launch option; FSR is a name")
        case .upscaling: String(localized: "MetalFX upscaling", comment: "Launch option; MetalFX is a name")
        case .gpu: String(localized: "Reported graphics card", comment: "Launch option: the GPU the game sees")
        case .shaderCache: String(localized: "Shader cache", comment: "Launch option")
        case .nanFix: String(localized: "Replace invalid color values", comment: "Launch option: shader workaround for black or flickering spots")
        case .fmaFix: String(localized: "Split combined shader math", comment: "Launch option: shader workaround for flickering geometry")
        }
    }

    var explanation: String? {
        switch self {
        case .sync: String(localized: "Off uses Wine's slower, older method. Helps to find out whether a freeze comes from it.")
        case .avx: String(localized: "Tells the game that the processor supports AVX.")
        case .timeoutFix: String(localized: "Part of the compatibility patches.")
        case .metal4: String(localized: "Off uses Metal 3. FSR doesn't work without Metal 4.")
        case .metalFX: String(localized: "Off hides DLSS from the game.")
        case .rayTracing: nil
        case .fsr: String(localized: "Uses the game's own FSR instead of MetalFX.")
        case .upscaling: String(localized: "Enlarges the finished image, so it looks sharper on a Retina display.")
        case .gpu: String(localized: "Some games change their graphics options for it.")
        case .shaderCache: String(localized: "Off prepares shaders again on every launch. Helps when a damaged cache is suspected.")
        case .nanFix: String(localized: "Can remove black or flickering spots.")
        case .fmaFix: String(localized: "Can remove flickering geometry.")
        }
    }

    func title(of choice: String) -> String {
        switch choice {
        case "on": String(localized: "On")
        case "off": String(localized: "Off")
        case "original": String(localized: "Game's own", comment: "Launch option value: use the FSR that ships with the game")
        case "x1.5": 1.5.formatted() + "×"
        case "x2": "2×"
        case "amd": "AMD"
        case "nvidia": "NVIDIA"
        case "apple": "Apple"
        default: choice
        }
    }
}
