import Testing

/// Parent suite for every suite that touches the process-wide `SpeakerLibraryStore.shared`.
/// `.serialized` applies to nested suites, so they run one after another while the rest of
/// the target stays parallel.
@Suite(.serialized)
enum SharedSpeakerLibrarySuites {}
