// AppLocation.swift
// Where the running app really lives, for the updater.
//
// Gatekeeper's App Translocation runs a quarantined app that wasn't moved on
// its own with Finder (unzipped in place, moved together with other files,
// copied with Terminal…) from a read-only mount under
// /private/var/folders/…/AppTranslocation/. Bundle.main then points into
// that mount, whose parent folder is never writable. The original bundle,
// e.g. /Applications/Monitorit.app, still is: the update replaces it there.
// The installed update carries no quarantine flag, so the relaunched app
// runs from its real location and translocation ends.

import Foundation

enum AppLocation {
    private typealias IsTranslocatedURL = @convention(c) (
        CFURL, UnsafeMutablePointer<Bool>, UnsafeMutablePointer<Unmanaged<CFError>?>?
    ) -> DarwinBoolean
    private typealias CreateOriginalPathForURL = @convention(c) (
        CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?
    ) -> Unmanaged<CFURL>?

    /// The running bundle's original location: `Bundle.main.bundleURL`
    /// unless the app is translocated. The Security functions are exported
    /// but undocumented, so they are resolved at runtime and any failure
    /// falls back to the bundle URL.
    static var originalBundleURL: URL {
        let bundleURL = Bundle.main.bundleURL
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY) else {
            return bundleURL
        }
        defer { dlclose(handle) }
        guard let isSymbol = dlsym(handle, "SecTranslocateIsTranslocatedURL"),
              let originalSymbol = dlsym(handle, "SecTranslocateCreateOriginalPathForURL") else {
            return bundleURL
        }
        let isTranslocatedURL = unsafeBitCast(isSymbol, to: IsTranslocatedURL.self)
        let createOriginalPath = unsafeBitCast(originalSymbol, to: CreateOriginalPathForURL.self)

        var isTranslocated = false
        guard isTranslocatedURL(bundleURL as CFURL, &isTranslocated, nil).boolValue, isTranslocated,
              let original = createOriginalPath(bundleURL as CFURL, nil)?.takeRetainedValue() else {
            return bundleURL
        }
        return original as URL
    }
}
