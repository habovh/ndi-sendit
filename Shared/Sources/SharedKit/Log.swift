// Log.swift
// Diagnostic logging for SharedKit, prefixed like the host app's own logs.

import Foundation

/// "[sendit]", "[monitorit]", …: the running app's process name, lowercased.
let sharedKitLogPrefix = "[\(ProcessInfo.processInfo.processName.lowercased())]"

/// NSLog with the host app's prefix. Never interpolates into the format
/// string, so messages containing "%" are logged verbatim.
func sharedKitLog(_ message: String) {
    NSLog("%@ %@", sharedKitLogPrefix, message)
}
