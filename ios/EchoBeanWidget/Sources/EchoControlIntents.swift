// Control Center AppIntents now live in `EchoBeanCore` (`EchoSharedAppIntents.swift`)
// and are exported via `EchoBeanCoreIntentsPackage` so `EchoBean` and `EchoBeanWidget`
// share a single Swift module symbol and AppIntents metadata identity.
// This shim file is kept so `project.pbxproj` and `project.yml` source references remain valid.
