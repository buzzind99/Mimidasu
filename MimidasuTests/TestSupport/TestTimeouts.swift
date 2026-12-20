import Foundation

/// The standard bounded-wait budget for a run to land its observable result.
/// Sized for a loaded full-suite run, where a multi-hop actor chain can
/// take seconds to land; passes return as soon as the condition holds.
let resultTimeout: TimeInterval = 10

/// The generous budget for waits that cover first-load work (a language-pack
/// load), where the standard budget is not enough.
let generousTimeout: TimeInterval = 20

/// A short settle window used only where a suite bounds a negative wait.
let settleTimeout: TimeInterval = 0.4
