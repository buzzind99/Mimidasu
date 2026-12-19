import Testing

// Tier traits label suites and smoke tests for IDE browsing only. They have
// no effect on which tests run: selection authority is the manifest in
// scripts/test-tiers.tsv, which scripts/test.sh audits against these traits.
// Keep the two in sync when adding a suite (see the manifest header).
struct Tier0Trait: SuiteTrait, TestTrait {}
struct Tier1Trait: SuiteTrait, TestTrait {}
struct Tier2Trait: SuiteTrait, TestTrait {}
struct Tier3Trait: SuiteTrait, TestTrait {}
