// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import LauncherCore

/// Wine tells Rosetta which code belongs to Windows through a library in D3DMetal.
/// D3DMetal bundles set its path themselves. Without it, Rosetta answers indexed
/// `gs:` reads from macOS thread data, and Petit Planet's allocator crashes at startup.
public enum RosettaCodeRegions {
    public static let variable = "CX_APPLEGPTK_LIBD3DSHARED_PATH"
    public static let libraryPath = try! SafeRelativePath("lib/external/libd3dshared.dylib")
    public static func needsD3DMetalLibrary(game: String, backend: RuntimeBackend) -> Bool {
        backend == .dxmt && GameDefinition.find(game)?.family == .petitPlanet
    }
}
