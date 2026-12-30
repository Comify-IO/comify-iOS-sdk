// With Swift Package Manager the shared code is its own module (ComifyShared): re-export it, so
// `import` of this module is all an app or extension needs. CocoaPods builds one module, so there
// is nothing to import there.
#if canImport(ComifyShared)
@_exported import ComifyShared
#endif
