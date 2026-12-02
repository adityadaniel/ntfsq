import DiskArbitration
import Foundation
@testable import NTFSQCore

/// DiskArbitration description dictionaries shaped like `DADiskCopyDescription`
/// output, built with the same CF/Foundation value types DiskArbitration delivers
/// (`CFUUID`, `NSURL`, `NSNumber`, `NSString`) and round-tripped through an
/// `NSDictionary`, exactly as `DiskDescription(disk:)` bridges the live dictionary.
enum DiskFixtures {
    static let microsoftBasicDataGUID = "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7"
    static let apfsGUID = "7C3457EF-0000-11AA-AA11-00306543ECAC"
    static let ntfsUUIDString = "6B1F6C3A-2F2D-4C8B-9E0E-5A1B2C3D4E5F"

    typealias Key = DiskDescription.Key

    /// A partition on an external USB disk. Pass `kind`/`type`/`path` to vary it.
    static func partition(
        bsdName: String = "disk4s1",
        kind: String? = "ntfs",
        type: String? = "Windows NT File System (NTFS)",
        name: String? = "Backup",
        uuid: String? = ntfsUUIDString,
        mountPath: String? = nil,
        content: String = microsoftBasicDataGUID,
        whole: Bool = false,
        leaf: Bool = true,
        network: Bool? = false,
        internal: Bool = false,
        removable: Bool = false,
        ejectable: Bool = true,
        model: String? = "Samsung T7",
        mediaName: String? = "Basic data partition",
        size: Int64 = 500_107_862_016
    ) -> [String: Any] {
        var dictionary: [String: Any] = [
            Key.mediaBSDName: bsdName as NSString,
            Key.mediaWhole: NSNumber(value: whole),
            Key.mediaLeaf: NSNumber(value: leaf),
            Key.mediaContent: content as NSString,
            Key.mediaSize: NSNumber(value: size),
            Key.mediaRemovable: NSNumber(value: removable),
            Key.mediaEjectable: NSNumber(value: ejectable),
            Key.deviceInternal: NSNumber(value: `internal`),
            // Keys the mapper ignores, present as in real output.
            kDADiskDescriptionMediaKindKey as String: "IOMedia" as NSString,
            kDADiskDescriptionMediaBSDUnitKey as String: NSNumber(value: 4),
        ]
        if let kind { dictionary[Key.volumeKind] = kind as NSString }
        if let type { dictionary[Key.volumeType] = type as NSString }
        if let name { dictionary[Key.volumeName] = name as NSString }
        if let uuid, let cfUUID = CFUUIDCreateFromString(nil, uuid as CFString) {
            dictionary[Key.volumeUUID] = cfUUID
        }
        if let mountPath {
            dictionary[Key.volumePath] = NSURL(fileURLWithPath: mountPath, isDirectory: true)
        }
        if let network { dictionary[Key.volumeNetwork] = NSNumber(value: network) }
        if let model { dictionary[Key.deviceModel] = model as NSString }
        if let mediaName { dictionary[Key.mediaName] = mediaName as NSString }
        return bridged(dictionary)
    }

    /// The whole-disk entry of a partitioned disk.
    static func wholeDisk(bsdName: String = "disk4") -> [String: Any] {
        partition(
            bsdName: bsdName, kind: nil, type: nil, name: nil, uuid: nil,
            content: "GUID_partition_scheme", whole: true, leaf: false,
            mediaName: "Samsung T7 Media"
        )
    }

    static func description(_ dictionary: [String: Any]) -> DiskDescription {
        DiskDescription(dictionary: dictionary)
    }

    /// Round-trips through `NSDictionary` the way the live path bridges `CFDictionary`.
    private static func bridged(_ dictionary: [String: Any]) -> [String: Any] {
        let object = NSDictionary(dictionary: dictionary)
        return (object as? [String: Any]) ?? [:]
    }
}
