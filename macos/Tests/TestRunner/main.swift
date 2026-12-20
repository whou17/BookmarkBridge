import Foundation

exit(runSuites([
    ("SafariPlistStoreSuite", SafariPlistStoreSuite.allTests()),
    ("URLNormalizerAndMergeSuite", URLNormalizerAndMergeSuite.allTests()),
    ("SQLiteAndBackupSuite", SQLiteAndBackupSuite.allTests()),
    ("UDSBridgeIntegrationSuite", UDSBridgeIntegrationSuite.allTests()),
    ("SyncCoordinatorSuite", SyncCoordinatorSuite.allTests())
]))
