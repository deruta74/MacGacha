// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import LauncherCore

/// The consented graphics payload. Wine and all other libraries come from the Wine component.
package enum D3DMetalGraphics {
    package static let launchOptionsPath = try! SafeRelativePath("share/macgacha/launch-options.json")
    package static let launchOptionsLimit = 4 << 10

    static func paths(for component: RuntimeComponent) -> [SafeRelativePath] { (
        // bin/wine requires its marker. Patched downloads write a fresh one after the local patch,
        // while earlier components ship the marker their own wrapper checks.
        ["bin/wine", "lib/external"]
        + [component.sourceMode == .patchedDownload ? D3DMetalLocalPatch.runtimeMarkerName : "yaagl-d3dmetal-runtime.json"]
        + ["d3d10", "d3d11", "d3d12", "d3d12core", "dxgi", "nvapi64", "nvngx-on-metalfx", "amd_fidelityfx_framegeneration_dx12_native", "nvngx"].map { "lib/wine/x86_64-windows/\($0).dll" }
        + ["d3d10", "d3d11", "d3d12", "d3d12core", "dxgi", "nvapi64", "nvngx-on-metalfx", "nvngx"].map { "lib/wine/x86_64-unix/\($0).so" }
    ).map { try! SafeRelativePath($0) } }
}
