// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Darwin
import Foundation

public enum VolumeCapabilities {
    /// Launch-time hiding and restoring bind files to their inode. SMB shares report
    /// no persistent object IDs and change a file's inode on every rename, so a hidden
    /// file can never be proven to be ours again. An unknown answer keeps the old behavior.
    public static func keepsFileIdentityAcrossRenames(at url: URL) throws -> Bool {
        var list = attrlist(bitmapcount: u_short(ATTR_BIT_MAP_COUNT), reserved: 0, commonattr: 0,
            volattr: attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES), dirattr: 0, fileattr: 0, forkattr: 0)
        var buffer = [UInt8](repeating: 0, count: MemoryLayout<UInt32>.size + MemoryLayout<vol_capabilities_attr_t>.size)
        let result = buffer.withUnsafeMutableBytes { bytes in
            getattrlist(url.path, &list, bytes.baseAddress, bytes.count, 0)
        }
        guard result == 0 else {
            let error = errno
            throw LauncherError.fileSystemFailure("Cannot read volume capabilities (errno \(error))", code: error)
        }
        let capabilities = buffer.withUnsafeBytes { bytes in
            bytes.loadUnaligned(fromByteOffset: MemoryLayout<UInt32>.size, as: vol_capabilities_attr_t.self)
        }
        let format = Int(VOL_CAPABILITIES_FORMAT)
        let bit = UInt32(VOL_CAP_FMT_PERSISTENTOBJECTIDS)
        let valid = withUnsafeBytes(of: capabilities.valid) { $0.load(fromByteOffset: format * 4, as: UInt32.self) }
        let set = withUnsafeBytes(of: capabilities.capabilities) { $0.load(fromByteOffset: format * 4, as: UInt32.self) }
        return valid & bit == 0 || set & bit != 0
    }
}
