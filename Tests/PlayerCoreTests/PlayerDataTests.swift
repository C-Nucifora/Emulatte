import Foundation
import Testing

@testable import PlayerCore

struct PlayerDataTests {
  @Test func inventoryUsesTheWritersLocations() {
    let paths = PlayerData.current
    #expect(paths.support == PlayerPaths.support)
    #expect(paths.launchers == PlayerPaths.launchers)
    #expect(PlayerData.Support.session.inFolder(paths.support) == PlayerPaths.session)
    #expect(paths.instances == InstanceStore().root)
    #expect(paths.gpu.deletingLastPathComponent().path == paths.cache.path)
    #expect(paths.installers.deletingLastPathComponent().path == paths.cache.path)
    for kind in PlayerData.Scratch.allCases {
      #expect(kind.owns(kind.makeURL(in: paths.temporary).lastPathComponent))
      #expect(!kind.owns(kind.rawValue + "other"))
    }
    let key = String(repeating: "a", count: 32)
    #expect(PlayerData.isLauncherID("org.local.emulatte.launcher.h" + key))
    #expect(!PlayerData.isLauncherID("org.local.emulatte.launcher.h" + key + "1"))
    #expect(!PlayerData.isLauncherID("other.launcher.h" + key))
  }
}
